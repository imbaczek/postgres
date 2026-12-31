;;;; Candidate visibility, overload ranking and saved routine identities.

(in-package #:pg)

(defvar *validating-sql-routine* nil
  "Detached routine visible to its own body validator before staging.")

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
  "Read the canonical name from an alias binding or the original call's syntax."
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

(defun prepared-routine-bindings-current-p (bindings)
  "Check the saved search path, routines, regclass literals and relations.
An unchanged catalog descriptor retains its binding across overload additions."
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
                               (catalog-class-definition-matches-p table (cdr observation))))))))

(defun refresh-prepared-routine-bindings ()
  "Revalidate saved selections under the same catalog lock as query analysis."
  (when (and *prepared-routine-bindings*
             (not (prepared-routine-bindings-current-p *prepared-routine-bindings*)))
    (setf *prepared-routine-bindings*
          (make-prepared-routine-bindings :search-path (effective-sql-search-path))
          *prepared-coercions* nil
          *record-prepared-coercions-p* t)))

(defun stored-routine-candidates (name schema arity &optional procedure-call-p)
  "Collect signature-visible stored overloads that admit ARITY arguments."
  (when (and *catalog* *backend*)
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
