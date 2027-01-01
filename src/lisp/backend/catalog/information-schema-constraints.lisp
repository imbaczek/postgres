;;;; Constraint and key discovery over the same identities as pg_constraint.

(in-package #:pg)

(defun information-constraint-kind (kind)
  (ecase kind
    ((#\n #\c) "CHECK")
    (#\f "FOREIGN KEY")
    (#\p "PRIMARY KEY")
    (#\u "UNIQUE")))

(defun information-table-constraint (db table name kind object)
  (let ((key (char= kind #\f)))
    (vector db "public" name db "public" (pg-class-name table)
            (information-constraint-kind kind)
            (information-yes-no (and key (pg-foreign-key-deferrable-p object)))
            (information-yes-no (and key (pg-foreign-key-initially-deferred-p object)))
            "YES"
            (if (char= kind #\u)
                (information-yes-no (not (pg-index-nulls-not-distinct-p object)))
                +null+))))

(defun information-referential-constraint (db key index)
  "A reference to a bare unique index has no unique constraint identity.
The foreign key row still exists, but its unique constraint fields are NULL."
  (let ((named (and index (pg-index-constraint-p index))))
    (vector db "public" (pg-foreign-key-name key)
            (if named db +null+) (if named "public" +null+)
            (if named (pg-index-name index) +null+)
            (ecase (pg-foreign-key-match-type key)
              (:simple "NONE") (:full "FULL") (:partial "PARTIAL"))
            (sql-foreign-key-action-name (pg-foreign-key-update-action key))
            (sql-foreign-key-action-name (pg-foreign-key-delete-action key)))))

(defun information-key-position (index attnum)
  "A REFERENCES list may permute the unique index's keys. Use the actual
index order for position_in_unique_constraint, excluding INCLUDE columns."
  (let ((position (and index (position attnum (pg-index-columns index)))))
    (if position (1+ position) +null+)))

(defun information-constraint-rows (view &optional schema relation)
  "Gather relation and index identities once to avoid rescanning the
catalog for each composite key. Column and table usage name the referenced
table for a foreign key. Key column usage names the referencing table."
  (when (and schema (not (equal schema "public")))
    (return-from information-constraint-rows nil))
  (with-write-lock
    (let* ((db (sql-current-database))
           (access (information-role-access))
           (selected (and relation (lookup-table-by-name relation)))
           (tables (unless relation (make-hash-table :test #'eql)))
           (indexes (when (and (not relation) (member view '(:keys :references)))
                      (make-hash-table :test #'eql)))
           (rows nil))
      (when (and relation (not selected)) (return-from information-constraint-rows nil))
      (when (and (eq view :checks) (information-has-role-p access +bootstrap-role-oid+))
        (loop for (nil nil name clause) in +information-domain-checks+
              do (push (vector db "information_schema" name clause) rows)))
      (flet ((collect-objects (kind key map)
               (when map
                 (catalog-map-visible-relations
                  (lambda (name object)
                    (declare (ignore name))
                    (setf (gethash (funcall key object) map) object))
                  (current-database) kind))))
        (collect-objects :table #'pg-class-oid tables)
        (collect-objects :index #'pg-index-oid indexes))
      (flet ((column-name (table attnum)
               (pg-column-name (aref (pg-class-columns table) (1- attnum))))
             (referenced-index (key)
               (let ((oid (pg-foreign-key-referenced-index-oid key)))
                 (if indexes (gethash oid indexes) (find-index-by-oid oid)))))
        (map-catalog-constraints
         (lambda (owner oid name kind columns object)
           (declare (ignore oid))
           (let* ((fk (char= kind #\f))
                  (usage (member view '(:table-use :column-use)))
                  (table (or selected (gethash (if (and fk usage)
                                                   (pg-foreign-key-referenced-table-oid object)
                                                   owner)
                                               tables))))
             (when (and table
                        (case view
                          ((:constraints :references)
                           (information-table-access-p access table +information-write-rights+))
                          (:keys (information-table-access-p access table +information-column-rights+))
                          (otherwise (information-has-role-p access (pg-class-owner table)))))
               (ecase view
                 (:constraints
                  (push (information-table-constraint db table name kind object) rows))
                 (:checks
                  (when (member kind '(#\c #\n))
                    (let ((clause (if (char= kind #\n)
                                      (format nil "~a IS NOT NULL" (pg-column-name object))
                                      (catalog-display-expression-sql (getf object :expression) table nil))))
                      (push (vector db "public" name clause) rows))))
                 (:references
                  (when fk
                    (push (information-referential-constraint db object (referenced-index object)) rows)))
                 (:keys
                  (when (member kind '(#\p #\u #\f))
                    (loop with index = (and fk (referenced-index object))
                          with remote = (and fk (pg-foreign-key-referenced-columns object))
                          for attnum in columns for position from 1
                          do (push (vector db "public" name db "public" (pg-class-name table)
                                           (column-name table attnum) position
                                           (if fk (information-key-position index (pop remote)) +null+))
                                   rows))))
                 (:table-use
                  (when (member kind '(#\p #\u #\f))
                    (push (vector db "public" (pg-class-name table) db "public" name) rows)))
                 (:column-use
                  (dolist (attnum (if fk (pg-foreign-key-referenced-columns object) columns))
                    (push (vector db "public" (pg-class-name table)
                                  (column-name table attnum) db "public" name)
                          rows)))))))
         selected))
      rows)))

(defun information-table-constraints-rows (&optional schema relation)
  (information-constraint-rows :constraints schema relation))

(defun information-check-constraints-rows ()
  (information-constraint-rows :checks))

(defun information-domain-constraints-rows ()
  "PUBLIC has USAGE on all five installed domains, including the two with checks."
  (loop with db = (sql-current-database)
        for (nil domain name) in +information-domain-checks+
        collect (vector db "information_schema" name db "information_schema"
                        (second (information-domain-by-oid domain)) "NO" "NO")))

(defun information-domain-udt-usage-rows ()
  "This view checks membership in the base type's owner role, not domain USAGE."
  (with-write-lock
    (when (information-has-role-p (information-role-access) +bootstrap-role-oid+)
      (loop with db = (sql-current-database)
            for (nil name type) in +information-schema-domains+
            collect (vector db "pg_catalog" (sql-type-catalog-name type) db "information_schema" name)))))

(defun information-key-column-usage-rows (&optional schema relation)
  (information-constraint-rows :keys schema relation))

(defun information-referential-constraints-rows ()
  (information-constraint-rows :references))

(defun information-constraint-column-usage-rows ()
  (information-constraint-rows :column-use))

(defun information-constraint-table-usage-rows ()
  (information-constraint-rows :table-use))
