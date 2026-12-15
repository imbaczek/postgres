;;;; analyze-expressions.lisp -- Stored routine calls, coercion, and expression analysis.

(in-package #:pg)

(defvar *validating-sql-routine* nil
  "Detached routine visible to its own body validator before staging.")

(defvar *persistent-expression-context* nil
  "Dependency tracking for a stored expression, or NIL for ordinary analysis.")

(defun stored-routine-candidates (name schema arity &optional procedure-call-p)
  "Collect signature-visible stored overloads that admit ARITY arguments."
  (when (and *catalog* *backend*
             (not (eq *persistent-expression-context* :legacy-routine-default)))
    (let ((schemas (if schema (list schema) (effective-sql-search-path)))
          (validating-signature (when *validating-sql-routine*
                                  (pg-routine-signature *validating-sql-routine*)))
          (candidates nil))
      (flet ((collect-candidate (routine)
               (let* ((modes (when procedure-call-p (pg-routine-parameter-modes routine)))
                      (count (length (or modes (pg-routine-argument-types routine))))
                      (defaults (if modes (mapcar #'fourth (procedure-parameter-declarations routine))
                                    (pg-routine-argument-defaults routine))))
                 (when (and (string= name (pg-routine-name routine))
                            (member (pg-routine-schema routine) schemas :test #'equal)
                            (or (<= arity count)
                                (pg-routine-variadic-element-type routine))
                            (or (>= arity count)
                                (and (= count (length defaults))
                                     (every #'identity (nthcdr arity defaults)))))
                   (push routine candidates)))))
        (when (and *use-portal-routine-catalog*
                   (backend-portal-routine-accept-pending-p *backend*))
          (accept-relation-catalog-changes))
        (catalog-map-visible-routines-named
         (lambda (signature routine)
           (unless (equal signature validating-signature) (collect-candidate routine)))
         (current-database) name
         (when *use-portal-routine-catalog* (backend-portal-routine-catalog *backend*)))
        (when *validating-sql-routine* (collect-candidate *validating-sql-routine*)))
      candidates)))

(defun routine-argument-layout (raw count argument-name-slot default-p)
  "Map supplied operands to distinct formal slots, allowing defaults for omissions."
  (let ((assigned (make-array count :element-type 'bit :initial-element 0))
        (layout (make-array (length raw))))
    (loop for input in raw for position from 0
          for slot = (if (eq (first input) :named-arg)
                         (funcall argument-name-slot (second input))
                         position)
          do (unless (and slot (< slot count) (zerop (sbit assigned slot)))
               (return-from routine-argument-layout nil))
             (setf (sbit assigned slot) 1
                   (svref layout position) slot))
    (dotimes (slot count layout)
      (unless (or (plusp (sbit assigned slot)) (funcall default-p slot))
        (return-from routine-argument-layout nil)))))

(defun stored-routine-argument-layout (routine raw &optional explicit-variadic-p)
  "Map supplied operands to formal slots. A negative slot is an expanded variadic element."
  (let* ((count (length (pg-routine-argument-types routine)))
         (expand-p (and (not explicit-variadic-p) (pg-routine-variadic-element-type routine))))
    (cond
      ((and expand-p (find :named-arg raw :key #'first)) nil)
      ((and expand-p (>= (length raw) count))
       (let ((layout (make-array (length raw) :initial-element -1)))
         (dotimes (slot (1- count) layout)
           (setf (svref layout slot) slot))))
      (t
       (routine-argument-layout
        raw count
        (lambda (name) (position name (pg-routine-argument-names routine) :test #'equal))
        (lambda (slot) (nth slot (pg-routine-argument-defaults routine))))))))

(defun stored-routine-slot-input-type (routine slot)
  (if (minusp slot)
      (pg-routine-variadic-element-type routine)
      (nth slot (pg-routine-argument-types routine))))

(defun stored-routine-call-input-types (entry)
  "Project the stored signature into the caller's supplied argument order."
  (loop for slot across (cdr entry)
        collect (stored-routine-slot-input-type (car entry) slot)))

(defun score-routine-input-types (types arguments)
  "Rank exact matches first, then preferred types in the input's category."
  (let ((exact-weight (1+ (length arguments))))
    (loop for argument in arguments for type in types
          unless (in-unknown-constant-p argument)
            sum (cond ((eq (expr-type argument) type) exact-weight)
                      ((and (sql-type-catalog-preferred-p type)
                            (eql (sql-type-catalog-category (expr-type argument))
                                 (sql-type-catalog-category type)))
                       1)
                      (t 0)))))

(defun stored-routine-input-match-p (routine arguments layout)
  (loop for argument in arguments for slot across layout
        for type = (stored-routine-slot-input-type routine slot)
        always (or (in-unknown-constant-p argument)
                   (sql-implicit-coercion-p (expr-type argument) type))))

(defun analyze-routine-argument-default (default)
  "Read a bound default, with a fallback for catalogs written before binding."
  (if (eq (first default) :bound-default)
      (second default)
      ;; Catalogs written before binding admitted only native calls in defaults.
      (let ((*persistent-expression-context* :legacy-routine-default))
        (analyze-expr default nil))))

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

(defun positional-native-overload-signatures (builtins arity &optional explicit-variadic-p)
  "Pair effective input signatures with the original packing descriptors."
  (loop for builtin in builtins
        for types = (scalar-builtin-argument-types builtin)
        for any-p = (eq (car (last types)) :variadic-any)
        for element = (or (when any-p :any)
                          (scalar-builtin-catalog-variadic-element-type builtin))
        for expand-p = (and element (not explicit-variadic-p))
        when (if expand-p (>= arity (length types)) (= arity (length types)))
          collect
          (cons (if (or expand-p any-p)
                    (let ((expanded (copy-scalar-builtin builtin)))
                      (setf (scalar-builtin-canonical-argument-types expanded)
                            (scalar-builtin-canonical-signature builtin)
                            (scalar-builtin-argument-types expanded)
                            (append (butlast types) (make-list (1+ (- arity (length types)))
                                                               :initial-element element))
                            (scalar-builtin-implicit-arguments-p expanded) t)
                      expanded)
                    builtin)
                builtin)))

(defun native-call-namespace-overrides-p ()
  "Whether SQL call lookup needs to consult native namespaces in this database."
  (when (and *backend* *catalog*)
    (let ((transaction (backend-catalog-transaction *backend*)))
      (or (plusp (hash-table-count (database-native-routine-namespaces (current-database))))
          (and transaction
               (loop for key being the hash-keys of (catalog-transaction-names transaction)
                       thereis (eq (car key) :native-routine-namespace)))))))

(defun native-implementation-oid (builtin)
  "Identify a native implementation by its canonical signature."
  (third (native-procedure-entry (scalar-builtin-name builtin)
                                 (scalar-builtin-canonical-signature builtin))))

(defun native-implementation-prokind (builtin)
  "Read the pg_proc kind of a canonical native implementation."
  (sql-native-procedure-kind (native-implementation-oid builtin)))

(defun visible-native-scalar-family (name descriptor-table)
  "Find native scalar overloads by their transaction-visible catalog name."
  (let ((candidates (gethash name descriptor-table)))
    (when (native-call-namespace-overrides-p)
      (setf candidates
            (remove-if (lambda (builtin)
                         (let ((oid (native-implementation-oid builtin)))
                           (and oid (not (string= name (sql-native-routine-visible-name oid name))))))
                       candidates))
      (loop for (canonical-name nil oid) in (visible-native-procedure-entries name)
            unless (string= canonical-name name)
              do (dolist (builtin (gethash canonical-name descriptor-table))
                   (when (eql oid (native-implementation-oid builtin))
                     (push builtin candidates)))))
    candidates))

(defun visible-native-call-family (name &optional other-candidates)
  "Collect visible scalar base and defaulted descriptors, with any other call families."
  (append other-candidates
          (visible-native-scalar-family name *scalar-builtin-descriptors*)
          (visible-native-scalar-family name *native-default-call-candidates*)))

(defun native-implementation-schema (builtin)
  "Read the visible namespace using the implementation's canonical input types."
  (let ((oid (native-implementation-oid builtin)))
    (if oid (sql-regnamespace-output (sql-native-routine-namespace-oid oid)) "pg_catalog")))

(defun visible-native-call-candidates (candidates schema)
  "Select fresh native calls whose catalog OIDs still have bootstrap definitions."
  (when (and *use-portal-routine-catalog*
             (backend-portal-routine-accept-pending-p *backend*))
    (accept-relation-catalog-changes))
  (let* ((overrides-p (native-call-namespace-overrides-p))
         (visible (if overrides-p
                      (let ((schemas (if schema (list schema) (effective-sql-search-path))))
                        (remove-if-not (lambda (builtin)
                                         (member (native-implementation-schema builtin)
                                                 schemas :test #'equal))
                                       candidates))
                      (when (or (null schema) (equal schema "pg_catalog")) candidates))))
    (if (and visible *backend* *catalog*
             (or (backend-catalog-transaction *backend*)
                 (plusp (hash-table-count
                         (or (and *use-portal-routine-catalog*
                                  (backend-portal-routine-catalog *backend*))
                             (database-routines (current-database)))))))
        (remove-if
         (lambda (builtin)
           (let* ((name (scalar-builtin-name builtin))
                  (types (scalar-builtin-canonical-signature builtin))
                  (oid (native-implementation-oid builtin))
                  (stored (when oid
                            (visible-prepared-stored-routine
                             (list (if overrides-p (native-implementation-schema builtin) "pg_catalog")
                                   (if overrides-p (sql-native-routine-visible-name oid name) name)
                                   types)))))
             (and stored (eql oid (pg-routine-oid stored)))))
         visible)
        visible)))

(defun visible-routine-signatures (candidates signature-of routine-of &optional schema expanded-p)
  "Keep candidates in the earliest visible schema for each effective signature.
Within one schema prefer a fixed call over a variadic expansion of the same signature."
  (let ((path (if schema (list schema) (effective-sql-search-path)))
        (native-overrides-p (native-call-namespace-overrides-p))
        (positions (make-hash-table :test #'equal))
        (replacement-oids nil))
    (flet ((path-priority (candidate routine)
             (let ((position (position (cond ((pg-routine-p routine) (pg-routine-schema routine))
                                             (native-overrides-p (native-implementation-schema routine))
                                             (t "pg_catalog"))
                                       path :test #'equal)))
               (when position
                 (+ (* 2 position) (if (and expanded-p (funcall expanded-p candidate)) 1 0))))))
      (dolist (candidate candidates)
        (let* ((routine (funcall routine-of candidate))
               (signature (funcall signature-of candidate))
               (position (path-priority candidate routine)))
          (when position
            (when (and (pg-routine-p routine)
                       (sql-native-procedure-by-oid (pg-routine-oid routine)))
              (pushnew (pg-routine-oid routine) replacement-oids))
            (setf (gethash signature positions) (min position (gethash signature positions position))))))
      (remove-if-not
       (lambda (candidate)
         (let* ((routine (funcall routine-of candidate))
                (position (path-priority candidate routine)))
           (and position
                (eql position (gethash (funcall signature-of candidate) positions))
                (or (null replacement-oids)
                    (pg-routine-p routine)
                    (not (member (third (native-procedure-entry (scalar-builtin-name routine)
                                                                (scalar-builtin-canonical-signature routine)))
                                 replacement-oids))))))
       candidates))))

(defun stored-variadic-expansion-p (routine arity explicit-variadic-p)
  (and (not explicit-variadic-p)
       (>= arity (length (pg-routine-argument-types routine)))
       (pg-routine-variadic-element-type routine)))

(defun positional-call-input-types (routine arity explicit-variadic-p)
  "Project a catalog signature into the types of the supplied positional operands."
  (if (pg-routine-p routine)
      (let* ((types (pg-routine-argument-types routine))
             (length (length types))
             (element (stored-variadic-expansion-p routine arity explicit-variadic-p)))
        (if element
            (append (butlast types) (make-list (1+ (- arity length)) :initial-element element))
            (subseq types 0 (min arity length))))
      (scalar-builtin-argument-types routine)))

(defun visible-positional-routine-overloads (stored native arity &optional schema explicit-variadic-p)
  "Hide identical signatures by schema precedence, then prefer fixed calls."
  (flet ((input-types (routine)
           (positional-call-input-types routine arity explicit-variadic-p))
         (expanded-p (routine)
           (if (pg-routine-p routine)
               (stored-variadic-expansion-p routine arity explicit-variadic-p)
               (and (not explicit-variadic-p)
                    (or (scalar-builtin-catalog-variadic-element-type routine)
                        (member :variadic-any (scalar-builtin-canonical-signature routine)))
                    (not (equal (scalar-builtin-canonical-signature routine)
                                (scalar-builtin-argument-types routine)))))))
    (let ((visible (visible-routine-signatures
                    (append stored native) #'input-types #'identity schema #'expanded-p)))
      (values (remove-if-not #'pg-routine-p visible)
              (remove-if #'pg-routine-p visible)))))

(defun sql-stored-routine-by-oid (oid)
  "Find a routine in the caller's catalog, including transaction-local changes."
  (flet ((lookup ()
           (let* ((database (current-database))
                  (transaction (and *backend* (backend-catalog-transaction *backend*)))
                  (index (database-routine-oid-index database)))
             (cond ((and transaction (eq database (catalog-transaction-database transaction)))
                    (catalog-transaction-find-by-oid transaction :routine oid))
                   (index (gethash oid index))
                   ;; Detached or newly constructed databases may have no derived index yet.
                   (t (loop for routine being the hash-values of (database-routines database)
                            when (= oid (pg-routine-oid routine)) return routine))))))
    (if (sb-thread:holding-mutex-p *write-lock*)
        (lookup)
        (with-write-lock (lookup)))))

(defun sql-routine-argument-declaration (name type)
  (let ((type-name (sql-format-type-name type +null+)))
    (cond ((eq type :variadic-any) (format nil "VARIADIC ~a" type-name))
          ((and name (plusp (length name)))
           (concatenate 'string (catalog-display-identifier name) " " type-name))
          (t type-name))))

(defun sql-routine-by-signature (name schemas types &optional transaction)
  "Return the exact catalog descriptor and OID in schema order.
TRANSACTION supplies the private DDL view when the caller owns one explicitly."
  (let* ((database (cond (transaction (catalog-transaction-database transaction))
                         ((and *catalog* *backend*) (current-database))))
         (native-transaction (or transaction (and *backend* (backend-catalog-transaction *backend*))))
         (native-entries (visible-native-procedure-entries name database native-transaction))
         (signature-oids
           (when (some (lambda (type) (member type '(:any :variadic-any))) types)
             (mapcar #'sql-native-signature-type-oid types))))
    (dolist (schema schemas)
      (let* ((key (list schema name types))
             (routine (if transaction
                          (catalog-transaction-lookup transaction :routine key)
                          (when (and *catalog* *backend*) (visible-stored-routine key))))
             (namespace (sql-namespace-oid schema)))
        (when namespace
          (loop for (nil inputs oid) in native-entries
                when (and (if signature-oids
                              (equal signature-oids (mapcar #'sql-native-signature-type-oid inputs))
                              (equal types inputs))
                          (eql namespace (sql-native-routine-namespace-oid oid database native-transaction))
                          (not (and routine (eql oid (pg-routine-oid routine)))))
                  do (let ((native (sql-native-procedure-by-oid oid)))
                       (when native
                         (return-from sql-routine-by-signature (values native oid))))))
        (when routine (return (values routine (pg-routine-oid routine))))))))

(defun map-routine-signature-candidates (function name schemas &optional transaction all-arguments-p)
  "Visit visible descriptors, routine OIDs, argument OIDs and schemas in path order.
With ALL-ARGUMENTS-P, include output slots and report every candidate so
routine DDL can apply the full-signature catalog scan rules."
  (declare (dynamic-extent function))
  (let* ((database (if transaction (catalog-transaction-database transaction) (current-database)))
         (native-transaction (or transaction (and *backend* (backend-catalog-transaction *backend*))))
         (native-entries (visible-native-procedure-entries name database native-transaction))
         (routines nil)
         (seen (make-hash-table :test #'equal)))
    (flet ((collect-routine (signature routine)
             (declare (ignore signature))
             (push routine routines)))
      (declare (dynamic-extent #'collect-routine))
      (if transaction
          (catalog-map-visible-routines-named #'collect-routine (catalog-transaction-database transaction)
                                              name nil transaction)
          (catalog-map-visible-routines-named #'collect-routine (current-database) name)))
    (flet ((visit (routine oid types schema)
             ;; Scalar and variadic uses of PostgreSQL's "any" share a type OID.
             (let ((oids (mapcar #'sql-native-signature-type-oid types)))
               (when (or all-arguments-p (not (gethash oids seen)))
                 (unless all-arguments-p (setf (gethash oids seen) t))
                 (funcall function routine oid oids schema)))))
      (dolist (schema schemas)
        (let ((namespace (sql-namespace-oid schema)))
          (when namespace
            (loop for (nil types oid) in native-entries
                  when (and (eql namespace (sql-native-routine-namespace-oid oid database native-transaction))
                            (not (find oid routines :key #'pg-routine-oid)))
                    do (let ((routine (sql-native-procedure-by-oid oid)))
                         (when routine
                           (visit routine oid (if all-arguments-p
                                                  (append types (mapcar #'second (native-builtin-output-fields routine)))
                                                  types)
                                  schema))))))
        (dolist (routine routines)
          (when (string= schema (pg-routine-schema routine))
            (visit routine (pg-routine-oid routine)
                   (cond ((not all-arguments-p) (pg-routine-argument-types routine))
                         ((pg-routine-parameter-modes routine)
                          (mapcar #'second (procedure-parameter-declarations routine)))
                         (t (append (pg-routine-argument-types routine)
                                    (mapcar #'second (pg-routine-result-fields routine)))))
                   schema)))))))

(defun sql-regproc-candidates (name schemas &optional (types nil exact-p))
  "Return name matches by OID, hiding duplicate signatures later in SCHEMAS."
  ;; PostgreSQL's "any" has two internal type identifiers with one catalog
  ;; OID, so those lookups still compare catalog OIDs.
  (when (and exact-p (notany (lambda (type) (member type '(:any :variadic-any))) types))
    (let ((oid (nth-value 1 (sql-routine-by-signature name schemas types))))
      (return-from sql-regproc-candidates (when oid (list oid)))))
  (let ((matches nil)
        (input-oids (when exact-p (mapcar #'sql-native-signature-type-oid types))))
    (map-routine-signature-candidates
     (lambda (routine oid signature-oids schema)
       (declare (ignore routine schema))
       (when (or (not exact-p) (equal input-oids signature-oids))
         (push oid matches)))
     name schemas)
    matches))

(defun sql-reg-routine-name (parts)
  "Resolve a routine identity's optional database and explicit schema."
  (case (length parts)
    (1 (values (first parts) (effective-sql-search-path)))
    (2 (values (second parts) (list (first parts))))
    (3
     (unless (equal (first parts) (backend-database *backend*))
       (ereport "0A000" "cross-database references are not implemented: ~{~a~^.~}" parts))
     (values (third parts) (list (second parts))))
    (otherwise
     (ereport "42601" "improper qualified name (too many dotted names): ~{~a~^.~}" parts))))

(defun sql-regproc-input (text &optional procedure-p)
  "Resolve a routine name or signature, or read a numeric OID."
  (cond ((string= text "-") 0)
        ((and (plusp (length text)) (every (lambda (ch) (find ch "0123456789")) text))
         (sql-oid-input text))
        (t
         (multiple-value-bind (parts types)
             (if procedure-p
                 (parse-regprocedure-reference text)
                 (parse-regproc-reference text))
           (multiple-value-bind (name schemas) (sql-reg-routine-name parts)
             (flet ((lookup ()
                      (let ((matches (if procedure-p
                                         (sql-regproc-candidates name schemas types)
                                         (sql-regproc-candidates name schemas))))
                        (cond ((null matches) (ereport "42883" "function ~s does not exist" text))
                              ((rest matches) (ereport "42725" "more than one function named ~s" text))
                              (t (first matches))))))
               (if (sb-thread:holding-mutex-p *write-lock*)
                   (lookup)
                   (with-write-lock (lookup)))))))))

(defun call-with-soft-identity-input (input &rest arguments)
  "Use normal identity input with PostgreSQL's soft lookup errors."
  (declare (dynamic-extent arguments))
  (handler-case (apply input arguments)
    (pg-error (condition)
      (if (member (pg-error-sqlstate condition)
                  '("22P02" "22003" "42602" "42704" "42725" "42883" "42P02" "54023" "3F000")
                  :test #'string=)
          +null+
          (error condition)))))

(defun sql-to-regprocedure (name)
  (call-with-soft-identity-input #'sql-regproc-input name t))

(defun sql-to-regproc (name)
  (call-with-soft-identity-input #'sql-regproc-input name))

(defun sql-to-regnamespace (name)
  (call-with-soft-identity-input #'sql-regnamespace-input name))

(defun sql-to-regcollation (name)
  (call-with-soft-identity-input #'sql-regcollation-input name))

(defun sql-to-regtype (name)
  (if (every (lambda (character) (find character '(#\Space #\Tab #\Newline #\Return #\Page))) name)
      +null+
      (call-with-soft-identity-input #'sql-regtype-input name)))

(defun sql-to-regoperator (name)
  (call-with-soft-identity-input #'sql-regoperator-input name))

(defun sql-routine-by-oid (oid)
  "Return the current catalog descriptor for OID and metadata for a native descriptor.
A stored descriptor includes the transaction-visible signature and generation."
  (let ((stored (when (and *catalog* *backend*) (sql-stored-routine-by-oid oid))))
    (if stored (values stored) (sql-native-procedure-by-oid oid))))

(defun sql-routine-identity-by-oid (oid)
  "Return catalog identity by OID independently of search path."
  (multiple-value-bind (routine metadata) (sql-routine-by-oid oid)
    (typecase routine
      (scalar-builtin
       (multiple-value-bind (name namespace) (sql-native-routine-visible-identity oid (first metadata))
         (values name (second metadata) (sql-regnamespace-output namespace))))
      (pg-routine (values (pg-routine-name routine) (pg-routine-argument-types routine)
                          (pg-routine-schema routine))))))

(defun sql-regproc-output (oid &optional procedure-p)
  "Render a routine OID, including its exact input signature for regprocedure."
  (when (zerop oid) (return-from sql-regproc-output "-"))
  (flet ((render ()
           (multiple-value-bind (name types schema) (sql-routine-identity-by-oid oid)
             (unless name (return-from sql-regproc-output (format nil "~d" oid)))
             (let* ((path (effective-sql-search-path))
                    (matches (if procedure-p
                                 (sql-regproc-candidates name path types)
                                 (sql-regproc-candidates name path)))
                    (identifier (catalog-display-identifier name))
                    (qualified (if (equal matches (list oid))
                                   identifier
                                   (format nil "~a.~a" (catalog-display-identifier schema) identifier))))
               (if procedure-p
                   (format nil "~a(~{~a~^,~})" qualified
                           (mapcar (lambda (type) (sql-format-type-name type +null+)) types))
                   qualified)))))
    (if (sb-thread:holding-mutex-p *write-lock*)
        (render)
        (with-write-lock (render)))))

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

(defun mixed-routine-input-types (candidate)
  (if (pg-routine-p candidate)
      (pg-routine-argument-types candidate)
      (scalar-builtin-argument-types candidate)))

(defun refine-untyped-routine-candidates (ties arguments input-types)
  "Apply PostgreSQL's string-category bias and then prefer types within each category."
  (let ((slots nil))
    (loop for argument in arguments for position from 0
          when (in-unknown-constant-p argument)
            do (let* ((types (mapcar (lambda (entry) (nth position (funcall input-types entry)))
                                     ties))
                      (categories (remove-duplicates (mapcar #'sql-type-catalog-category types)))
                      (category (if (member #\S categories) #\S
                                    (unless (rest categories) (first categories)))))
                 (unless category (return-from refine-untyped-routine-candidates ties))
                 (push (list position category
                             (some (lambda (type)
                                     (and (eql category (sql-type-catalog-category type)) (sql-type-catalog-preferred-p type)))
                                   types))
                       slots)))
    (or (remove-if-not
         (lambda (candidate)
           (let ((types (funcall input-types candidate)))
             (loop for (position category prefer-p) in slots for type = (nth position types)
                   always (and (eql category (sql-type-catalog-category type))
                               (or (not prefer-p) (sql-type-catalog-preferred-p type))))))
         ties)
        ties)))

(defun refine-routine-candidates-with-known-type (candidates arguments input-types native-p)
  "Use the common known input type if it makes exactly one tied candidate viable."
  (when (and (rest candidates) (some #'in-unknown-constant-p arguments))
    (let ((known-types (remove-duplicates
                        (loop for argument in arguments
                              unless (in-unknown-constant-p argument) collect (expr-type argument)))))
      (when (and known-types (null (rest known-types)))
        (let* ((type (first known-types))
               (typed (mapcar (lambda (argument)
                                (if (in-unknown-constant-p argument)
                                    (list :parameter 0 :type type)
                                    argument))
                              arguments))
               (matches
                 (remove-if-not (lambda (candidate)
                                  (if (funcall native-p candidate)
                                      (scalar-builtin-match-p candidate typed)
                                      (loop for formal in (funcall input-types candidate)
                                            for argument in typed
                                            always (sql-implicit-coercion-p (expr-type argument) formal))))
                                candidates)))
          (when (and matches (null (rest matches)))
            (return-from refine-routine-candidates-with-known-type matches))))))
  candidates)

(defun rank-routine-input-candidates (candidates arguments input-types native-p)
  "Return the strongest viable signatures in the caller's input order."
  (unless (rest candidates)
    (return-from rank-routine-input-candidates candidates))
  (let ((best-score -1)
        (ties nil))
    (dolist (candidate candidates)
      (let ((score (score-routine-input-types (funcall input-types candidate) arguments)))
        (cond ((> score best-score)
               (setf best-score score ties (list candidate)))
              ((= score best-score)
               (push candidate ties)))))
    (if (rest ties)
        (refine-routine-candidates-with-known-type
         (refine-untyped-routine-candidates (nreverse ties) arguments input-types)
         arguments input-types native-p)
        ties)))

(defun positional-routine-parameter-types (routine arguments &optional explicit-variadic-p)
  "Resolve positional parameter types after selecting a catalog candidate."
  (let ((types (positional-call-input-types routine (length arguments) explicit-variadic-p)))
    (when (scalar-builtin-p routine)
      (check-trunc-overload-ambiguity (scalar-builtin-name routine) arguments)
      (when (eq (scalar-builtin-implicit-arguments-p routine) :array-comparison)
        (let ((type (array-comparison-input-type arguments)))
          (return-from positional-routine-parameter-types (list type type))))
      (when (eq (scalar-builtin-implicit-arguments-p routine) :array-search)
        (return-from positional-routine-parameter-types
          (array-search-input-types (scalar-builtin-name routine) arguments)))
      (when (equal types '(:anycompatible :anycompatiblearray))
        (let ((type (width-bucket-threshold-type arguments)))
          (return-from positional-routine-parameter-types
            (list type (width-bucket-threshold-array-type type))))))
    types))

(defun rank-positional-callable-candidates (raw arguments stored native resolve-native-p &optional explicit-variadic-p)
  "Rank viable positional signatures when a stored choice or inference is in play."
  (let ((stored (remove-if-not
                 (lambda (routine)
                   (let ((layout (stored-routine-argument-layout routine raw explicit-variadic-p)))
                     (and layout (stored-routine-input-match-p routine arguments layout))))
                 stored)))
    (when (or stored resolve-native-p)
      (let ((native (remove-if-not
                     (lambda (builtin) (scalar-builtin-match-p builtin arguments))
                     native)))
        (values (rank-routine-input-candidates
                 (append native stored) arguments
                 (lambda (routine) (positional-call-input-types routine (length raw) explicit-variadic-p))
                 #'scalar-builtin-p)
                t)))))

(defun index-native-call-needs-qualification-p (name arguments)
  "Check whether the index call's cooked input types keep its native binding visible."
  (let* ((arity (length arguments))
         (stored (stored-routine-candidates name nil arity)))
    (when stored
      (let ((builtins (gethash name *scalar-builtin-descriptors*)))
        (if (or (some #'scalar-builtin-variadic-analyzer builtins)
                (scalar-builtin-named-parameters builtins))
            t
            (multiple-value-bind (visible-stored visible-native)
                (visible-positional-routine-overloads stored builtins arity)
              (let ((ranked (rank-positional-callable-candidates
                             arguments arguments visible-stored visible-native t)))
                (not (and (null (cdr ranked)) (scalar-builtin-p (first ranked)))))))))))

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

(defun visible-stored-routine (signature &optional committed)
  (let ((transaction (backend-catalog-transaction *backend*)))
    (if transaction
        (catalog-transaction-lookup transaction :routine signature committed)
        (gethash signature (or committed (database-routines (current-database)))))))

(defun visible-prepared-stored-routine (signature)
  "Use the same catalog as SELECT overload resolution for saved call sites."
  (visible-stored-routine signature
                          (when *use-portal-routine-catalog*
                            (backend-portal-routine-catalog *backend*))))

(defun prepared-routine-bindings-current-p (bindings)
  "An unchanged catalog descriptor retains its binding across overload additions."
  (and bindings
       (equal (prepared-routine-bindings-search-path bindings) (effective-sql-search-path))
       (let ((calls (prepared-routine-bindings-calls bindings)))
         (or (null calls)
             (loop for binding being the hash-values of calls
                   always (or (native-call-binding-p binding)
                              (sql-native-procedure-by-oid (pg-routine-oid binding))
                              (eq binding (visible-prepared-stored-routine (pg-routine-signature binding)))))))
       (loop for (key oid version) in (prepared-routine-bindings-regclass-literals bindings)
             always (or (zerop oid) (sql-system-relation-definition oid)
                        (multiple-value-bind (current-oid current-version)
                            (call-with-no-lock-relation-cache key t)
                          (and (eql oid current-oid) (equal version current-version)))))
       (let ((relations (prepared-routine-bindings-relations bindings))
             (*prepared-routine-bindings* nil))
         (or (null relations)
             (loop for reference being the hash-keys of relations using (hash-value observation)
                   for table = (if (integerp reference)
                                   (find-table-by-oid reference)
                                   (lookup-sql-relation reference))
                   always (and (eq table (car observation))
                               (equal (cdr observation)
                                      (catalog-relation-definition-version table))))))))

(defun refresh-prepared-routine-bindings ()
  "Revalidate saved selections under the same catalog lock as query analysis."
  (when (and *prepared-routine-bindings*
             (not (prepared-routine-bindings-current-p *prepared-routine-bindings*)))
    (setf *prepared-routine-bindings*
          (make-prepared-routine-bindings :search-path (effective-sql-search-path))
          *prepared-coercions* nil
          *record-prepared-coercions-p* t)))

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

(defun native-scalar-call-binding-p (binding)
  (and (consp binding) (eq (car binding) :native-scalar)))

(defun native-call-binding-p (binding)
  (or (eq binding :native)
      (native-scalar-call-binding-p binding)
      (and (consp binding) (eq (car binding) :native-aggregate-window))))

(defun analyzed-native-call-binding (raw analyzed properties)
  "Keep the exact native signature and the implementation name for an alias."
  (let ((signature (getf properties :builtin-argument-types :unbound))
        (name (second analyzed)))
    (cond ((eq signature :unbound) :native)
          ((and (stringp name) (not (equal name (second raw))))
           (list* :native-scalar name signature))
          (t (cons :native-scalar signature)))))

(defun native-scalar-binding-name (binding raw-name)
  "Read the canonical name from an alias binding or an older call's syntax."
  (if (stringp (second binding)) (second binding) raw-name))

(defun native-scalar-binding-signature (binding)
  (if (stringp (second binding)) (cddr binding) (cdr binding)))

(defun native-scalar-binding-candidates (name candidates signature)
  "Keep canonical and default-projected candidates belonging to the saved overload."
  (or (remove-if-not (lambda (candidate)
                       (equal signature
                              (scalar-builtin-canonical-signature candidate)))
                     candidates)
      (ereport "42883" "saved native function ~a with signature ~a does not exist"
               name signature)))

(defvar *plpgsql-call-destinations* nil
  "Map analyzed variable references to their cells during static procedural CALL analysis.")

(defun plpgsql-call-destination (expression)
  (when *plpgsql-call-destinations*
    (gethash expression *plpgsql-call-destinations*)))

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

(defun record-prepared-routine-selection (expr winner)
  "Track selected routines, including fixed calls expanded from a stored view."
  (when (and *prepared-routine-bindings* winner)
    (let* ((state *prepared-routine-bindings*)
           (calls (or (prepared-routine-bindings-calls state)
                      (setf (prepared-routine-bindings-calls state)
                            (make-hash-table :test #'eq)))))
      (setf (gethash expr calls) winner))))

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

(defun view-call-site-binding (expr)
  "Read the saved callable identity, with native binding for older views."
  (or (getf (cdddr expr) :view-routine-binding)
      (when (and (eq *persistent-expression-context* :view)
                 (null *view-routine-bindings*))
        :native)))

(defun record-view-call-site-binding (expr identity)
  (when (and *view-routine-bindings* (null (view-call-site-binding expr)))
    (setf (gethash expr *view-routine-bindings*) identity)))

(defun pack-raw-view-variadic-tail (operands fixed-count array-type)
  "Keep a saved positional tail as one explicitly typed array operand."
  (append (subseq operands 0 fixed-count)
          (list (list :cast (list :array-literal (nthcdr fixed-count operands)) array-type -1))))

(defun record-view-routine-array-tail (expr properties)
  "Remember positional array packing before storing a bound call's syntax."
  (when (and *view-routine-array-tails*
             (not (getf (cdddr expr) :variadic))
             (not (find :named-arg (third expr) :key #'first)))
    (let* ((signature (getf properties :routine-signature))
           (types (or (third signature) (getf properties :builtin-argument-types)))
           (array-type (car (last types)))
           (arity (length (third expr)))
           (formal-count (length types)))
      (when (and array-type (sql-array-element-type array-type) (>= arity formal-count))
        (cond ((getf properties :variadic)
               (setf (gethash expr *view-routine-array-tails*)
                     (cons (1- formal-count) array-type)))
              ((and signature (= arity formal-count))
               ;; An ordinary stored array slot may become variadic under
               ;; the same OID. Keep the saved array as one operand.
               (setf (gethash expr *view-routine-array-tails*) :explicit)))))))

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

(defun legacy-view-variadic-operands (expr binding replacement)
  "Restore omitted packing in saved calls bound to an original native variadic signature."
  (when (and (native-scalar-call-binding-p binding)
             (not (pg-routine-variadic-element-type replacement))
             (not (getf (cdddr expr) :variadic))
             (not (find :named-arg (third expr) :key #'first)))
    (let* ((signature (native-scalar-binding-signature binding))
           (entry (native-procedure-entry (native-scalar-binding-name binding (second expr))
                                          signature))
           (oid (third entry))
           (native (when oid (sql-native-procedure-by-oid oid))))
      (when (and native (scalar-builtin-catalog-variadic-element-type native)
                 (>= (length (third expr)) (length signature)))
        (pack-raw-view-variadic-tail (third expr) (1- (length signature))
                                     (car (last signature)))))))

(defun legacy-stored-view-variadic-call (expr binding replacement scope)
  "Recover array binding from the shape of an older stored-routine view call."
  (when (and (consp binding) (integerp (car binding))
             (not (getf (cdddr expr) :variadic))
             (not (find :named-arg (third expr) :key #'first)))
    (let* ((operands (third expr))
           (types (pg-routine-argument-types replacement))
           (array-type (car (last types)))
           (element-type (and array-type (sql-array-element-type array-type)))
           (arity (length operands))
           (formal-count (length types))
           (variadic-p (pg-routine-variadic-element-type replacement)))
      (when (and element-type (>= arity formal-count))
        (let ((source-type
                (when (= arity formal-count)
                  (let ((input (analyze-expr (car (last operands)) scope)))
                    (unless (in-unknown-constant-p input) (expr-type input))))))
          (cond ((and variadic-p source-type
                      (not (sql-implicit-coercion-p source-type element-type))
                      (sql-implicit-coercion-p source-type array-type))
                 (values operands t))
                ((and (not variadic-p)
                      (or (> arity formal-count)
                          (and source-type
                               (sql-implicit-coercion-p source-type element-type)
                               (not (sql-implicit-coercion-p source-type array-type)))))
                 (values (pack-raw-view-variadic-tail operands (1- formal-count) array-type)
                         nil))))))))

(defun analyze-scalar-call-site (expr table &optional lookup-arguments)
  "Analyze a bound view call or select and record an ordinary call's identity."
  (let* ((options (cdddr expr))
         (binding (view-call-site-binding expr))
         (selected (when binding (effective-view-scalar-binding expr binding)))
         (result
           (cond
             ((pg-routine-p selected)
              (record-prepared-routine-selection expr selected)
              (multiple-value-bind (operands explicit-p)
                  (legacy-stored-view-variadic-call expr binding selected table)
                (analyze-stored-routine-call (pg-routine-name selected)
                                             (or operands (legacy-view-variadic-operands expr binding selected)
                                                 (third expr))
                                             table (list selected)
                                             (if explicit-p (list* :variadic t options) options))))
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
        (record-view-routine-array-tail expr properties)
        (record-view-call-site-binding
         expr (if oid (cons oid (getf properties :routine-signature))
                  (analyzed-native-call-binding expr result properties)))))
    result))

(defun expression-contains-column-p (form)
  "Detect row references in local executable operands, including IN lists."
  (some-local-plan-expression
   (lambda (node walk)
     (declare (ignore walk))
     (member (first node) '(:col :whole-row :tableoid)))
   form))

(defun in-unknown-constant-p (expr)
  (and (eq (first expr) :const)
       (not (getf (cddr expr) :explicit-cast))
       (or (stringp (second expr)) (eq (second expr) +null+))))

(defvar *view-constant-sources* nil
  "Map analyzed unknown strings back to their original view syntax nodes.")

(defun view-constant-source (expression)
  ;; UNION planning may copy the analyzed constant but keeps its string.
  (when *view-constant-sources*
    (or (gethash expression *view-constant-sources*)
        (and (stringp (second expression))
             (gethash (second expression) *view-constant-sources*)))))

(defun bind-persistent-constant (syntax constant)
  "Keep resolved literals in views and record persistent catalog identities."
  (let* ((type (expr-type constant))
         (named-relation (when (and *persistent-expression-context* (eq type :regtype)
                                    (integerp (second constant)))
                           (sql-composite-row-type-by-oid (second constant) t)))
         (oid (and *persistent-expression-context*
                   (member type '(:regproc :regprocedure))
                   (integerp (second constant))
                   (second constant))))
    (when (and oid (plusp oid) (sql-stored-routine-by-oid oid))
      (setf (getf (cddr constant) :stored-routine-literal-oid) oid))
    (when (and *persistent-expression-context* (eq type :regclass)
               (integerp (second constant))
               (or (find-table-by-oid (second constant))
                   (let ((index (find-index-by-oid (second constant))))
                     (and index (pg-index-logical-visible-p index)))))
      (setf (getf (cddr constant) :stored-relation-literal-oid) (second constant)))
    (when named-relation
      (setf (getf (cddr constant) :stored-relation-literal-oid) (pg-class-oid named-relation)))
    (when (and *view-literal-bindings* syntax
               (or (and (eq type :regclass)
                        ;; Sequence calls already selected their durable syntax.
                        (not (gethash syntax *view-literal-bindings*)))
                   named-relation
                   (member type '(:regproc :regprocedure))
                   (member (or (sql-array-element-type type) type)
                           '(:date :time :timetz :timestamp :timestamptz :interval))))
      (setf (gethash syntax *view-literal-bindings*)
            (list :view-bound-constant constant (target-default-name syntax)))))
  constant)

(defun cast-sql-text-literal (text type typmod)
  "Reuse the value resolved at Parse when reanalyzing a prepared statement."
  (if (and (stringp text) (or *prepared-coercions* *record-prepared-coercions-p*))
      (let ((key (list text type typmod)))
        (multiple-value-bind (value found-p)
            (when *prepared-coercions* (gethash key *prepared-coercions*))
          (cond (found-p value)
                ((and (eq type :regclass) *prepared-routine-bindings*
                      *record-prepared-coercions-p*)
                 (multiple-value-bind (oid version observation-key)
                     (resolve-sql-regclass-input text t t)
                   (push (list observation-key oid version)
                         (prepared-routine-bindings-regclass-literals *prepared-routine-bindings*))
                   (remember-prepared-coercion key oid)))
                (t (remember-prepared-coercion key (sql-cast-value text :text type typmod t))))))
      (sql-cast-value text :text type typmod t)))

(defun coerce-in-constant (expr type &optional (typmod -1))
  "Coerce unknown literals through the shared SQL type input functions."
  (if (in-unknown-constant-p expr)
      (let ((constant (list :const (cast-sql-text-literal (second expr) type typmod)
                            :type type :typmod typmod)))
        ;; Folding replaces the literal at the clause's syntactic site.
        (when (and (member :collate-clause-p expr)
                   (plusp (sql-type-collation-oid type)))
          (annotate-expression-collation constant (expr-collation expr) t)
          (nconc constant (list :collate-clause-p t)))
        (bind-persistent-constant (view-constant-source expr) constant))
      expr))

(defun coerce-numeric-expression-to-oid (expression)
  "Preserve C's int4 binary cast and int8 checked conversion in OID operators.
Keep a registered input type during deparsing so its output can name the object."
  (let ((source (expr-type expression)))
    (if (or (member source '(:int2 :int4 :int8))
            (pg.sql-types::sql-oid-alias-type-p source))
        (if (and (eq (first expression) :const)
                 (not (and *rendering-bound-view-p*
                           (pg.sql-types::sql-oid-alias-type-p source))))
            (list :const (sql-cast-value (second expression) source :oid -1)
                  :type :oid :typmod -1 :explicit-cast t)
            (list :cast expression :type :oid :typmod -1))
        expression)))

(defun in-list-common-type (expressions)
  "Choose the supported common type for the non-column operands of IN."
  (let* ((types (mapcar #'expr-type (remove-if #'in-unknown-constant-p expressions)))
         (type (or (first types) :text))
         (category (cond ((member type '(:int2 :int4 :int8 :oid :numeric :float4 :float8)) :numeric)
                         ((member type '(:text :varchar :name)) :string)
                         ((eq type :bool) :bool)
                         (t type))))
    (unless (every (lambda (item)
                     (case category
                       (:numeric (member item '(:int2 :int4 :int8 :oid :numeric :float4 :float8)))
                       (:string (member item '(:text :varchar :name)))
                       (:bool (eq item :bool))
                       (otherwise (eq item type))))
                   types)
      (return-from in-list-common-type nil))
    (when (eq category :numeric)
      (cond ((member :oid types) (setf type :oid))
            ((member :float8 types) (setf type :float8))
            ((member :float4 types) (setf type :float4))
            ((member :numeric types) (setf type :numeric))
            ((member :int8 types) (setf type :int8))
            ((member :int4 types) (setf type :int4))))
    (when (and (eq category :string) (member :text types)) (setf type :text))
    type))

(defun coerce-in-operands (expressions)
  (let ((type (in-list-common-type expressions)))
    (when type
      (mapcar (lambda (expr)
                (if (member type '(:numeric :float4 :float8))
                    (coerce-common-expression expr type)
                    (let ((coerced (coerce-in-constant expr type)))
                      (if (eq type :oid) (coerce-numeric-expression-to-oid coerced) coerced))))
              expressions))))

(defun analyze-comparison-operands (left right &optional (operator "=") preserve-mixed-datetime-p)
  "Coerce unknown constants, and resolve new catalog types before value comparison.
JSON has no comparison operators, even though its stored value is text."
  (when (and (or (eq (expr-type left) :aclitem) (eq (expr-type right) :aclitem))
             (not (or (string= operator "=") (distinctness-operator-p operator))))
    (report-operator-resolution-error operator (list left right)))
  (cond
    ((and (in-unknown-constant-p left) (not (in-unknown-constant-p right)))
     (setf left (coerce-in-constant left (expr-type right))))
    ((and (in-unknown-constant-p right) (not (in-unknown-constant-p left)))
     (setf right (coerce-in-constant right (expr-type left)))))
  (when (or (eq (expr-type left) :aclitem) (eq (expr-type right) :aclitem))
    (unless (and (eq (expr-type left) :aclitem) (eq (expr-type right) :aclitem))
      (report-operator-resolution-error operator (list left right)))
    (return-from analyze-comparison-operands (list left right)))
  (when (or (eq (expr-type left) :xid) (eq (expr-type right) :xid))
    (unless (and (member operator '("=" "<>") :test #'string=)
                 (eq (expr-type left) :xid)
                 (member (expr-type right) '(:xid :int2 :int4)))
      (report-operator-resolution-error operator (list left right)))
    (return-from analyze-comparison-operands
      ;; The C cross-type comparison interprets the signed input's bits as an XID.
      (list left (if (eq (expr-type right) :xid)
                     right
                     (list :cast right :type :oid :typmod -1 :xid-comparison-p t)))))
  (when (and (or (eq (expr-type left) :oid8) (eq (expr-type right) :oid8))
             (every (lambda (expression) (member (expr-type expression) '(:int2 :int4 :int8 :oid8)))
                    (list left right)))
    (unless (eq (expr-type left) :oid8) (setf left (list :cast left :type :oid8 :typmod -1)))
    (unless (eq (expr-type right) :oid8) (setf right (list :cast right :type :oid8 :typmod -1))))
  (flet ((oid-family-p (type)
           (or (eq type :oid) (pg.sql-types::sql-oid-alias-type-p type))))
    (when (and (or (oid-family-p (expr-type left)) (oid-family-p (expr-type right)))
               (every (lambda (expression)
                        (let ((type (expr-type expression)))
                          (or (oid-family-p type) (member type '(:int2 :int4 :int8)))))
                      (list left right)))
      (setf left (coerce-numeric-expression-to-oid left)
            right (coerce-numeric-expression-to-oid right))))
  (let ((left-type (expr-type left)) (right-type (expr-type right)))
    (when (or (member left-type '(:char :int2vector))
              (member right-type '(:char :int2vector)))
      (cond
        ((eq left-type right-type))
        ((and (member left-type '(:char :text :varchar :name))
              (member right-type '(:char :text :varchar :name)))
         (setf left (list :cast left :type :text :typmod -1)
               right (list :cast right :type :text :typmod -1)))
        (t (ereport "42883" "operator does not exist for ~a and ~a" left-type right-type)))))
  (when (mixed-datetime-comparison-p (expr-type left) (expr-type right))
    (when preserve-mixed-datetime-p
      (return-from analyze-comparison-operands (list left right)))
    (let ((type (cond ((or (eq (expr-type left) :timestamptz) (eq (expr-type right) :timestamptz)) :timestamptz)
                      (t :timestamp))))
      (unless (eq (expr-type left) type) (setf left (list :cast left :type type :typmod -1)))
      (unless (eq (expr-type right) type) (setf right (list :cast right :type type :typmod -1)))))
  (when (or (member (expr-type left) '(:float4 :float8))
            (member (expr-type right) '(:float4 :float8)))
    (let ((type (if (and (eq (expr-type left) :float4) (eq (expr-type right) :float4)) :float4 :float8)))
      (unless (and (member (expr-type left) '(:int2 :int4 :int8 :numeric :float4 :float8))
                   (member (expr-type right) '(:int2 :int4 :int8 :numeric :float4 :float8)))
        (ereport "42883" "operator does not exist for ~a and ~a" (expr-type left) (expr-type right)))
      (unless (eq (expr-type left) type) (setf left (list :cast left :type type :typmod -1)))
      (unless (eq (expr-type right) type) (setf right (list :cast right :type type :typmod -1)))))
  (when (and (not (eq (expr-type left) (expr-type right)))
             (member (expr-type left) '(:bit :varbit))
             (member (expr-type right) '(:bit :varbit)))
    (return-from analyze-comparison-operands
      (list (coerce-common-expression left :varbit) (coerce-common-expression right :varbit))))
  (let ((left-type (expr-type left)) (right-type (expr-type right)))
    (when (and (not (eq left-type right-type))
               (or (eq left-type :oidvector) (eq right-type :oidvector)))
      (report-operator-resolution-error operator (list left right)))
    (when (or (eq left-type :json) (eq right-type :json))
      (ereport "42883" "operator does not exist for json"))
    (unless (or (eq left-type right-type)
                (and (member left-type '(:int2 :int4 :int8 :numeric)) (member right-type '(:int2 :int4 :int8 :numeric)))
                (and (member left-type '(:text :varchar :name))
                     (member right-type '(:text :varchar :name))))
      (ereport "42883" "operator does not exist for ~a and ~a" left-type right-type)))
  (list left right))

(defun resolve-in-list-parameters (raw-left left raw-items items scope)
  "Resolve bare IN operands after grouping right-hand expressions without columns."
  (let* ((nonvars (remove-if (lambda (item) (and item (expression-contains-column-p item))) items))
         (common-type (when (cdr nonvars)
                        (in-list-common-type (remove nil (cons left nonvars)))))
         (resolved-left (or left (when common-type
                                   (resolve-deferred-query-parameter raw-left common-type scope)))))
    (values
     (loop for raw in raw-items
           for item in items
           for grouped-p = (and common-type (not (and item (expression-contains-column-p item))))
           collect
           (progn
             (unless (or left common-type)
               (let ((type (comparison-parameter-type item)))
                 (unless type (report-unresolved-query-parameter (second (query-parameter-under-collation raw-left))))
                 (setf resolved-left (resolve-deferred-query-parameter raw-left type scope))))
             (or item
                 (let ((type (if grouped-p common-type (comparison-parameter-type left))))
                   (unless type (report-unresolved-query-parameter (second (query-parameter-under-collation raw))))
                   (resolve-deferred-query-parameter raw type scope)))))
     resolved-left)))

(defun analyze-in-expression (expr table)
  "Match C transformAExprIn grouping, common types, and per-comparison coercion."
  (let* ((raw-left (second expr))
         (raw-items (third expr))
         (left (analyze-common-type-input raw-left table t))
         (items (mapcar (lambda (item) (analyze-common-type-input item table t)) raw-items)))
    (when (or (null left) (member nil items))
      (multiple-value-setq (items left)
        (resolve-in-list-parameters raw-left left raw-items items table)))
    (when (fourth expr)
      (let ((acl-peer (find :aclitem items :key #'expr-type)))
        (when (or acl-peer (eq (expr-type left) :aclitem))
          (report-operator-resolution-error "<>" (list left (or acl-peer (first items)))))))
    (let* ((nonvars (remove-if #'expression-contains-column-p items))
           (vars (remove-if-not #'expression-contains-column-p items))
           (array (when (> (length nonvars) 1)
                    (coerce-in-operands (cons left nonvars))))
           (comparisons (mapcar (lambda (item) (analyze-comparison-operands left item "=" t))
                                (if array vars items))))
      (list :in left items (fourth expr) :type :bool :typmod -1
            :array-left (first array) :array-items (rest array)
            :comparisons comparisons))))

(defun map-analyzed-in-operands (function expression)
  "Copy an analyzed IN expression and map its scalar and comparison operands."
  (let ((copy (copy-list expression))
        (options (cddddr expression)))
    (setf (second copy) (funcall function (second expression))
          (third copy) (mapcar function (third expression))
          (getf (cddddr copy) :array-left)
          (when (getf options :array-left)
            (funcall function (getf options :array-left)))
          (getf (cddddr copy) :array-items)
          (mapcar function (getf options :array-items))
          (getf (cddddr copy) :comparisons)
          (mapcar (lambda (pair) (mapcar function pair))
                  (getf options :comparisons)))
    copy))

(defun map-analyzed-array-access-operands (function expression)
  "Copy array access for constant folding, with bounds before the base.
Visit present uppers before lowers and preserve omitted bounds."
  (let* ((copy (copy-list expression))
         (indices (third expression))
         (mapped
           (ecase (first expression)
             (:array-subscript (mapcar function indices))
             (:array-slice
              (flet ((map-bound (bound) (when bound (funcall function bound))))
                (let* ((uppers (mapcar (lambda (pair) (map-bound (second pair))) indices))
                       (lowers (mapcar (lambda (pair) (map-bound (first pair))) indices)))
                  (mapcar #'list lowers uppers)))))))
    (setf (third copy) mapped
          (second copy) (funcall function (second expression)))
    copy))

(defun analyze-named-row-cast (raw target scope)
  "Coerce a RowExpr positionally against the current live columns, as in coerce_record_to_complex."
  (let* ((oid (resolve-named-row-type target))
         (fields (named-row-fields oid)))
    (when *view-literal-bindings*
      ;; Replace only the type syntax so the row's arguments still acquire their own bindings.
      (setf (gethash target *view-literal-bindings*)
            (list :named-row (second target) (third target) oid)))
    (when (and (eq (first raw) :const) (eq (second raw) +null+))
      (return-from analyze-named-row-cast
        (list :const +null+ :explicit-cast t :type :record :typmod -1 :fields fields :row-type-oid oid)))
    (unless (eq (first raw) :row-constructor)
      (let ((expression (analyze-expr raw scope)))
        (if (eql oid (expression-named-row-type-oid expression))
            (return-from analyze-named-row-cast expression)
            (ereport "42846" "cannot cast type ~a to ~a"
                     (sql-type-display-name (expr-type expression)) (sql-named-row-type-output oid)))))
    (unless (= (length (second raw)) (length fields))
      (ereport "42846" "cannot cast type record to ~a" (sql-named-row-type-output oid)))
    (list :row-constructor
          (loop for element in (second raw)
                for (nil type typmod) in fields
                collect (analyze-expr (list :cast element type typmod) scope))
          :type :record :typmod -1 :fields fields :row-type-oid oid)))

(defun analyze-cast-expression (expression scope)
  (let ((raw (second expression))
        (target (third expression))
        (typmod (fourth expression)))
    (when (named-row-syntax-p target)
      (return-from analyze-cast-expression (analyze-named-row-cast raw target scope)))
    (infer-query-parameter-type raw target)
    ;; Untyped strings and NULL have a known source type. They do not need
    ;; an intermediate analyzed constant before the cast can be folded.
    (when (and (eq (first raw) :const)
               (or (stringp (second raw)) (eq (second raw) +null+)))
      (sql-expression-type-description target)
      (let ((constant
              (list :const (cast-sql-text-literal (second raw) target typmod)
                    :explicit-cast t :type target :typmod typmod)))
        (return-from analyze-cast-expression
          (bind-persistent-constant expression constant))))
    (let* ((int2vector-literal (and (eq target :int2vector) (eq (first raw) :array-literal)))
           (argument
             (cond ((and (eq (first raw) :collate)
                         *query-parameter-types*
                         (untyped-query-parameter-p (query-parameter-under-collation raw)))
                    (resolve-deferred-query-parameter raw target scope))
                   ((and (or (sql-array-element-type target) int2vector-literal)
                         (eq (first raw) :array-literal))
                    (analyze-array-literal raw scope (if int2vector-literal :int2
                                                         (sql-array-element-type target))))
                   (t (analyze-expr raw scope))))
           (source (expr-type argument)))
      (sql-expression-type-description target)
      (unless (or int2vector-literal (sql-cast-allowed-p source target))
        (ereport "42846" "cannot cast type ~a to ~a" source target))
      (if (and (eq source target)
               ;; A procedural CALL destination survives only a cast that leaves its type and typmod intact.
               (if (plpgsql-call-destination argument)
                   (= typmod (expr-typmod argument))
                   (and (= typmod -1) (not (eq target :bit)))))
          (progn
            (when (and (eq (first argument) :const) (member target '(:int2 :int4 :int8)))
              (sql-cast-value (second argument) source target typmod))
            argument)
          (inherit-expression-collation
           (list :cast argument :type target :typmod typmod) (list argument))))))

(defun analyze-array-concatenation (left right)
  (let* ((lt (expr-type left))
         (rt (expr-type right))
         (left-array-p (sql-array-element-type lt))
         (right-array-p (sql-array-element-type rt))
         (type (cond
                 ((and left-array-p (in-unknown-constant-p right)) lt)
                 ((and right-array-p (in-unknown-constant-p left)) rt)
                 ((and left-array-p right-array-p)
                  (cond ((sql-implicit-coercion-p rt lt) lt)
                        ((sql-implicit-coercion-p lt rt) rt))))))
    (when type
      (let ((left (coerce-common-expression left type))
            (right (coerce-common-expression right type)))
        (inherit-expression-collation
         (list :concat left right :type type :typmod -1)
         (list left right))))))

(defun prepare-text-concat-operand (argument)
  "Compact an ASCII text literal once, outside per-row evaluation."
  (let* ((operand (cast-expression-to-text argument))
         (value (and (eq (first operand) :const) (second operand))))
    (if (and (stringp value) (not (typep value 'base-string))
             (every (lambda (character) (< (char-code character) 128)) value))
        (list* :const (coerce value 'base-string) (cddr operand))
        operand)))

(defun analyze-text-concatenation (left right)
  "Resolve textcat and text/anynonarray overloads without treating arrays as text."
  (when (and (or (and (eq (expr-type left) :jsonb) (not (in-unknown-constant-p left)))
                 (and (eq (expr-type right) :jsonb) (not (in-unknown-constant-p right))))
             (every (lambda (argument)
                      (or (in-unknown-constant-p argument)
                          (eq (expr-type argument) :jsonb)))
                    (list left right)))
    (return-from analyze-text-concatenation
      (list :concat (coerce-common-expression left :jsonb)
            (coerce-common-expression right :jsonb) :type :jsonb :typmod -1)))
  (when (and (or (and (eq (expr-type left) :bytea) (not (in-unknown-constant-p left)))
                 (and (eq (expr-type right) :bytea) (not (in-unknown-constant-p right))))
             (every (lambda (argument)
                      (or (in-unknown-constant-p argument)
                          (eq (expr-type argument) :bytea)))
                    (list left right)))
    (return-from analyze-text-concatenation
      (list :concat (coerce-common-expression left :bytea)
            (coerce-common-expression right :bytea) :type :bytea :typmod -1)))
  (when (and (or (member (expr-type left) '(:bit :varbit))
                 (member (expr-type right) '(:bit :varbit)))
             (every (lambda (argument)
                      (or (member (expr-type argument) '(:bit :varbit))
                          (in-unknown-constant-p argument)))
                    (list left right)))
    (return-from analyze-text-concatenation
      (list :concat (coerce-common-expression left :varbit)
            (coerce-common-expression right :varbit) :type :varbit :typmod -1)))
  (let ((array-concat (analyze-array-concatenation left right)))
    (when array-concat (return-from analyze-text-concatenation array-concat)))
  (when (some (lambda (argument) (or (eq (expr-type argument) :int2vector)
                                     (sql-array-element-type (expr-type argument))))
              (list left right))
    (if (or (member (expr-type left) '(:bytea :jsonb))
            (member (expr-type right) '(:bytea :jsonb)))
        (report-operator-resolution-error "||" (list left right))
        (ereport "0A000" "array concatenation is not implemented")))
  (unless (some (lambda (argument) (sql-implicit-coercion-p (expr-type argument) :text))
                (list left right))
    (ereport "42883" "operator does not exist: ~a || ~a"
             (typed-arg-name left) (typed-arg-name right)))
  (inherit-expression-collation
   (list :concat (prepare-text-concat-operand left) (prepare-text-concat-operand right)
         :type :text :typmod -1)
   (list left right)))

(defun report-operator-resolution-error (operator arguments &optional ambiguous-p)
  "Report C op_error's signature and cast advice without coercing operands."
  (let* ((unary-p (= (length arguments) 1))
         (types (mapcar (lambda (argument)
                          (if (in-unknown-constant-p argument)
                              "unknown" (typed-arg-name argument))) arguments))
         (signature (if unary-p (cons operator types)
                        (list (first types) operator (second types)))))
    (ereport (if ambiguous-p "42725" "42883") "~a: ~{~a~^ ~}"
             (if ambiguous-p "operator is not unique" "operator does not exist") signature
             :detail (cond (ambiguous-p "Could not choose a best candidate operator.")
                           (unary-p "No operator of that name accepts the given argument type.")
                           (t "No operator of that name accepts the given argument types."))
             :hint (if (and unary-p (not ambiguous-p))
                       "You might need to add an explicit type cast."
                       "You might need to add explicit type casts."))))

(defun analyze-bitwise-expression (operator left right)
  "Resolve integer and fixed-bit bitwise operators and coerce their operands.
Logical operators widen mixed integer operands. Shifts retain the left operand's type."
  (when (and (member operator '("&" "|" "<<" ">>") :test #'string=)
             (or (eq (expr-type left) :inet) (eq (expr-type right) :inet)))
    (return-from analyze-bitwise-expression (analyze-inet-operator operator left right)))
  (let ((shift-p (member operator '("<<" ">>") :test #'string=)))
    (when (or (member (expr-type left) '(:bit :varbit))
              (and (not shift-p) (member (expr-type right) '(:bit :varbit))))
      (unless (and (or (member (expr-type left) '(:bit :varbit)) (in-unknown-constant-p left))
                   (or (member (expr-type right) (if shift-p '(:int2 :int4) '(:bit :varbit)))
                       (in-unknown-constant-p right)))
        (report-operator-resolution-error operator (list left right)))
      (return-from analyze-bitwise-expression
        (list :binop operator (coerce-common-expression left :bit)
              (coerce-common-expression right (if shift-p :int4 :bit))
              :type :bit :typmod -1))))
  (when (member operator '("&" "|" "#" "<<" ">>") :test #'string=)
    (let* ((shift (member operator '("<<" ">>") :test #'string=))
           (ltype (expr-type left)) (rtype (expr-type right)))
      (unless (and (or (in-unknown-constant-p left) (member ltype '(:int2 :int4 :int8)))
                   (or (in-unknown-constant-p right)
                       (member rtype (if shift '(:int2 :int4) '(:int2 :int4 :int8)))))
        (report-operator-resolution-error operator (list left right)))
      (when (and (in-unknown-constant-p left)
                 (or (in-unknown-constant-p right) (and shift (eq rtype :int2))))
        (report-operator-resolution-error operator (list left right) t))
      (when (in-unknown-constant-p left)
        (setf ltype (if (and (not shift) (member rtype '(:int2 :int4 :int8))) rtype :int4)
              left (coerce-in-constant left ltype)))
      (when (in-unknown-constant-p right)
        (setf rtype (if shift :int4 ltype)
              right (coerce-in-constant right rtype)))
      (unless (and (member ltype '(:int2 :int4 :int8))
                   (member rtype (if shift '(:int2 :int4) '(:int2 :int4 :int8))))
        (report-operator-resolution-error operator (list left right)))
      (let ((type (if shift ltype
                      (cond ((or (eq ltype :int8) (eq rtype :int8)) :int8)
                            ((or (eq ltype :int4) (eq rtype :int4)) :int4)
                            (t :int2)))))
        (setf left (coerce-common-expression left type)
              right (coerce-common-expression right (if shift :int4 type)))
        (return-from analyze-bitwise-expression
          (list :binop operator left right :type type :typmod -1))))))

(defun analyze-remainder-expression (left right)
  "Resolve the supported pg_operator remainder overloads before execution.
As in parse_oper.c's binary_oper_exact, one unknown takes its known neighbor's
type. Two unknowns are ambiguous; mixed integers widen, and numeric accepts
integer inputs. This covers integer and numeric overloads, not generic operator
candidate selection."
  (let ((arguments (list left right)))
    (unless (every (lambda (argument)
                     (or (in-unknown-constant-p argument)
                         (member (expr-type argument) '(:int2 :int4 :int8 :numeric))))
                   arguments)
      (report-operator-resolution-error "%" arguments))
    (when (every #'in-unknown-constant-p arguments)
      (report-operator-resolution-error "%" arguments t))
    (let* ((known (remove-if #'in-unknown-constant-p arguments))
           (type (cond ((find :numeric known :key #'expr-type) :numeric)
                       ((find :int8 known :key #'expr-type) :int8)
                       ((find :int4 known :key #'expr-type) :int4)
                       (t :int2))))
      (list :binop "%" (coerce-common-expression left type)
            (coerce-common-expression right type) :type type :typmod -1))))

(defun analyze-json-extraction (operator left right)
  "Resolve JSON and JSONB field and element extraction operand types."
  (unless (member (expr-type left) '(:json :jsonb))
    (report-json-document-error operator left right :text))
  (cond
    ((in-unknown-constant-p right) (setf right (coerce-in-constant right :text)))
    ((and (not (eq (expr-type right) :text))
          (sql-implicit-coercion-p (expr-type right) :text))
     (setf right (list :cast right :type :text :typmod -1)))
    ((eq (expr-type right) :int2)
     (setf right (list :cast right :type :int4 :typmod -1))))
  (unless (member (expr-type right) '(:text :int4))
    (report-operator-resolution-error operator (list left right)))
  (list :binop operator left right :type (if (string= operator "->") (expr-type left) :text)
        :typmod -1))

(defun report-json-document-error (operator left right selector-type)
  (report-operator-resolution-error
   operator (list left right)
   (and (in-unknown-constant-p left)
        (or (in-unknown-constant-p right)
            (sql-implicit-coercion-p (expr-type right) selector-type)
            (and (eq selector-type :text)
                 (member (expr-type right) '(:int2 :int4)))))))

(defun analyze-json-path-extraction (operator left right)
  "Resolve JSON and JSONB path extraction against text arrays."
  (unless (member (expr-type left) '(:json :jsonb))
    (report-json-document-error operator left right :text-array))
  (when (in-unknown-constant-p right)
    (setf right (coerce-in-constant right :text-array)))
  (unless (eq (expr-type right) :text-array)
    (if (sql-implicit-coercion-p (expr-type right) :text-array)
        (setf right (list :cast right :type :text-array :typmod -1))
        (report-operator-resolution-error operator (list left right))))
  (list :binop operator left right :type (if (string= operator "#>") (expr-type left) :text)
        :typmod -1))

(defun analyze-jsonb-delete (operator left right)
  "Resolve JSONB deletion without changing numeric subtraction."
  (unless (or (eq (expr-type left) :jsonb) (in-unknown-constant-p left))
    (report-operator-resolution-error operator (list left right)))
  (let ((target
          (cond
            ((string= operator "#-") :text-array)
            ((in-unknown-constant-p right) :text)
            ((member (expr-type right) '(:int2 :int4)) :int4)
            ((sql-implicit-coercion-p (expr-type right) :text-array) :text-array)
            ((sql-implicit-coercion-p (expr-type right) :text) :text)
            (t nil))))
    (unless (and target (or (in-unknown-constant-p right)
                            (eq (expr-type right) target)
                            (sql-implicit-coercion-p (expr-type right) target)))
      (report-operator-resolution-error operator (list left right)))
    (when (in-unknown-constant-p left)
      (setf left (coerce-in-constant left :jsonb)))
    (list :binop operator left (coerce-common-expression right target) :type :jsonb :typmod -1)))

(defun analyze-jsonb-predicate (operator left right)
  "Resolve JSONB containment and top-level existence operators."
  (let ((original-arguments (list left right))
        (contain-p (member operator '("@>" "<@") :test #'string=))
        (array-p (member operator '("?|" "?&") :test #'string=)))
    (when (and (in-unknown-constant-p left) (in-unknown-constant-p right)
               (or contain-p (string= operator "?|")))
      (report-operator-resolution-error operator (list left right) t))
    (when (and (in-unknown-constant-p left) (not contain-p)
               (not (or (in-unknown-constant-p right)
                        (if array-p
                            (sql-implicit-coercion-p (expr-type right) :text-array)
                            (sql-implicit-coercion-p (expr-type right) :text)))))
      (report-operator-resolution-error operator (list left right)))
    (when (and (in-unknown-constant-p left)
               (or (not contain-p) (eq (expr-type right) :jsonb)))
      (setf left (coerce-in-constant left :jsonb)))
    (when (and (in-unknown-constant-p right) (eq (expr-type left) :jsonb))
      (setf right (coerce-in-constant right (cond (contain-p :jsonb)
                                                  (array-p :text-array)
                                                  (t :text)))))
    (when (and (not contain-p) (not array-p)
               (not (eq (expr-type right) :text))
               (sql-implicit-coercion-p (expr-type right) :text))
      (setf right (list :cast right :type :text :typmod -1)))
    (when (and array-p (not (eq (expr-type right) :text-array))
               (sql-implicit-coercion-p (expr-type right) :text-array))
      (setf right (list :cast right :type :text-array :typmod -1)))
    (unless (and (eq (expr-type left) :jsonb)
                 (eq (expr-type right) (cond (contain-p :jsonb)
                                             (array-p :text-array)
                                             (t :text))))
      (report-operator-resolution-error operator original-arguments))
    (list :binop operator left right :type :bool :typmod -1)))

(defun analyze-temporal-arithmetic (operator left right)
  "Resolve temporal arithmetic when either operand has a temporal type."
  (when (or (member (expr-type left) '(:time :timestamp :timestamptz :interval :timetz))
            (member (expr-type right) '(:time :timestamp :timestamptz :interval :timetz)))
    (when (and (string= operator "+") (eq (expr-type left) :time) (eq (expr-type right) :time))
      (report-operator-resolution-error operator (list left right) t))
    (when (and (eq (expr-type left) :time) (member operator '("*" "/") :test #'string=))
      (setf left (list :cast left :type :interval :typmod -1)))
    (when (and (eq (expr-type right) :time)
               (or (string= operator "*")
                   (and (eq (expr-type left) :interval) (string= operator "-"))))
      (setf right (list :cast right :type :interval :typmod -1)))
    (when (and (eq (expr-type left) :interval) (member operator '("*" "/") :test #'string=))
      (when (in-unknown-constant-p right) (setf right (coerce-in-constant right :float8)))
      (when (member (expr-type right) '(:int2 :int4 :int8 :numeric :float4))
        (setf right (list :cast right :type :float8 :typmod -1))))
    (when (and (eq (expr-type right) :interval) (string= operator "*"))
      (when (in-unknown-constant-p left) (setf left (coerce-in-constant left :float8)))
      (when (member (expr-type left) '(:int2 :int4 :int8 :numeric :float4))
        (setf left (list :cast left :type :float8 :typmod -1))))
    (let* ((ltype (expr-type left)) (rtype (expr-type right))
                                    (type (cond
                                            ((and (eq ltype :interval) (eq rtype :float8)
                                                  (member operator '("*" "/") :test #'string=)) :interval)
                                            ((and (eq ltype :float8) (eq rtype :interval) (string= operator "*")) :interval)
                                            ((and (eq ltype :interval) (eq rtype :interval)
                                                  (member operator '("+" "-") :test #'string=)) :interval)
                                            ((and (eq ltype :time) (eq rtype :time) (string= operator "-")) :interval)
                                            ((and (member ltype '(:timestamp :timestamptz)) (eq ltype rtype) (string= operator "-")) :interval)
                                            ((and (member ltype '(:date :time :timetz :timestamp :timestamptz)) (eq rtype :interval)
                                                  (member operator '("+" "-") :test #'string=)) (if (eq ltype :date) :timestamp ltype))
                                            ((and (eq ltype :interval) (member rtype '(:date :time :timetz :timestamp :timestamptz))
                                                  (string= operator "+")) (if (eq rtype :date) :timestamp rtype)))))
      (unless type (ereport "42883" "operator ~a does not exist for ~a and ~a" operator ltype rtype))
      (return-from analyze-temporal-arithmetic (list :binop operator left right :type type :typmod -1))))
  (when (or (eq (expr-type left) :date) (eq (expr-type right) :date))
    (let* ((left-type (expr-type left)) (right-type (expr-type right))
                                        (date-difference (and (eq left-type :date) (eq right-type :date) (string= operator "-")))
                                        (date-offset (or (and (eq left-type :date) (member right-type '(:int2 :int4))
                                                              (member operator '("+" "-") :test #'string=))
                                                         (and (member left-type '(:int2 :int4)) (eq right-type :date)
                                                              (string= operator "+")))))
      (unless (or date-difference date-offset)
        (ereport "42883" "operator ~a does not exist for ~a and ~a" operator left-type right-type))
      (return-from analyze-temporal-arithmetic
        (list :binop operator left right :type (if date-difference :int4 :date) :typmod -1)))))

(defun acl-item-operator-parameter-type (operator known-type parameter-on-left-p)
  "Infer the other operand of an ACL array and item operator."
  (when (member operator '("+" "-" "@>") :test #'string=)
    (cond ((and parameter-on-left-p (eq known-type :aclitem)) :aclitem-array)
          ((and (not parameter-on-left-p) (eq known-type :aclitem-array)) :aclitem))))

(defun analyze-acl-item-operator (operator left right)
  "Resolve an operator with an ACL array on the left and ACL item on the right."
  (when (and (member operator '("+" "-" "@>") :test #'string=)
             (or (and (eq (expr-type left) :aclitem-array)
                      (in-unknown-constant-p right))
                 (and (eq (expr-type right) :aclitem)
                      (or (eq (expr-type left) :aclitem-array)
                          (in-unknown-constant-p left)))))
    (list :binop operator
          (coerce-in-constant left :aclitem-array)
          (coerce-in-constant right :aclitem)
          :type (if (string= operator "@>") :bool :aclitem-array) :typmod -1)))

(defun analyze-array-predicate (operator left right)
  "Resolve the same-array-type operand pair used by PostgreSQL's array predicates."
  (when (and (in-unknown-constant-p left) (in-unknown-constant-p right))
    (report-operator-resolution-error operator (list left right) t))
  (let ((operands (analyze-comparison-operands left right operator)))
    (unless (and (sql-array-element-type (expr-type (first operands)))
                 (eq (expr-type (first operands)) (expr-type (second operands))))
      (report-operator-resolution-error operator operands))
    (list :binop operator (first operands) (second operands) :type :bool :typmod -1
          :indeterminate-collation-p (eql (scalar-comparison-collation left right operands) 0))))

(defun sql-array-predicate (operator left right &optional indeterminate-collation-p)
  "Match array_contain_compare: NULL elements never match, and dimensions are ignored."
  (check-sql-array-element-comparison left right nil)
  (let* ((subset (if (string= operator "@>") right left))
         (superset (if (string= operator "@>") left right))
         (candidates (sql-array-elements superset))
         (acl-p (eq (sql-array-element-type-id subset) :aclitem)))
    (let ((elements (sql-array-elements subset))
          (overlap-p (string= operator "&&")))
      (flet ((matches-p (item)
               (and (not (eq item +null+))
                    (loop for candidate across candidates for index from 1
                          when (zerop (logand index 4095)) do (check-for-interrupts)
                            thereis (and (not (eq candidate +null+))
                                         (progn
                                           (when indeterminate-collation-p
                                             (report-indeterminate-comparison-collation operator))
                                           (or (eql item candidate)
                                               (if acl-p (sql-aclitem-equal-p item candidate)
                                                   (sql-compare "=" item candidate)))))))))
        (loop for item across elements for index from 1
              when (zerop (logand index 4095)) do (check-for-interrupts)
                when (eq (matches-p item) overlap-p) do (return overlap-p)
                  finally (return (not overlap-p)))))))

(defun comparison-parameter-type (other)
  "Choose a type for an unknown comparison input.
For types with same-type comparison operators, binary_oper_exact assumes
the known operand's type. VARCHAR comparisons use the TEXT operator."
  (if (or (null other) (in-unknown-constant-p other))
      :text
      (let ((type (expr-type other)))
        (cond ((eq type :varchar) :text)
              ((pg.sql-types::sql-oid-alias-type-p type) :oid)
              ;; The anyarray comparison signatures bind both inputs to the
              ;; concrete array type of the known operand.
              ((sql-array-element-type type) type)
              ((member type '(:bool :int2 :int4 :int8 :numeric :float4 :float8 :text :name :oid
                              :date :time :timetz :timestamp :timestamptz :interval :uuid :inet :bytea :bit :varbit :jsonb
                              :pg-lsn :char :int2vector :oidvector :oid8 :xid :xid8))
               type)))))

(defun containment-parameter-type (operator other parameter-on-left-p)
  "Resolve an unknown containment or overlap input against the supported overloads."
  (let ((type (and other (expr-type other))))
    (let ((acl-type (acl-item-operator-parameter-type operator type parameter-on-left-p)))
      (when acl-type (return-from containment-parameter-type acl-type)))
    (when (or (sql-array-element-type type)
              (and (eq type :inet) (string= operator "&&"))
              (and (eq type :jsonb) (not (string= operator "&&"))))
      (return-from containment-parameter-type type))
    (let* ((unknown (list :const +null+ :type :text))
           (peer (or other unknown)))
      (report-operator-resolution-error
       operator (if parameter-on-left-p (list unknown peer) (list peer unknown))
       (in-unknown-constant-p peer)))))

(defun concatenation-parameter-type (other)
  "Infer a bare concatenation parameter from its concrete peer."
  (let ((type (and other (expr-type other))))
    (cond ((or (member type '(:bytea :jsonb))
               (sql-array-element-type type)) type)
          ((member type '(:bit :varbit)) :varbit)
          ((member type '(:int2vector :oidvector)) nil)
          (t :text))))

(defun analyze-comparison-inputs (left right scope type-selector &key left-type right-type)
  "Analyze comparison operands in caller order and resolve bare parameters."
  (let* ((left-unknown-p (and *query-parameter-types* (untyped-query-parameter-occurrence-p left)))
         (left-value (unless left-unknown-p (analyze-expr left scope)))
         (right-unknown-p (and *query-parameter-types* (untyped-query-parameter-occurrence-p right)))
         (right-value (unless right-unknown-p (analyze-expr right scope))))
    (when left-unknown-p
      (let ((type (or left-type (funcall type-selector right-value))))
        (unless type (report-unresolved-query-parameter (second (query-parameter-under-collation left))))
        (setf left-value (resolve-deferred-query-parameter left type scope))))
    (when right-unknown-p
      (let ((type (or right-type (funcall type-selector left-value))))
        (unless type (report-unresolved-query-parameter (second (query-parameter-under-collation right))))
        (setf right-value (resolve-deferred-query-parameter right type scope))))
    (values left-value right-value)))

(defun analyze-exponentiation (left right)
  "Resolve the operator's numeric overload and retain operator lookup diagnostics."
  (let ((arguments (list left right)))
    (unless (every (lambda (argument)
                     (or (in-unknown-constant-p argument)
                         (member (expr-type argument)
                                 '(:int2 :int4 :int8 :numeric :float4 :float8))))
                   arguments)
      (report-operator-resolution-error "^" arguments))
    (let* ((call (analyze-power-function "power" arguments))
           (inputs (third call)))
      (list :binop "^" (first inputs) (second inputs) :type (expr-type call) :typmod -1))))

(defun arithmetic-parameter-type (operator other parameter-on-left-p)
  "Resolve numeric, temporal and JSONB arithmetic with one unknown input."
  (when (or (null other) (in-unknown-constant-p other))
    (let ((unknown (list :const +null+ :type :text)))
      (report-operator-resolution-error operator (list unknown unknown) t)))
  (let ((type (expr-type other)))
    (cond
      ((acl-item-operator-parameter-type operator type parameter-on-left-p))
      ;; binary_oper_exact tries the known operand's type first.
      ((and (eq type :pg-lsn) (string= operator "-")) :pg-lsn)
      ((and (eq type :pg-lsn) (string= operator "+")) :numeric)
      ((and (eq type :inet) (string= operator "-")) :inet)
      ((and (eq type :inet) (string= operator "+")) :int8)
      ((member type '(:int2 :int4 :int8 :float4 :float8 :numeric)) type)
      ((and (string= operator "-") parameter-on-left-p
            (or (sql-implicit-coercion-p type :text)
                (sql-implicit-coercion-p type :text-array)))
       :jsonb)
      ((and (string= operator "-") (eq type :jsonb) (not parameter-on-left-p))
       :text)
      ((and (string= operator "-")
            (member type '(:date :time :timestamp :timestamptz :interval)))
       type)
      ((and (string= operator "-") (eq type :timetz) (not parameter-on-left-p))
       :interval)
      ((and (string= operator "+") (member type '(:date :timetz)))
       (let ((unknown (list :const +null+ :type :text)))
         (report-operator-resolution-error
          operator (if parameter-on-left-p (list unknown other) (list other unknown)) t)))
      ((and (string= operator "+")
            (member type '(:time :timestamp :timestamptz :interval)))
       :interval)
      ((and (member type '(:time :interval))
            (or (string= operator "*")
                (and (string= operator "/") (not parameter-on-left-p))))
       :float8)
      ((or (member type '(:date :time :timetz :timestamp :timestamptz :interval))
           (and (string= operator "-") (member type '(:jsonb :bool))))
       (let ((unknown (list :const +null+ :type :text)))
         (report-operator-resolution-error
          operator (if parameter-on-left-p (list unknown other) (list other unknown))))))))

(defun pattern-operand-type (operator peer)
  (if (and (like-operator-p operator) (not (find #\* operator))
           peer (eq (expr-type peer) :bytea))
      :bytea
      :text))

(defun coerce-pattern-operands (operator a b)
  (let ((type (if (eq (pattern-operand-type operator a) :bytea) :bytea
                  (pattern-operand-type operator b))))
    (unless (every (lambda (value) (or (in-unknown-constant-p value)
                                       (sql-implicit-coercion-p (expr-type value) type)))
                   (list a b))
      (report-operator-resolution-error operator (list a b)))
    (list (coerce-common-expression a type) (coerce-common-expression b type))))

(defun analyze-pattern-comparison (operator left right scope)
  (multiple-value-bind (a b)
      (analyze-comparison-inputs left right scope
                                 (lambda (peer) (pattern-operand-type operator peer)))
    (make-collation-aware-comparison operator (coerce-pattern-operands operator a b) a b)))

(defun analyze-inet-operator (operator left right)
  "Resolve a network operator with two inet inputs."
  (unless (and (or (eq (expr-type left) :inet) (in-unknown-constant-p left))
               (or (eq (expr-type right) :inet) (in-unknown-constant-p right)))
    (report-operator-resolution-error operator (list left right)))
  (list :binop operator (coerce-in-constant left :inet) (coerce-in-constant right :inet)
        :type (cond ((string= operator "-") :int8)
                    ((member operator '("&" "|") :test #'string=) :inet)
                    (t :bool))
        :typmod -1))

(defun analyze-inet-arithmetic (operator left right)
  "Resolve inet distance or a bigint address offset before numeric arithmetic."
  (let ((left-inet (eq (expr-type left) :inet)))
    (when (and (string= operator "-") (or (not left-inet)
                                          (eq (expr-type right) :inet)
                                          (in-unknown-constant-p right)))
      (return-from analyze-inet-arithmetic (analyze-inet-operator operator left right)))
    (let ((offset (if left-inet right left)))
      (unless (or (in-unknown-constant-p offset)
                  (member (expr-type offset) '(:int2 :int4 :int8)))
        (report-operator-resolution-error operator (list left right)))
      (setf offset (coerce-common-expression offset :int8))
      (list :binop operator (if left-inet left offset) (if left-inet offset right)
            :type :inet :typmod -1))))

(defun analyze-binary-operands (operator left right scope)
  (when (and *query-parameter-types* (member operator '("<<=" ">>=") :test #'string=))
    (return-from analyze-binary-operands
      (analyze-comparison-inputs left right scope nil :left-type :inet :right-type :inet)))
  (when (and *query-parameter-types* (member operator '("?" "?|" "?&" "#-") :test #'string=))
    (return-from analyze-binary-operands
      (analyze-comparison-inputs left right scope nil :left-type :jsonb
                                                      :right-type (if (string= operator "?") :text :text-array))))
  (when (and *query-parameter-types*
             (member operator '("#>" "#>>" "->" "->>") :test #'string=))
    (let ((selector-type (if (char= (char operator 0) #\#) :text-array :text)))
      (return-from analyze-binary-operands
        (analyze-comparison-inputs
         left right scope
         (lambda (selector)
           (let ((unknown (list :const +null+ :type :text)))
             (report-json-document-error operator unknown (or selector unknown) selector-type)))
         :right-type selector-type))))
  (when (and *query-parameter-types*
             (member operator '("&" "|" "#" "<<" ">>" "%" "^") :test #'string=))
    (let ((unknown (list :const +null+ :type :text)))
      (return-from analyze-binary-operands
        (analyze-comparison-inputs
         left right scope
         (lambda (other)
           ;; Resolve the overload as for an unknown literal, with no value to coerce.
           (let* ((left-p (untyped-query-parameter-occurrence-p left))
                  (left-value (if left-p unknown other))
                  (right-value (if left-p (or other unknown) unknown))
                  (typed (cond ((string= operator "%")
                                (analyze-remainder-expression left-value right-value))
                               ((string= operator "^")
                                (analyze-exponentiation left-value right-value))
                               (t (analyze-bitwise-expression operator left-value right-value)))))
             (expr-type (if left-p (third typed) (fourth typed)))))))))
  (let ((type-selector
          (when *query-parameter-types*
            (cond ((member operator '("=" "<>" "<" "<=" ">" ">=") :test #'string=)
                   #'comparison-parameter-type)
                  ((member operator '("@>" "<@" "&&") :test #'string=)
                   (let ((left-unknown-p (untyped-query-parameter-occurrence-p left)))
                     (lambda (other)
                       (containment-parameter-type operator other left-unknown-p))))
                  ((string= operator "||") #'concatenation-parameter-type)
                  ((member operator '("+" "-" "*" "/") :test #'string=)
                   (lambda (other)
                     (arithmetic-parameter-type operator other (untyped-query-parameter-occurrence-p left))))))))
    (if type-selector
        (analyze-comparison-inputs left right scope type-selector)
        (values (analyze-expr left scope) (analyze-expr right scope)))))

(defun analyze-nullif-expression (expression scope)
  "Resolve equality operands for NULLIF and expose the first operator input's type."
  (multiple-value-bind (left right)
      (analyze-binary-operands "=" (second expression) (third expression) scope)
    (when (and (in-unknown-constant-p left) (in-unknown-constant-p right))
      (setf left (coerce-common-expression left :text)
            right (coerce-common-expression right :text)))
    (destructuring-bind (comparison-left comparison-right)
        (analyze-comparison-operands left right "=" t)
      (let* ((left-type (expr-type left))
             (right-type (expr-type right))
             ;; These cross-type operators preserve the left input type in C.
             ;; Float equality can normalize its operand without changing that result type.
             (preserve-left
               (or (and (eq left-type :float4)
                        (member right-type '(:float8 :int2 :int4 :int8 :numeric)))
                   (and (member left-type '(:date :timestamp :timestamptz))
                        (member right-type '(:date :timestamp :timestamptz)))))
             (result (cond (preserve-left left)
                           ((eq (expr-type comparison-left) :varchar)
                            (coerce-common-expression comparison-left :text))
                           ((and (member left-type '(:int2 :int4 :int8))
                                 (eq right-type :numeric))
                            (coerce-common-expression left :numeric))
                           (t comparison-left))))
        (inherit-expression-collation
         (list :nullif result comparison-right
               :comparison-left-type (if preserve-left (expr-type comparison-left)
                                         (expr-type result))
               :type (expr-type result) :typmod (expr-typmod result))
         (list left right))))))

(defun eval-nullif-expression (expression environment)
  "Evaluate each operand once, returning the first unless equality is true."
  (let* ((left (eval-expr (second expression) environment))
         (right (eval-expr (third expression) environment))
         (type (expr-type expression))
         (comparison-type (getf (cdddr expression) :comparison-left-type))
         (comparison-left (if (eq type comparison-type) left
                              (sql-cast-value left type comparison-type -1))))
    (let* ((right-type (expr-type (third expression)))
           (same (if (mixed-datetime-comparison-p comparison-type right-type)
                     (sql-strict-let ((a comparison-left) (b right))
                       (zerop (sql-mixed-datetime-compare a b comparison-type right-type)))
                     (sql-compare "=" comparison-left right))))
      (if (eq t same) +null+ left))))

(defun distinctness-operator-p (operator)
  "Recognize the null-safe equality operators represented as binary nodes."
  (member operator '("IS DISTINCT FROM" "IS NOT DISTINCT FROM") :test #'string=))

(defun analyze-row-fields (constructor scope &optional defer-parameters-p)
  "Expand qualified stars and analyze fields without imposing a type on bare parameters.
Row comparison callers use DEFER-PARAMETERS-P to resolve those fields against
their corresponding operands."
  (let ((fields
          (loop for field in (second constructor)
                if (eq (first field) :whole-row)
                  append (mapcar (lambda (target) (getf target :expr))
                                 (qualified-star-targets (second field) scope))
                else
                  collect (if defer-parameters-p
                              (or (analyze-common-type-input field scope t) field)
                              (analyze-type-neutral-expression field scope)))))
    (when (> (length fields) 1664)
      (ereport "54011" "ROW expressions can have at most 1664 entries"))
    fields))

(defun scalar-comparison-collation (left right &optional (resolved (list left right)))
  "Use the resolved type of an unknown literal and preserve explicit collation.
The original typed operands retain their collation through internal casts."
  (let ((inputs (loop for original in (list left right) for operand in resolved
                      collect (if (and (in-unknown-constant-p original)
                                       (not (eq original operand))
                                       (not (nth-value 1 (expr-collation original))))
                                  (list :col 0 :type (expr-type operand))
                                  original))))
    (when (some (lambda (input) (plusp (sql-type-collation-oid (expr-type input)))) inputs)
      (or (merge-expression-collations inputs)
          (when (some (lambda (input)
                        (and (member (first input) '(:col :outer-ref))
                             (plusp (sql-type-collation-oid (expr-type input)))
                             (zerop (expr-collation input))))
                      inputs)
            0)))))

(defun analyze-row-comparison-fields (operator left right scope)
  "Analyze both constructors before resolving each pair's operator and types."
  (let ((left-fields (analyze-row-fields left scope t))
        (right-fields (analyze-row-fields right scope t)))
    (unless (= (length left-fields) (length right-fields))
      (ereport "42601" "unequal number of entries in row expressions"))
    (unless (or left-fields (distinctness-operator-p operator))
      (ereport "0A000" "cannot compare rows of zero length"))
    (flet ((deferred-p (field)
             ;; Analyzed fields carry the collation as metadata. Only a
             ;; deferred raw field can still have a COLLATE wrapper.
             (or (eq (first field) :collate)
                 (and (eq (first field) :parameter) (null (cddr field))))))
      (loop for left-field in left-fields for right-field in right-fields
            collect (let* ((right-deferred-p (deferred-p right-field))
                           (left (if (deferred-p left-field)
                                     (resolve-deferred-query-parameter
                                      left-field
                                      (comparison-parameter-type (unless right-deferred-p right-field))
                                      scope)
                                     left-field))
                           (right (if right-deferred-p
                                      (resolve-deferred-query-parameter
                                       right-field (comparison-parameter-type left) scope)
                                      right-field))
                           (operands (analyze-comparison-operands
                                      left right (if (distinctness-operator-p operator) "=" operator) t)))
                      (list operands (eql (scalar-comparison-collation left right operands) 0)))))))

(defun analyze-row-equality (operator left right scope)
  (let* ((conjunction-p (string= operator "="))
         (not-distinct-p (string= operator "IS NOT DISTINCT FROM"))
         (field-operator (if not-distinct-p "IS DISTINCT FROM" operator))
         (result nil))
    (dolist (field (analyze-row-comparison-fields operator left right scope))
      (destructuring-bind ((left right) indeterminate-p) field
        (let ((test (list (if indeterminate-p :indeterminate-comparison :binop)
                          field-operator left right :type :bool :typmod -1)))
          (setf result (if result
                           (list (if conjunction-p :and :or) result test :type :bool :typmod -1)
                           test)))))
    (let ((result (or result (list :bool nil :type :bool :typmod -1))))
      (if not-distinct-p
          (list :not result :type :bool :typmod -1)
          result))))

(defun make-collation-aware-comparison (operator operands left right)
  "Keep an indeterminate comparison out of index and join-key rewrites."
  (let* ((oid (scalar-comparison-collation left right operands))
         (tag (if (eql oid 0) :indeterminate-comparison :binop)))
    (list tag operator (first operands) (second operands) :type :bool :typmod -1)))

(defun analyze-scalar-distinctness (operator left right scope)
  ;; As in transformAExprDistinct, a bare NULL needs no equality operator.
  (if (or (equal left (list :const +null+)) (equal right (list :const +null+)))
      (list :binop operator
            (analyze-type-neutral-expression left scope)
            (analyze-type-neutral-expression right scope)
            :type :bool :typmod -1)
      (multiple-value-bind (a b) (analyze-binary-operands "=" left right scope)
        (make-collation-aware-comparison operator (analyze-comparison-operands a b "=" t) a b))))

(defun analyze-row-order-comparison (operator left right scope)
  (let* ((fields (analyze-row-comparison-fields operator left right scope))
         (result (list :row-order operator (mapcar #'caar fields) (mapcar #'cadar fields)
                       :type :bool :typmod -1)))
    (when (some #'second fields)
      (nconc result (list :indeterminate-fields (mapcar #'second fields))))
    result))

(defun analyze-lsn-arithmetic (operator left right)
  "Select the exact LSN difference, or an arithmetic signature with a numeric offset."
  (flet ((offset (value)
           (cond ((in-unknown-constant-p value) (coerce-in-constant value :numeric))
                 ((eq (expr-type value) :numeric) value)
                 ((member (expr-type value) '(:int2 :int4 :int8))
                  (list :cast value :type :numeric :typmod -1)))))
    (let ((left-type (expr-type left))
          (right-type (expr-type right)))
      (cond ((and (string= operator "-")
                  (or (and (eq left-type :pg-lsn)
                           (or (eq right-type :pg-lsn) (in-unknown-constant-p right)))
                      (and (eq right-type :pg-lsn) (in-unknown-constant-p left))))
             (when (in-unknown-constant-p left)
               (setf left (coerce-in-constant left :pg-lsn)))
             (when (in-unknown-constant-p right)
               (setf right (coerce-in-constant right :pg-lsn)))
             (list :binop operator left right :type :numeric :typmod -1))
            (t
             (let* ((left-lsn-p (eq left-type :pg-lsn))
                    (amount (when (if left-lsn-p
                                      (member operator '("+" "-") :test #'string=)
                                      (string= operator "+"))
                              (offset (if left-lsn-p right left)))))
               (unless amount (report-operator-resolution-error operator (list left right)))
               (if left-lsn-p
                   (list :binop operator left amount :type :pg-lsn :typmod -1)
                   (list :binop operator amount right :type :pg-lsn :typmod -1))))))))

(defun analyze-binop-expression (expression scope)
  (let ((operator (second expression))
        (left (third expression))
        (right (fourth expression)))
    (when (and (eq (first left) :row-constructor) (eq (first right) :row-constructor))
      (cond ((or (distinctness-operator-p operator) (member operator '("=" "<>") :test #'string=))
             (return-from analyze-binop-expression (analyze-row-equality operator left right scope)))
            ((member operator '("<" "<=" ">" ">=") :test #'string=)
             (return-from analyze-binop-expression
               (analyze-row-order-comparison operator left right scope)))))
    (when (pattern-comparison-operator-p operator)
      (return-from analyze-binop-expression (analyze-pattern-comparison operator left right scope)))
    (when (distinctness-operator-p operator)
      (return-from analyze-binop-expression (analyze-scalar-distinctness operator left right scope)))
    (multiple-value-bind (left right)
        (analyze-binary-operands operator (third expression) (fourth expression) scope)
      (let ((acl-operator (analyze-acl-item-operator operator left right)))
        (when acl-operator (return-from analyze-binop-expression acl-operator)))
      (when (and (> (length operator) 1) (char= (char operator 0) #\^))
        (ereport "42883" "operator does not exist: ~a ~a ~a"
                 (typed-arg-name left) operator (typed-arg-name right)))
      (when (and (string= operator "-") (in-unknown-constant-p left)
                 (in-unknown-constant-p right))
        (report-operator-resolution-error operator (list left right) t))
      (when (and (string= operator "-") (in-unknown-constant-p left)
                 (eq (expr-type right) :jsonb))
        (report-operator-resolution-error operator (list left right)))
      (when (and (member operator '("+" "-") :test #'string=)
                 (or (eq (expr-type left) :inet) (eq (expr-type right) :inet)))
        (return-from analyze-binop-expression (analyze-inet-arithmetic operator left right)))
      (when (or (string= operator "#-")
                (and (string= operator "-")
                     (or (eq (expr-type left) :jsonb)
                         (and (in-unknown-constant-p left)
                              (not (in-unknown-constant-p right))
                              (or (sql-implicit-coercion-p (expr-type right) :text)
                                  (sql-implicit-coercion-p (expr-type right) :text-array))))))
        (return-from analyze-binop-expression (analyze-jsonb-delete operator left right)))
      (when (or (member operator '("<<=" ">>=") :test #'string=)
                (and (string= operator "&&")
                     (or (eq (expr-type left) :inet) (eq (expr-type right) :inet))))
        (return-from analyze-binop-expression (analyze-inet-operator operator left right)))
      (when (or (string= operator "&&")
                (and (string= operator "@>") (eq (expr-type right) :aclitem))
                (and (member operator '("@>" "<@") :test #'string=)
                     (or (sql-array-element-type (expr-type left))
                         (sql-array-element-type (expr-type right)))))
        (return-from analyze-binop-expression (analyze-array-predicate operator left right)))
      (when (member operator '("@>" "<@" "?" "?|" "?&") :test #'string=)
        (return-from analyze-binop-expression (analyze-jsonb-predicate operator left right)))
      (when (member operator '("#>" "#>>") :test #'string=)
        (return-from analyze-binop-expression (analyze-json-path-extraction operator left right)))
      (when (member operator '("->" "->>") :test #'string=)
        (return-from analyze-binop-expression (analyze-json-extraction operator left right)))
      (when (string= operator "^")
        (return-from analyze-binop-expression (analyze-exponentiation left right)))
      (when (member operator '("&" "|" "#" "<<" ">>") :test #'string=)
        (return-from analyze-binop-expression (analyze-bitwise-expression operator left right)))
      (unless (member operator '("||" "+" "-" "*" "/" "%" "=" "<>" "<" "<=" ">" ">=") :test #'string=)
        (ereport "42883" "operator does not exist: ~a ~a ~a"
                 (typed-arg-name left) operator (typed-arg-name right)))
      (when (string= operator "||")
        (return-from analyze-binop-expression (analyze-text-concatenation left right)))
      (when (string= operator "%")
        (return-from analyze-binop-expression (analyze-remainder-expression left right)))
      (if (member operator '("=" "<>" "<" "<=" ">" ">=") :test #'string=)
          (make-collation-aware-comparison
           operator (analyze-comparison-operands left right operator t) left right)
          (progn
            (when (or (eq (expr-type left) :pg-lsn) (eq (expr-type right) :pg-lsn))
              (return-from analyze-binop-expression (analyze-lsn-arithmetic operator left right)))
            (let ((temporal (analyze-temporal-arithmetic operator left right)))
              (when temporal (return-from analyze-binop-expression temporal)))
            ;; binary_oper_exact uses the known integer type for an unknown literal.
            (when (and (in-unknown-constant-p left)
                       (member (expr-type right) '(:int2 :int4 :int8)))
              (setf left (coerce-in-constant left (expr-type right))))
            (when (and (in-unknown-constant-p right)
                       (member (expr-type left) '(:int2 :int4 :int8)))
              (setf right (coerce-in-constant right (expr-type left))))
            (when (and (in-unknown-constant-p left) (member (expr-type right) '(:float4 :float8)))
              (setf left (coerce-in-constant left (expr-type right))))
            (when (and (in-unknown-constant-p right) (member (expr-type left) '(:float4 :float8)))
              (setf right (coerce-in-constant right (expr-type left))))
            (when (or (member (expr-type left) '(:float4 :float8))
                      (member (expr-type right) '(:float4 :float8)))
              (unless (member operator '("+" "-" "*" "/") :test #'string=)
                (ereport "42883" "operator ~a does not exist for floating-point operands" operator))
              (let ((type (if (and (eq (expr-type left) :float4) (eq (expr-type right) :float4)) :float4 :float8)))
                (unless (and (member (expr-type left) '(:int2 :int4 :int8 :numeric :float4 :float8))
                             (member (expr-type right) '(:int2 :int4 :int8 :numeric :float4 :float8)))
                  (ereport "42883" "float operator requires numeric operands"))
                (unless (eq (expr-type left) type) (setf left (list :cast left :type type :typmod -1)))
                (unless (eq (expr-type right) type) (setf right (list :cast right :type type :typmod -1)))
                (return-from analyze-binop-expression
                  (list :binop operator left right :type type :typmod -1))))
            (when (or (eq (expr-type left) :numeric) (eq (expr-type right) :numeric))
              ;; Like binary_oper_exact, use the known numeric operand's type for
              ;; an unknown literal before applying the supported numeric operator.
              (when (and (in-unknown-constant-p left) (eq (expr-type right) :numeric))
                (setf left (coerce-in-constant left :numeric)))
              (when (and (in-unknown-constant-p right) (eq (expr-type left) :numeric))
                (setf right (coerce-in-constant right :numeric)))
              (unless (and (member (expr-type left) '(:int2 :int4 :int8 :numeric))
                           (member (expr-type right) '(:int2 :int4 :int8 :numeric)))
                (ereport "42883" "numeric operator requires numeric operands"))
              (return-from analyze-binop-expression
                (list :binop operator left right :type :numeric :typmod -1)))
            (unless (and (member operator '("+" "-" "*" "/" "%") :test #'string=)
                         (member (expr-type left) '(:int2 :int4 :int8))
                         (member (expr-type right) '(:int2 :int4 :int8)))
              (report-operator-resolution-error operator (list left right)
                                                (and (in-unknown-constant-p left)
                                                     (in-unknown-constant-p right))))
            (list :binop operator left right
                  :type (cond ((or (eq (expr-type left) :int8) (eq (expr-type right) :int8)) :int8)
                              ((and (eq (expr-type left) :int2) (eq (expr-type right) :int2)) :int2)
                              (t :int4))
                  :typmod -1))))))

(defun coerce-common-expression (expression type)
  (cond
    ((in-unknown-constant-p expression)
     (if *defer-function-constant-coercion-p*
         (inherit-expression-collation (list :cast expression :type type :typmod -1)
                                       (list expression))
         (let ((constant (coerce-in-constant expression type)))
           (if (member :collate-clause-p constant)
               constant
               (inherit-expression-collation constant (list expression))))))
    ((eq type (expr-type expression)) expression)
    ((sql-implicit-coercion-p (expr-type expression) type)
     (inherit-expression-collation
      (list :cast expression :type type :typmod -1) (list expression)))
    (t (ereport "42846" "cannot implicitly convert ~a to ~a" (expr-type expression) type))))

(defun common-expression-type (expressions context)
  "Choose a common type while deferring all-unknown groups until the final choice."
  (let ((known (remove-if #'in-unknown-constant-p expressions)))
    (unless known (return-from common-expression-type :text))
    (let ((target (list :expr (first known) :type (expr-type (first known))
                        :typmod (expr-typmod (first known)))))
      (dolist (expression (rest known))
        (multiple-value-bind (type typmod)
            (union-common-type target
                               (list :expr expression :type (expr-type expression)
                                     :typmod (expr-typmod expression))
                               context)
          (setf target (list :expr (list :col 0 :type type :typmod typmod)
                             :type type :typmod typmod))))
      (getf target :type))))

(defun common-expression-typmod (expressions)
  "Retain a typmod only when all already-coerced expressions agree."
  (let ((typmod (expr-typmod (first expressions))))
    (if (every (lambda (expression) (= typmod (expr-typmod expression))) expressions)
        typmod -1)))

(defun analyze-common-type-input (input scope &optional collated-parameters-p)
  "Defer a bare parameter occurrence until its expression chooses a common type."
  (unless (and *query-parameter-types*
               (if collated-parameters-p
                   (untyped-query-parameter-occurrence-p input)
                   (untyped-query-parameter-p input)))
    (analyze-expr input scope)))

(defun coerce-common-type-inputs (inputs arguments scope context)
  "Coerce analyzed operands and resolve deferred ones in common-type order."
  (let ((type (common-expression-type (remove nil arguments) context)))
    (values (mapcar (lambda (input argument)
                      (if argument
                          (coerce-common-expression argument type)
                          (resolve-deferred-query-parameter input type scope)))
                    inputs arguments)
            type)))

(defun analyze-coalesce-expression (expression scope)
  "Match transformCoalesceExpr: resolve and coerce every argument before execution."
  (let* ((inputs (second expression))
         (arguments (mapcar (lambda (input) (analyze-common-type-input input scope t)) inputs)))
    (multiple-value-bind (coerced type)
        (coerce-common-type-inputs inputs arguments scope "COALESCE")
      (when (analyzed-expression-contains-set-p arguments)
        (ereport "0A000" "set-returning functions are not allowed in COALESCE"))
      (inherit-expression-collation
       (list :coalesce coerced :type type :typmod (common-expression-typmod coerced))
       coerced))))

(defun coerce-boolean-expression (expression construct)
  "Match coerce_to_boolean for supported Boolean input types and set checks."
  (let ((coerced (coerce-in-constant expression :bool)))
    (unless (eq (expr-type coerced) :bool)
      (ereport "42804" "argument of ~a must be type boolean, not type ~a"
               construct (typed-arg-name coerced)))
    (when (analyzed-expression-contains-set-p coerced)
      (ereport "42804" "argument of ~a must not return a set" construct))
    coerced))

(defun analyze-boolean-operand (raw scope construct)
  "Analyze an operand whose SQL construct requires boolean."
  (coerce-boolean-expression
   (or (analyze-common-type-input raw scope t)
       (resolve-deferred-query-parameter raw :bool scope))
   construct))

(defun analyze-boolean-expression (expression scope)
  "Analyze all Boolean operands before the executor may skip any of them."
  (let* ((kind (first expression))
         (construct (symbol-name kind))
         (operands (if (eq kind :not) (list (second expression))
                       (list (second expression) (third expression)))))
    (append (list kind)
            (mapcar (lambda (operand)
                      (analyze-boolean-operand operand scope construct))
                    operands)
            (list :type :bool :typmod -1))))

(defun analyze-case-expression (expression scope &optional comparison-input)
  (let* ((raw-branches (second expression))
         (fallback (third expression))
         (branches
           (mapcar
            (lambda (branch)
              (let* ((raw (first branch))
                     (condition
                       (if comparison-input
                           (let ((operand (or (analyze-common-type-input raw scope t)
                                              (resolve-deferred-query-parameter
                                               raw (or (comparison-parameter-type comparison-input)
                                                       (expr-type comparison-input)) scope))))
                             (make-collation-aware-comparison
                              "=" (analyze-comparison-operands comparison-input operand "=" t)
                              comparison-input operand))
                           (analyze-boolean-operand raw scope "CASE/WHEN")))
                     (value (analyze-common-type-input (second branch) scope t)))
                (unless (eq (expr-type condition) :bool)
                  (ereport "42804" "CASE condition must be boolean"))
                (list condition value)))
            raw-branches))
         (otherwise (analyze-common-type-input fallback scope t)))
    (multiple-value-bind (coerced type)
        (coerce-common-type-inputs (cons fallback (mapcar #'second raw-branches))
                                   (cons otherwise (mapcar #'second branches))
                                   scope "CASE")
      (when (analyzed-expression-contains-set-p (list branches otherwise))
        (ereport "0A000" "set-returning functions are not allowed in CASE"))
      (inherit-expression-collation
       (list :case
             (loop for branch in branches for value in (rest coerced)
                   collect (list (first branch) value))
             (first coerced) :type type :typmod (common-expression-typmod coerced))
       coerced))))

(defun analyze-simple-case-expression (expression scope)
  "Analyze comparisons against a placeholder for the single evaluated CASE input."
  (let* ((raw (fourth expression))
         (input (coerce-in-constant
                 (or (analyze-common-type-input raw scope t)
                     (resolve-deferred-query-parameter raw :text scope))
                 :text))
         (test (annotate-expression-collation
                (list :case-test :type (expr-type input) :typmod (expr-typmod input))
                (expr-collation input) nil))
         (searched (analyze-case-expression expression scope test)))
    (when (analyzed-expression-contains-set-p input)
      (ereport "0A000" "set-returning functions are not allowed in CASE"))
    (inherit-expression-collation
     (list :simple-case input searched :type (expr-type searched) :typmod (expr-typmod searched))
     (list searched))))

(defvar *simple-case-value* nil
  "Evaluation value of the innermost simple CASE test placeholder.")

(defun analyze-array-literal (expression scope &optional target-element)
  (let* ((raw-items (second expression))
         (items (mapcar (lambda (item)
                          (if (and target-element (eq (first item) :array-literal))
                              (analyze-array-literal item scope target-element)
                              (analyze-common-type-input item scope t)))
                        raw-items)))
    (unless (or items target-element) (ereport "42P18" "cannot determine type of empty array"))
    (let* ((multidims (some (lambda (item) (and item (sql-array-element-type (expr-type item)))) items))
           (type (if target-element
                     (if multidims (sql-array-type target-element) target-element)
                     (common-expression-type (remove nil items) "ARRAY")))
           (array-type (or (and (sql-array-element-type type) type) (sql-array-type type))))
      (unless array-type (ereport "0A000" "ARRAY element type ~a is not supported" type))
      (let ((coerced
              (mapcar (lambda (raw item)
                        (cond
                          ((null item) (resolve-deferred-query-parameter raw type scope))
                          ((or (not target-element) (in-unknown-constant-p item)
                               (eq (expr-type item) type))
                           (coerce-common-expression item type))
                          ((sql-cast-allowed-p (expr-type item) type)
                           (inherit-expression-collation
                            (list :cast item :type type :typmod -1) (list item)))
                          (t (ereport "42846" "cannot cast type ~a to ~a" (expr-type item) type))))
                      raw-items items)))
        (inherit-expression-collation
         (list :array coerced :type array-type :typmod -1 :multidims multidims)
         coerced)))))

(defun analyze-array-index (raw scope)
  "Analyze and coerce an array index as an integer assignment."
  (infer-query-parameter-type raw :int4)
  (let ((index (analyze-expr raw scope)))
    (cond ((in-unknown-constant-p index) (coerce-in-constant index :int4))
          ((eq (expr-type index) :int4) index)
          ((member (expr-type index) '(:int2 :int8 :oid :numeric :float4 :float8))
           (list :cast index :type :int4 :typmod -1))
          (t (ereport "42804" "array subscript must have type integer")))))

(defun analyze-jsonb-subscript-index (raw scope)
  "Resolve a JSONB path component to PostgreSQL's integer or text input type."
  (when (untyped-query-parameter-occurrence-p raw)
    (return-from analyze-jsonb-subscript-index
      (resolve-deferred-query-parameter raw :text scope)))
  (let* ((input (analyze-expr raw scope))
         (type (expr-type input)))
    (when (in-unknown-constant-p input)
      (return-from analyze-jsonb-subscript-index (coerce-in-constant input :text)))
    (let ((integer-p (sql-implicit-coercion-p type :int4))
          (text-p (sql-implicit-coercion-p type :text)))
      (when (if integer-p text-p (not text-p))
        (ereport "42804" "subscript type ~a is not supported" (sql-type-display-name type)
                 :hint (if integer-p
                           "jsonb subscript must be coercible to only one type, integer or text."
                           "jsonb subscript must be coercible to either integer or text.")))
      (let ((target (if integer-p :int4 :text)))
        (if (eq type target) input
            (list :cast input :type target :typmod -1))))))

(defun analyze-array-subscript-container (raw scope)
  "Check the container before resolving indices, as transformContainerSubscripts does."
  (let* ((input (analyze-type-neutral-expression raw scope))
         ;; Catalog vectors retain their zero lower bound when used as arrays.
         (array (catalog-vector-as-array input))
         (type (expr-type array))
         (element-type (sql-array-element-type type)))
    (unless (or element-type (eq type :jsonb))
      (ereport "42804" "cannot subscript type ~a because it does not support subscripting"
               (if (or (eq type :unknown) (in-unknown-constant-p input))
                   "unknown"
                   (sql-type-display-name type))))
    (values array element-type)))

(defun analyze-array-subscript (expression scope)
  "Analyze an array element or JSONB path reference."
  (multiple-value-bind (array element-type)
      (analyze-array-subscript-container (second expression) scope)
    (when (eq (expr-type array) :jsonb)
      (return-from analyze-array-subscript
        (list :array-subscript array
              (mapcar (lambda (raw) (analyze-jsonb-subscript-index raw scope)) (third expression))
              :type :jsonb :typmod -1)))
    (let ((indices
            (mapcar (lambda (raw) (analyze-array-index raw scope))
                    (third expression))))
      (when (> (length indices) 6)
        (ereport "54000" "number of array dimensions exceeds the maximum allowed"))
      (inherit-expression-collation
       (list :array-subscript array indices :type element-type :typmod (expr-typmod array))
       (list array)))))

(defun eval-jsonb-subscript-path (indices env)
  "Evaluate the path operands in order and render integer indices as JSONB path text."
  (map 'vector (lambda (index)
                 (let ((value (eval-expr index env)))
                   (if (integerp value) (format nil "~d" value) value)))
       indices))

(defun eval-jsonb-subscript-assignment (expression env)
  "Evaluate a JSONB subscript store, including SQL NULL sources and values."
  (let* ((source (eval-expr (second expression) env))
         (indices (third expression))
         (path (eval-jsonb-subscript-path indices env)))
    (when (find +null+ path)
      (ereport "22004" "jsonb subscript in assignment must not be null"))
    (let ((replacement (eval-expr (fourth expression) env)))
      (sql-jsonb-set
       (if (eq source +null+)
           (make-sql-jsonb (if (eq (expr-type (first indices)) :int4) #() (list :object)))
           source)
       path
       (if (eq replacement +null+) (make-sql-jsonb :json-null) replacement)
       t :subscript-p t))))

(defun eval-array-subscript (expression env)
  "Read an array element or a JSONB path."
  (let ((array (eval-expr (second expression) env)))
    (when (eq array +null+) (return-from eval-array-subscript +null+))
    (when (eq (expr-type (second expression)) :jsonb)
      ;; jsonb_subscript_fetch uses the same path lookup as the #> operator.
      (return-from eval-array-subscript
        (sql-json-path-extract
         array (eval-jsonb-subscript-path (third expression) env) t nil)))
    (let* ((indices (mapcar (lambda (index) (eval-expr index env)) (third expression)))
           (dimensions (sql-array-dimensions array))
           (bounds (sql-array-lower-bounds array))
           (offset 0))
      (unless (and (= (length indices) (length dimensions))
                   (notany (lambda (index) (eq index +null+)) indices))
        (return-from eval-array-subscript +null+))
      (loop for index in indices for dimension in dimensions for lower in bounds
            for relative = (- index lower)
            do (unless (<= 0 relative (1- dimension))
                 (return-from eval-array-subscript +null+))
               (setf offset (+ (* offset dimension) relative)))
      (aref (sql-array-elements array) offset))))

(defun analyze-array-slice (expression scope)
  "Resolve slice bounds while retaining omitted bounds."
  (let ((array (analyze-array-subscript-container (second expression) scope)))
    (when (eq (expr-type array) :jsonb)
      (ereport "42804" "jsonb subscript does not support slices"))
    (let ((bounds
            (mapcar (lambda (dimension)
                      (mapcar (lambda (raw) (when raw (analyze-array-index raw scope)))
                              dimension))
                    (third expression))))
      (when (> (length bounds) 6)
        (ereport "54000" "number of array dimensions exceeds the maximum allowed"))
      (inherit-expression-collation
       (list :array-slice array bounds :type (expr-type array) :typmod (expr-typmod array))
       (list array)))))

(defun eval-array-slice (expression env)
  "Return a clipped array slice with fresh one-based dimensions."
  (let ((array (eval-expr (second expression) env)))
    (when (eq array +null+) (return-from eval-array-slice +null+))
    (let* ((specs (third expression))
           (uppers (mapcar (lambda (pair) (when (second pair) (eval-expr (second pair) env))) specs))
           (lowers (mapcar (lambda (pair) (when (first pair) (eval-expr (first pair) env))) specs))
           (dimensions (sql-array-dimensions array))
           (bounds (sql-array-lower-bounds array))
           (element-type (sql-array-element-type-id array))
           (empty (lambda () (make-sql-array :element-type-id element-type
                                             :elements #() :dimensions nil :lower-bounds nil))))
      (when (or (member +null+ uppers) (member +null+ lowers))
        (return-from eval-array-slice +null+))
      (when (or (null dimensions) (> (length specs) (length dimensions)))
        (return-from eval-array-slice (funcall empty)))
      (let ((starts nil) (sizes nil))
        (loop for dim in dimensions for base in bounds for i from 0
              for low = (or (nth i lowers) base)
              for high = (or (nth i uppers) (+ base dim -1))
              for start = (max low base)
              for end = (min high (+ base dim -1))
              do (when (> start end) (return-from eval-array-slice (funcall empty)))
                 (push (- start base) starts)
                 (push (1+ (- end start)) sizes))
        (setf starts (nreverse starts) sizes (nreverse sizes))
        (let* ((count (reduce #'* sizes :initial-value 1))
               (result (make-array count))
               (source (sql-array-elements array))
               (reverse-dimensions (reverse dimensions))
               (reverse-sizes (reverse sizes))
               (reverse-starts (reverse starts)))
          (dotimes (index count)
            (when (zerop (mod index 4096)) (check-for-interrupts))
            (let ((remainder index) (offset 0) (stride 1))
              (loop for dimension in reverse-dimensions
                    for size in reverse-sizes for start in reverse-starts
                    do (multiple-value-bind (quotient coordinate) (floor remainder size)
                         (incf offset (* (+ start coordinate) stride))
                         (setf remainder quotient stride (* stride dimension))))
              (setf (aref result index) (aref source offset))))
          (make-sql-array :element-type-id element-type :elements result
                          :dimensions sizes :lower-bounds (make-list (length sizes) :initial-element 1)))))))

(defun eval-array-assignment (expression env)
  "Assign an element without mutating the input array or its element vector."
  (let* ((array (eval-expr (second expression) env))
         (indices (mapcar (lambda (index) (eval-expr index env)) (third expression))))
    (when (member +null+ indices)
      (ereport "22004" "array subscript in assignment must not be null"))
    (let* ((value (eval-expr (fourth expression) env))
           (element-type (sql-array-element-type (expr-type expression)))
           (dimensions (unless (eq array +null+) (sql-array-dimensions array)))
           (bounds (unless (eq array +null+) (sql-array-lower-bounds array))))
      (when (null dimensions)
        (when (member #x7fffffff indices)
          (ereport "54000" "array subscript out of range"))
        (return-from eval-array-assignment
          (make-sql-array :element-type-id element-type :elements (vector value)
                          :dimensions (make-list (length indices) :initial-element 1)
                          :lower-bounds (copy-list indices))))
      (unless (= (length indices) (length dimensions))
        (ereport "2202E" "wrong number of array subscripts"))
      (if (= (length dimensions) 1)
          (let* ((old-lower (first bounds)) (old-size (first dimensions))
                                            (index (first indices))
                                            (new-lower (min old-lower index))
                                            (new-upper (max (+ old-lower old-size -1) index))
                                            (size (1+ (- new-upper new-lower))))
            (when (or (> size +max-varlena-array-elements+) (> size #x7fffffff)
                      (= new-upper #x7fffffff))
              (ereport "54000" "array size exceeds the maximum allowed"))
            (let ((result (make-array size :initial-element +null+)))
              (replace result (sql-array-elements array) :start1 (- old-lower new-lower))
              (setf (aref result (- index new-lower)) value)
              (make-sql-array :element-type-id element-type :elements result
                              :dimensions (list size) :lower-bounds (list new-lower))))
          (let ((offset 0))
            (loop for index in indices for dimension in dimensions for lower in bounds
                  for relative = (- index lower)
                  do (unless (<= 0 relative (1- dimension))
                       (ereport "2202E" "array subscript out of range"))
                     (setf offset (+ (* offset dimension) relative)))
            (let ((result (copy-seq (sql-array-elements array))))
              (setf (aref result offset) value)
              (make-sql-array :element-type-id element-type :elements result
                              :dimensions (copy-list dimensions) :lower-bounds (copy-list bounds))))))))

(defun eval-array-slice-assignment (expression env)
  "Assign a row-major source prefix into an array slice."
  (let* ((array (eval-expr (second expression) env))
         (specs (third expression))
         (uppers (mapcar (lambda (pair) (when (second pair) (eval-expr (second pair) env))) specs))
         (lowers (mapcar (lambda (pair) (when (first pair) (eval-expr (first pair) env))) specs))
         (element-type (sql-array-element-type (expr-type expression))))
    (when (or (member +null+ uppers) (member +null+ lowers))
      (ereport "22004" "array subscript in assignment must not be null"))
    (when (eq array +null+)
      (setf array (make-sql-array :element-type-id element-type :elements #() :dimensions nil :lower-bounds nil)))
    (let ((source (eval-expr (fourth expression) env)))
      (when (eq source +null+) (return-from eval-array-slice-assignment array))
      (let* ((dimensions (sql-array-dimensions array))
             (bounds (sql-array-lower-bounds array))
             (empty-p (null dimensions))
             (rank (if empty-p (length specs) (length dimensions)))
             (starts nil) (sizes nil) (new-dims nil) (new-bounds nil))
        (when (and (not empty-p) (> (length specs) rank))
          (ereport "2202E" "wrong number of array subscripts"))
        (loop for i below rank
              for old-size = (and dimensions (nth i dimensions))
              for old-base = (and bounds (nth i bounds))
              for low = (or (nth i lowers) old-base)
              for high = (or (nth i uppers) (and old-base (+ old-base old-size -1)))
              do (unless (and low high) (ereport "2202E" "array slice bounds are required"))
                 (let ((size (1+ (- high low))))
                   (when (and (not empty-p)
                              (or (> low high)
                                  (and (> rank 1)
                                       (or (< low old-base) (> high (+ old-base old-size -1))))))
                     (ereport "2202E" "array subscript out of range"))
                   (when (or (< size 0) (> size #x7fffffff))
                     (ereport "54000" "array size exceeds the maximum allowed"))
                   (let* ((new-low (if empty-p low (min low old-base)))
                          (new-high (if empty-p high (max high (+ old-base old-size -1)))))
                     (push (- low new-low) starts)
                     (push size sizes)
                     (push new-low new-bounds)
                     (push (1+ (- new-high new-low)) new-dims))))
        (setf starts (nreverse starts) sizes (nreverse sizes)
              new-bounds (nreverse new-bounds) new-dims (nreverse new-dims))
        (let ((count (reduce #'* sizes :initial-value 1))
              (total (reduce #'* new-dims :initial-value 1)))
          (when (or (> count +max-varlena-array-elements+) (> total +max-varlena-array-elements+))
            (ereport "54000" "array size exceeds the maximum allowed"))
          (when (and (not empty-p)
                     (loop for lower in new-bounds for dimension in new-dims
                             thereis (> (+ lower dimension) #x7fffffff)))
            (ereport "54000" "array size exceeds the maximum allowed"))
          (when (> count (length (sql-array-elements source)))
            (ereport "2202E" "source array too small"))
          (when (zerop total)
            (return-from eval-array-slice-assignment
              (make-sql-array :element-type-id element-type :elements #() :dimensions nil :lower-bounds nil)))
          (when (loop for lower in new-bounds for dimension in new-dims
                        thereis (> (+ lower dimension) #x7fffffff))
            (ereport "54000" "array size exceeds the maximum allowed"))
          (let ((result (make-array total :initial-element +null+))
                (reverse-dims (reverse new-dims)) (reverse-sizes (reverse sizes))
                (reverse-starts (reverse starts)))
            (unless empty-p
              (replace result (sql-array-elements array)
                       :start1 (if (= rank 1) (- (first bounds) (first new-bounds)) 0)))
            (dotimes (index count)
              (when (zerop (mod index 4096)) (check-for-interrupts))
              (let ((remainder index) (offset 0) (stride 1))
                (loop for dimension in reverse-dims for size in reverse-sizes for start in reverse-starts
                      do (multiple-value-bind (quotient coordinate) (floor remainder size)
                           (incf offset (* (+ start coordinate) stride))
                           (setf remainder quotient stride (* stride dimension))))
                (setf (aref result offset) (aref (sql-array-elements source) index))))
            (make-sql-array :element-type-id element-type :elements result
                            :dimensions new-dims :lower-bounds new-bounds)))))))

(defun analyze-scalar-array-argument (raw scope)
  (let ((array (analyze-expr raw scope)))
    (if (and (in-unknown-constant-p array) (stringp (second array)))
        (inherit-expression-collation
         (list :const (sql-text-array-input (second array)) :type :text-array :typmod -1
               :infer-element-type t)
         (list array))
        array)))

(defun analyze-any-expression (expression scope)
  (let* ((operator (second expression))
         (pattern-p (pattern-comparison-operator-p operator))
         (raw-left (third expression))
         (left (analyze-common-type-input raw-left scope t))
         (raw (fourth expression))
         (array-type
           (sql-array-type
            (cond (pattern-p (pattern-operand-type operator left))
                  ((and left (not (eq (expr-type left) :varchar))) (expr-type left))
                  (t :text))))
         (array (if (and array-type (untyped-query-parameter-occurrence-p raw))
                    (resolve-deferred-query-parameter raw array-type scope)
                    (analyze-scalar-array-argument raw scope)))
         (element (sql-array-argument-element-type (expr-type array)))
         (infer-element-p (and (eq (first array) :const)
                               (getf (cddr array) :infer-element-type))))
    (unless left
      (let ((type (cond ((or infer-element-p (in-unknown-constant-p array)) :text)
                        (element
                         (let ((peer (list :col 0 :type element)))
                           (if pattern-p (pattern-operand-type operator peer)
                               (comparison-parameter-type peer)))))))
        (unless type (report-unresolved-query-parameter (second (query-parameter-under-collation raw-left))))
        (setf left (resolve-deferred-query-parameter raw-left type scope))))
    (when (and (in-unknown-constant-p array) (eq (second array) +null+))
      (when pattern-p (setf left (first (coerce-pattern-operands operator left array))))
      (return-from analyze-any-expression
        (list (first expression) operator left array :type :bool :typmod -1)))
    (unless element (ereport "42809" "ANY requires a supported array argument"))
    (let* ((peer (list :const +null+
                       :type (cond ((not infer-element-p) element)
                                   (pattern-p (pattern-operand-type operator left))
                                   (t (expr-type left)))
                       :typmod -1 :explicit-cast t))
           (operands (if pattern-p (coerce-pattern-operands operator left peer)
                         (analyze-comparison-operands left peer operator t)))
           (comparison-array (if infer-element-p
                                 (inherit-expression-collation
                                  (list :col 0 :type (sql-array-type (expr-type (second operands))))
                                  (list array))
                                 array))
           (indeterminate-p
             (eql (scalar-comparison-collation
                   left comparison-array (list (first operands) comparison-array)) 0)))
      (when infer-element-p
        ;; C inputs literal arrays at analysis time, including dead CASE arms.
        (let ((target (expr-type (second operands))))
          (setf array (list :scalar-array-const
                            (map 'vector (lambda (value) (sql-cast-value value :text target -1))
                                 (second array)))
                element target)
          (when *view-literal-bindings*
            (let ((array-type (sql-array-type target)))
              (when array-type
                (bind-persistent-constant
                 raw (inherit-expression-collation
                      (append array (list :type array-type :typmod -1))
                      (list comparison-array))))))))
      (let ((result (list (first expression) operator (first operands) array
                          :element-source element :element-target (expr-type (second operands))
                          :type :bool :typmod -1)))
        (when indeterminate-p
          (nconc result (list :indeterminate-collation-p t)))
        result))))
