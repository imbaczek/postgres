;;;; Lookup, visibility, routine identity and the native pg_proc rows.

(in-package #:pg)

(defun scalar-builtin-record-fields (builtin)
  "Resolve a record field binding at use time so reloads see the current fields."
  (when builtin
    (let ((result (scalar-builtin-result-type builtin)))
      (when (and (consp result) (eq (car result) :record))
        (symbol-value (cdr result))))))

(defun sql-native-signature-type-oid (type)
  (or (second (assoc (if (eq type :any) :variadic-any type) +sql-catalog-pseudotypes+))
      (type-oid type)))

(defparameter *native-procedure-entries-by-name*
  (let ((entries (make-hash-table :test #'equal)))
    (dolist (entry (reverse +native-procedure-metadata+) entries)
      (push entry (gethash (first entry) entries))))
  "Canonical catalog metadata grouped by name in registry order.")

(defun native-procedure-entry (name types)
  "Return catalog metadata for one canonical input signature."
  (find types (gethash name *native-procedure-entries-by-name*) :test #'equal :key #'second))

(defun native-procedure-cost (entry)
  "Return pg_proc.procost in cpu_operator_cost units for a known signature."
  (when entry (or (eighth entry) 1.0f0)))

(defun find-scalar-builtin-signature (name types)
  "Find an executable native descriptor for an exact input signature."
  (find types (gethash name *scalar-builtin-descriptors*)
        :test #'equal :key #'scalar-builtin-argument-types))

(defparameter *native-default-call-candidates*
  (let ((candidates (make-hash-table :test #'equal)))
    (loop for (name types nil nil nil nil nil nil nil defaults) in +native-procedure-metadata+
          when defaults
            do (let ((builtin (find-scalar-builtin-signature name types)))
                 ;; The argument layout binder projects named descriptors itself.
                 (unless (scalar-builtin-named-parameters (list builtin))
                   (loop for omitted on defaults
                         for arity from 0
                         when (every #'identity omitted)
                           do (let ((candidate (copy-scalar-builtin builtin)))
                                (setf (scalar-builtin-argument-types candidate) (subseq types 0 arity)
                                      (scalar-builtin-omitted-defaults candidate) omitted
                                      (scalar-builtin-canonical-argument-types candidate) types)
                                (push candidate (gethash name candidates)))))))
    candidates)
  "Projected call arities derived from native defaults. Catalog and evaluation
use the canonical descriptors; only overload resolution uses these projections.")

(defparameter +native-aggregate-window-descriptors+
  (loop for (name types result oid nil nil nil volatility) in +native-aggregate-window-signatures+
        ;; pg_proc.dat marks ntile through nth_value strict.
        collect (make-scalar-builtin :name name :argument-types types :result-type result
                                     :strict-p (<= 3105 oid 3114)
                                     :volatility (or volatility :immutable) :implicit-arguments-p t))
  "Stable catalog descriptors for calls executed by aggregate and window plans.")

(defun find-native-aggregate-window-descriptor (name types)
  (find-if (lambda (descriptor)
             (and (string= name (scalar-builtin-name descriptor))
                  (equal types (scalar-builtin-argument-types descriptor))))
           +native-aggregate-window-descriptors+))

(defparameter +btree-internal-descriptors+
  (loop for (nil nil nil number nil name) in +sql-btree-support+
        when (member number '(2 6))
          collect (cons name (make-scalar-builtin :name name :argument-types '(:internal)
                                                  :result-type :void :volatility :immutable
                                                  :strict-p t)))
  "Catalog identities for internal sort and skip callbacks.")

(defparameter +access-method-handler-descriptors+
  (loop for (nil nil nil nil name result) in +sql-supported-access-methods+
        collect (cons name (make-scalar-builtin :name name :argument-types '(:internal)
                                                :result-type result :volatility :volatile :strict-p t)))
  "Catalog identities for internal access method handlers.")

(defparameter +catalog-only-descriptors+
  (loop for (nil name types result nil volatility strict-p) in +catalog-only-procedures+
        collect (cons name (make-scalar-builtin :name name :argument-types types
                                                :result-type result :volatility volatility
                                                :strict-p strict-p)))
  "Descriptors for support procedure signatures in pg_proc.")

(defparameter +ri-trigger-procedure-descriptor+
  (make-scalar-builtin :result-type :trigger :volatility :volatile :strict-p t)
  "Catalog properties of internal referential callbacks, outside callable resolution.")

(defun sql-native-catalog-descriptor (name types)
  "Look up procedure catalog properties, including internal-only routines."
  (or (find-native-aggregate-window-descriptor name types)
      (find-scalar-builtin-signature name types)
      (let ((descriptor (cdr (assoc name +catalog-only-descriptors+ :test #'string=))))
        (when (and descriptor (equal types (scalar-builtin-argument-types descriptor)))
          descriptor))
      (and (null types)
           (find name +sql-ri-trigger-procedures+ :key #'second :test #'string=)
           +ri-trigger-procedure-descriptor+)
      (and (equal types '(:internal))
           (or (cdr (assoc name +native-planner-support-descriptors+ :test #'string=))
               (cdr (assoc name +btree-internal-descriptors+ :test #'string=))
               (cdr (assoc name +access-method-handler-descriptors+ :test #'string=))))
      (and (member :internal types)
           (find name +sql-operator-estimators+ :key #'second :test #'string=)
           +sql-estimator-catalog-descriptor+)))

(defparameter *native-procedures-by-oid*
  (let ((procedures (make-hash-table)))
    (dolist (entry +native-procedure-metadata+ procedures)
      (destructuring-bind (name types oid &rest properties) entry
        (declare (ignore properties))
        (let ((builtin (sql-native-catalog-descriptor name types)))
          (when builtin
            (setf (gethash oid procedures) (cons builtin entry)))))))
  "Associate admitted native procedure OIDs with their descriptors and metadata.")

(defun sql-native-procedure-by-oid (oid)
  "Return a native descriptor and its pg_proc metadata for OID."
  (let ((procedure (gethash oid *native-procedures-by-oid*)))
    (values (car procedure) (cdr procedure))))

(defun native-builtin-output-fields (builtin)
  "Describe catalog OUT parameters for scalar as well as record results."
  (or (scalar-builtin-catalog-output-fields builtin)
      (scalar-builtin-record-fields builtin)))

(defun sql-rewind-routine-acl (grant roles)
  "Render restricted EXECUTE ACLs from the same grants used by file evaluators."
  (if grant
      (sql-routine-metadata-array
       :aclitem
       (cons "postgres=X/postgres"
             (loop for role in roles
                   for name = (pg-role-name role)
                   when (and (not (string= name "postgres"))
                             (member grant (pg-role-function-grants role)))
                     collect (format nil "~a=X/postgres"
                                     (sql-acl-name-output name)))))
      +null+))

(defun sql-native-procedure-kind (oid)
  "Return the native pg_proc kind code when the OID is registered."
  (nth 11 (nth-value 1 (sql-native-procedure-by-oid oid))))

(defun sql-native-routine-identity-override (oid database transaction)
  "Read an OID's private or published native identity override."
  (when database
    (if (and transaction (eq database (catalog-transaction-database transaction)))
        (catalog-transaction-lookup transaction :native-routine-namespace oid)
        (gethash oid (database-native-routine-namespaces database)))))

(defun native-routine-override-namespace (override)
  "Read the namespace from a legacy move or a move/rename override."
  (or (if (consp override) (car override) override) 11))

(defun sql-native-routine-visible-identity
    (oid canonical-name &optional (database (and *backend* *catalog* (current-database)))
                          (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Return the visible SQL name and namespace from one catalog lookup."
  (let ((override (sql-native-routine-identity-override oid database transaction)))
    (values (if (consp override) (cdr override) canonical-name)
            (native-routine-override-namespace override))))

(defun sql-native-routine-visible-name
    (oid canonical-name &optional (database (and *backend* *catalog* (current-database)))
                          (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Return the current catalog name while retaining the canonical dispatch name."
  (values (sql-native-routine-visible-identity oid canonical-name database transaction)))

(defun sql-native-routine-namespace-oid
    (oid &optional (database (and *backend* *catalog* (current-database)))
           (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Read the native routine's transaction-visible namespace, defaulting to pg_catalog."
  (nth-value 1 (sql-native-routine-visible-identity oid nil database transaction)))

(defun visible-native-procedure-entries
    (name &optional (database (and *backend* *catalog* (current-database)))
            (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Return canonical metadata for the native OIDs currently named NAME."
  (let ((entries (gethash name *native-procedure-entries-by-name*)))
    (when (and database
               (or (plusp (hash-table-count (database-native-routine-namespaces database)))
                   (and transaction (eq database (catalog-transaction-database transaction)))))
      (setf entries
            (remove-if (lambda (entry)
                         (consp (sql-native-routine-identity-override (third entry) database transaction)))
                       entries))
      (catalog-map-visible-relations
       (lambda (oid override)
         (when (and (consp override) (string= name (cdr override)))
           (let ((entry (nth-value 1 (sql-native-procedure-by-oid oid))))
             (when entry (push entry entries)))))
       database :native-routine-namespace nil transaction))
    entries))

(defun validate-native-routine-namespace-signature (oid database)
  "Check the resulting native signature against both routine catalogs."
  (multiple-value-bind (routine metadata) (sql-native-procedure-by-oid oid)
    (unless routine (ereport "XX000" "native routine OID ~d is missing from the catalog" oid))
    (destructuring-bind (canonical-name types &rest properties) metadata
      (declare (ignore properties))
      (let* ((name (sql-native-routine-visible-name oid canonical-name database nil))
             (namespace (sql-native-routine-namespace-oid oid database nil))
             (signature (mapcar #'sql-native-signature-type-oid types)))
        (labels ((same-signature-p (candidate-types)
                   (equal signature (mapcar #'sql-native-signature-type-oid candidate-types)))
                 (conflict ()
                   (ereport "40001" "native routine ~a has a conflicting catalog signature" name)))
          (dolist (entry (visible-native-procedure-entries name database nil))
            (destructuring-bind (candidate-name candidate-types candidate-oid &rest properties) entry
              (declare (ignore candidate-name properties))
              (when (and (/= oid candidate-oid)
                         (eql namespace (sql-native-routine-namespace-oid candidate-oid database nil))
                         (same-signature-p candidate-types)
                         (sql-native-procedure-by-oid candidate-oid))
                (conflict))))
          (maphash (lambda (key stored)
                     (let ((matches (and (string= name (pg-routine-name stored))
                                         (eql namespace (sql-namespace-oid (pg-routine-schema stored)))
                                         (same-signature-p (pg-routine-argument-types stored)))))
                       (when (if (= oid (pg-routine-oid stored))
                                 (not (and matches (equal key (list (pg-routine-schema stored) name types))))
                                 matches)
                         (conflict))))
                   (database-routines database)))))))

(defun sql-native-procedure-rows (roles &optional replaced-oids)
  "Project native routine metadata under its visible catalog identity."
  (loop with database = (and *backend* *catalog* (current-database))
        with transaction = (and *backend* (backend-catalog-transaction *backend*))
        for entry in +native-procedure-metadata+
        for (name types oid source parallel names language nil rows defaults leakproof-p kind) = entry
        for builtin = (sql-native-procedure-by-oid oid)
        when (and builtin (not (and replaced-oids (gethash oid replaced-oids))))
          collect
          (let* ((argument-oids (map 'vector #'sql-native-signature-type-oid types))
                 (variadic-type (or (scalar-builtin-catalog-variadic-element-type builtin)
                                    (when (member :variadic-any types) :variadic-any)))
                 (variadic-oid (if variadic-type (sql-native-signature-type-oid variadic-type) 0))
                 (fields (native-builtin-output-fields builtin))
                 (all-oids (when (or variadic-type fields)
                             (concatenate 'vector argument-oids
                                          (mapcar (lambda (field)
                                                    (sql-native-signature-type-oid (second field)))
                                                  fields))))
                 (modes (when all-oids
                          (append (loop for tail on types
                                        collect (char-code (if (and variadic-type (null (rest tail)))
                                                               #\v #\i)))
                                  (make-list (length fields) :initial-element (char-code #\o)))))
                 (all-names (append names (mapcar #'first fields))))
            (vector oid (sql-native-routine-visible-name oid name database transaction)
                    (sql-native-routine-namespace-oid oid database transaction) +bootstrap-role-oid+
                    (sql-routine-language-oid (or language :internal)) (native-procedure-cost entry) (or rows 0.0f0)
                    variadic-oid
                    (or (loop for (support-oid nil nil . supported-oids) in +native-planner-support+
                              when (member oid supported-oids) return support-oid)
                        0)
                    (char-code (or kind #\f)) nil leakproof-p
                    ;; The file evaluator checks EXECUTE before returning NULL.
                    (or (scalar-builtin-strict-p builtin)
                        (not (null (scalar-builtin-rewind-file-grant builtin))))
                    (not (null rows))
                    (char-code (ecase (scalar-builtin-volatility builtin)
                                 (:immutable #\i) (:stable #\s) (:volatile #\v)))
                    (char-code (or parallel #\s))
                    (length types) (count-if #'identity defaults)
                    (sql-native-signature-type-oid
                     (if (scalar-builtin-record-fields builtin) :record (scalar-builtin-result-type builtin)))
                    (make-sql-oidvector argument-oids)
                    (if all-oids (sql-routine-metadata-array :oid all-oids) +null+)
                    (if modes (sql-routine-metadata-array :char modes) +null+)
                    (if all-names (sql-routine-metadata-array :text all-names) +null+)
                    (sql-routine-default-list-sql types defaults)
                    +null+ source +null+
                    (or (when (eq language :sql) (sql-native-function-deparsed-body oid nil)) +null+)
                    +null+
                    (sql-rewind-routine-acl (scalar-builtin-rewind-file-grant builtin) roles)))))
