;;;; Resolve and format SQL routine identities, including the regproc and regprocedure aliases.

(in-package #:pg)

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
             (with-write-lock-if-needed
               (let ((matches (if procedure-p
                                  (sql-regproc-candidates name schemas types)
                                  (sql-regproc-candidates name schemas))))
                 (cond ((null matches) (ereport "42883" "function ~s does not exist" text))
                       ((rest matches) (ereport "42725" "more than one function named ~s" text))
                       (t (first matches))))))))))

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
  (with-write-lock-if-needed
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
