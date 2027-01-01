;;;; namespace.lisp -- name resolution helpers.

(in-package #:pg)

(defun sql-relation-base-name (reference)
  "Return a relation identifier without interpreting dots inside a quoted name."
  (typecase reference
    (sql-relation-name (sql-relation-name-name reference))
    (view-relation-reference (view-relation-reference-name reference))
    (t reference)))

(defun session-search-path ()
  "Return the raw per-session search_path, including the PostgreSQL default."
  (if *backend*
      (gethash "search_path" (backend-settings *backend*) "\"$user\", public")
      "\"$user\", public"))

(defun split-sql-identifier-list (text separator invalid)
  "Follow C SplitIdentifierString for a delimited identifier list."
  (declare (dynamic-extent invalid))
  (let ((position 0)
        (end (length text))
        (names nil))
    (labels ((space-p (character) (member (char-code character) '(9 10 11 12 13 32)))
             (skip-space ()
               (loop while (and (< position end) (space-p (char text position)))
                     do (incf position)))
             (read-name ()
               (when (= position end) (funcall invalid))
               (if (= (char-code (char text position)) 34)
                   (progn
                     (incf position)
                     (with-output-to-string (output)
                       (loop
                         (when (= position end) (funcall invalid))
                         (let ((character (char text position)))
                           (incf position)
                           (if (= (char-code character) 34)
                               (if (and (< position end)
                                        (= (char-code (char text position)) 34))
                                   (progn (write-char character output) (incf position))
                                   (return))
                               (write-char character output))))))
                   (let ((start position))
                     (loop while (and (< position end)
                                      (char/= (char text position) separator)
                                      (not (space-p (char text position))))
                           do (incf position))
                     (when (= start position) (funcall invalid))
                     (map 'string
                          (lambda (character)
                            (if (<= 65 (char-code character) 90)
                                (code-char (+ (char-code character) 32))
                                character))
                          (subseq text start position))))))
      (skip-space)
      (when (= position end) (return-from split-sql-identifier-list nil))
      (loop
        (push (read-name) names)
        (skip-space)
        (when (= position end) (return (nreverse names)))
        (unless (char= (char text position) separator) (funcall invalid))
        (incf position)
        (skip-space)))))

(defun sql-qualified-name-parts (text)
  "Read a name passed as text, preserving quoted dots and case like textToQualifiedNameList."
  (flet ((invalid () (ereport "42602" "invalid name syntax")))
    (mapcar #'sql-name-input (or (split-sql-identifier-list text #\. #'invalid) (invalid)))))

(defun search-path-identifiers (text &optional (parameter "search_path"))
  (split-sql-identifier-list text #\,
                             (lambda () (ereport "22023" "invalid value for parameter ~s: ~s" parameter text))))

(defun sql-search-path-schema-p (name)
  (member name '("public" "pg_catalog" "information_schema") :test #'string=))

(defun parse-sql-search-path (text)
  "Resolve existing schemas from C-style search_path identifiers."
  (remove-duplicates
   (remove-if-not #'sql-search-path-schema-p
                  (search-path-identifiers text))
   :test #'string= :from-end t))

(defun explicit-sql-search-path ()
  "Resolve existing explicit schemas without implicitly adding pg_catalog."
  (parse-sql-search-path (session-search-path)))

(defun ensure-sql-creation-schema ()
  "Refuse unqualified creation when no supported creation schema exists."
  (let ((schema (first (explicit-sql-search-path))))
    (unless schema (ereport "3F000" "no schema has been selected to create in"))
    (unless (string= schema "public")
      (ereport "0A000" "creation in schema \"~a\" is not supported" schema))))

(defvar *sql-search-path-cache* nil
  "One (setting . effective path) entry per connection. NIL disables caching.")

(defun effective-sql-search-path ()
  "Return the read-only lookup order, including implicit pg_catalog.
The supported schemas are fixed and independent of role. Compare the raw
setting on every use so SET LOCAL and rollback take effect immediately."
  (let ((text (session-search-path)))
    (if (and *sql-search-path-cache* (equal text (car *sql-search-path-cache*)))
        (cdr *sql-search-path-cache*)
        (let* ((schemas (parse-sql-search-path text))
               (path (if (member "pg_catalog" schemas :test #'string=)
                         schemas
                         (cons "pg_catalog" schemas))))
          (when *sql-search-path-cache*
            (setf *sql-search-path-cache* (cons (copy-seq text) path)))
          path))))

(defparameter +sql-namespace-oids+
  '(("pg_catalog" . 11) ("pg_toast" . 99) ("public" . 2200) ("information_schema" . 12463)))

(defun sql-namespace-oid (name)
  "Return the OID of an admitted schema name, or NIL."
  (cdr (assoc name +sql-namespace-oids+ :test #'string=)))

(defun sql-namespace-rows ()
  "Expose the built-in schemas and their installed ownership and ACLs."
  (flet ((acl (owner)
           (make-sql-array :element-type-id :aclitem
                           :elements (vector (sql-makeaclitem owner owner "USAGE,CREATE" nil)
                                             (sql-makeaclitem 0 owner "USAGE" nil))
                           :dimensions '(2) :lower-bounds '(1))))
    (list (vector (sql-namespace-oid "pg_catalog") "pg_catalog" +bootstrap-role-oid+ (acl +bootstrap-role-oid+))
          (vector (sql-namespace-oid "pg_toast") "pg_toast" +bootstrap-role-oid+ +null+)
          (vector (sql-namespace-oid "public") "public" 6171 (acl 6171))
          (vector (sql-namespace-oid "information_schema") "information_schema"
                  +bootstrap-role-oid+ (acl +bootstrap-role-oid+)))))

(defun sql-regnamespace-input (text)
  (cond
    ((string= text "-") 0)
    ((and (plusp (length text)) (every (lambda (c) (find c "0123456789")) text))
     (sql-oid-input text))
    (t
     (let ((name (parse-view-reference-text text)))
       (when (sql-relation-name-p name)
         (ereport "42602" "invalid schema name ~s" text))
       (or (sql-namespace-oid name)
           (ereport "3F000" "schema ~s does not exist" name))))))

(defun sql-regnamespace-output (oid)
  (if (zerop oid)
      "-"
      (or (car (rassoc oid +sql-namespace-oids+ :test #'eql))
          (format nil "~d" oid))))

(defstruct prepared-routine-bindings search-path calls relations regclass-literals virtual-relation-reads bootstrap-planned-p)

(defvar *prepared-routine-bindings* nil
  "Routine and relation selections for one extended-protocol statement.")

(defvar *admitting-prepared-bootstrap-plans-p* nil
  "True while admitting a prepared SELECT's executable plan at Bind.")

(defun observe-prepared-relation (reference table)
  "Record the identity and definition of a resolved prepared-query relation."
  (when (and *prepared-routine-bindings* (not (sql-system-relation-p table)))
    (let* ((bindings *prepared-routine-bindings*)
           (relations (or (prepared-routine-bindings-relations bindings)
                          (setf (prepared-routine-bindings-relations bindings)
                                (make-hash-table :test #'eql)))))
      (unless (gethash reference relations)
        (setf (gethash reference relations)
              (cons table (catalog-relation-definition-version table))))))
  table)

(defun lookup-sql-relation (reference)
  "Resolve SQL qualification in search order. A non-table name masks
later schemas. Return it separately for callers that report wrong kind."
  (let* ((name (sql-relation-base-name reference))
         (schemas (if (sql-relation-name-p reference)
                      (list (sql-relation-name-schema reference))
                      (effective-sql-search-path))))
    (loop for schema in schemas
          for relation = (if (string= schema "public")
                             (lookup-public-relation-by-name name (current-database))
                             (lookup-sql-system-relation name schema))
          when relation return (if (pg-class-p relation)
                                   (observe-prepared-relation reference relation)
                                   (values nil relation)))))

(defun missing-sql-relation (reference)
  (ereport "42P01" "relation \"~a\" does not exist"
           (if (sql-relation-name-p reference)
               (format nil "~a.~a" (sql-relation-name-schema reference)
                       (sql-relation-name-name reference))
               reference)))

(defun sql-relation-or-error (reference)
  "Resolve an existing SQL relation, reporting its original identifier."
  (or (lookup-sql-relation reference)
      (missing-sql-relation reference)))

(defun lookup-bound-routine-target (reference)
  "Resolve a stored mutation by OID and verify the attributes it intends to use."
  (let ((table (find-table-by-oid (view-relation-reference-oid reference))))
    (when table
      (loop for (attnum name type typmod) in (view-relation-reference-attributes reference)
            for column = (find attnum (pg-class-columns table) :key #'pg-column-attnum)
            unless (and column (not (pg-column-dropped-p column))
                        (eq type (pg-column-type column))
                        (eql typmod (pg-column-typmod column)))
              do (ereport "0A000" "column \"~a\" of stored routine target \"~a\" has changed"
                          name (pg-class-name table))))
    table))

(defun lookup-sql-user-relation (name &optional partitioned-p)
  "Resolve a writable relation, preserving missing-object handling for IF EXISTS."
  (let ((table (if (view-relation-reference-p name)
                   (lookup-bound-routine-target name)
                   (lookup-sql-relation name))))
    (when (and table (sql-system-relation-p table))
      (ereport "0A000" "operation on read-only catalog relation is not supported"))
    (when (and table (pg-class-view-definition table))
      (ereport "42809" "operation on read-only view \"~a\" is not supported"
               (pg-class-name table)))
    (when (and table (pg-class-partitioning table) (not partitioned-p))
      (ereport "0A000" "operation requires a physical table, got partitioned table ~s"
               (pg-class-name table)))
    table))

(defun resolve-table-or-error (name &optional partitioned-p)
  (or (lookup-sql-user-relation name partitioned-p)
      (missing-sql-relation name)))

(defun current-schema-name ()
  (or (first (explicit-sql-search-path)) +null+))

(defun sql-current-schemas (include-implicit-p)
  "Return the current relation lookup path as a name array."
  (let* ((schemas (if include-implicit-p (effective-sql-search-path) (explicit-sql-search-path)))
         (elements (map 'vector #'copy-seq schemas)))
    (make-sql-array :element-type-id :name :elements elements
                    :dimensions (when schemas (list (length elements)))
                    :lower-bounds (when schemas '(1)))))
