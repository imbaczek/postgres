;;;; Canonical SQL for table, index, constraint and sequence definitions.

(in-package #:pg)

(defun catalog-index-key-sql (key table &optional display-p pretty)
  (if (integerp key)
      (funcall (if display-p #'catalog-display-identifier #'catalog-sql-quote-ident)
               (pg-column-name (aref (pg-class-columns table) (1- key))))
      (let ((sql (if display-p
                     (catalog-display-expression-sql key table pretty)
                     (catalog-canonical-expression-sql key table))))
        (if (and display-p (member (first key) '(:func :array-length :coalesce :nullif)))
            sql
            (format nil "(~a)" sql)))))

(defun catalog-display-expression-sql (expression table pretty)
  "Render expression SQL for catalog inspection without changing its replay text."
  (catalog-index-expression-content
   expression
   (catalog-canonical-expression-sql expression table nil nil nil nil
                                     (if pretty :pretty-index :index))
   pretty))

(defun catalog-column-definition-sql (column)
  (with-output-to-string (stream)
    (format stream "~a ~a"
            (catalog-sql-quote-ident (pg-column-name column))
            (let ((type (pg-column-type column))
                  (typmod (pg-column-typmod column)))
              (case type
                (:timestamp
                 (concatenate 'string (catalog-expression-type-sql type typmod) " without time zone"))
                ((:bool :uuid :date :interval :timetz :timestamptz :time :float4 :float8 :int2 :int4 :int8
                  :numeric :text :name :json :jsonb :inet :bytea :bytea-array :json-array :jsonb-array :inet-array :varchar :bit :varbit :bit-array :varbit-array
                  :bool-array :int2-array :int4-array :int8-array :text-array :varchar-array :name-array :uuid-array
                  :oid :oid-array :xid :xid-array :oid8 :oid8-array :xid8 :xid8-array :pg-lsn :pg-lsn-array :regcollation :regcollation-array)
                 (catalog-expression-type-sql type typmod))
                (otherwise (error "cannot publish unsupported type ~a" type)))))
    (when (pg-column-collation-oid column)
      (format stream " COLLATE pg_catalog.~a"
              (sql-collation-display-name (pg-column-collation-oid column))))
    (when (pg-column-notnull column)
      (let ((name (getf (pg-column-not-null-constraint column) :name)))
        (when name (format stream " CONSTRAINT ~a" (catalog-sql-quote-ident name))))
      (write-string " NOT NULL" stream))
    ;; The destination assigns its own relation OIDs. Replay a bound regclass
    ;; constant by name even if the original spelling was a numeric OID.
    (let* ((expression (pg-column-default-expression column))
           (default (if (and expression
                             (some-local-plan-expression
                              (lambda (node walk)
                                (declare (ignore walk))
                                (and (eq (first node) :const)
                                     (eq (expr-type node) :regclass)))
                              expression))
                        (catalog-canonical-expression-sql expression)
                        (catalog-column-default-display-sql column))))
      (when default (format stream " DEFAULT ~a" default)))))

(defun catalog-table-constraint-sql (index table &key definition-only-p)
  (let ((columns (mapcar (lambda (attnum)
                           (catalog-index-key-sql attnum table definition-only-p))
                         (pg-index-columns index))))
    (format nil "~@[CONSTRAINT ~a ~]~a~a (~{~a~^, ~})~@[ INCLUDE (~{~a~^, ~})~]"
            (unless definition-only-p (catalog-sql-quote-ident (pg-index-name index)))
            (if (pg-index-primary-p index) "PRIMARY KEY" "UNIQUE")
            (if (and (pg-index-nulls-not-distinct-p index)
                     (not (pg-index-primary-p index)))
                " NULLS NOT DISTINCT" "")
            columns
            (mapcar (lambda (attnum) (catalog-index-key-sql attnum table definition-only-p))
                    (pg-index-include-columns index)))))

(defun catalog-check-expression-attnums (expression)
  "Return referenced columns in first occurrence order, as in StoreRelCheck."
  (let ((columns nil))
    (some-local-plan-expression
     (lambda (node walk)
       (declare (ignore walk))
       (when (eq (first node) :col)
         (pushnew (second node) columns))
       nil)
     expression)
    (nreverse columns)))

(defun catalog-check-expression-sql (check table &key (display-p nil) pretty)
  (labels ((contains-json-predicate-p (node)
             (and (consp node)
                  (or (eq (car node) :is-json)
                      (contains-json-predicate-p (car node))
                      (contains-json-predicate-p (cdr node))))))
    (let* ((expression (getf check :expression))
           (json-predicate-p (contains-json-predicate-p expression)))
      (if (or json-predicate-p (catalog-temporal-constant-p expression))
          (if (and display-p json-predicate-p)
              (catalog-display-expression-sql expression table pretty)
              (catalog-canonical-expression-sql expression table))
          (getf check :sql)))))

(defun catalog-table-definition-sql (table &optional database)
  (let* ((checks (sort (copy-list (pg-class-checks table)) #'string< :key (lambda (check) (getf check :name))))
         (constraints (mapcar (lambda (index) (catalog-table-constraint-sql index table))
                              (sort (remove-if-not #'pg-index-constraint-p (table-indexes table database))
                                    #'string< :key #'pg-index-name)))
         (name (catalog-sql-quote-ident (pg-class-name table)))
         (definitions (append (loop for column across (pg-class-columns table)
                                    unless (pg-column-dropped-p column)
                                      collect (catalog-column-definition-sql column))
                              constraints
                              (loop for check in checks when (getf check :validated)
                                    collect (format nil "CONSTRAINT ~a CHECK (~a)"
                                                    (catalog-sql-quote-ident (getf check :name))
                                                    (catalog-check-expression-sql check table))))))
    (with-output-to-string (stream)
      (format stream "CREATE TABLE ~a (~{~a~^, ~})" name definitions)
      (when (pg-class-autovacuum-options table)
        (format stream " WITH (~{~a = ~a~^, ~})"
                (loop with options = (pg-class-autovacuum-options table)
                      for key in (sort (loop for (key) on options by #'cddr collect key) #'string<)
                      for value = (getf options key)
                      append (list (string-downcase key)
                                   (catalog-autovacuum-option-text key value)))))
      ;; CREATE TABLE cannot mark checks NOT VALID. Preserve their state with
      ;; separate ALTERs while the bootstrap target is still empty.
      (dolist (check checks)
        (unless (getf check :validated)
          (format stream "; ALTER TABLE ~a ADD CONSTRAINT ~a CHECK (~a) NOT VALID"
                  name (catalog-sql-quote-ident (getf check :name)) (catalog-check-expression-sql check table))))
      (loop for column across (pg-class-columns table)
            for storage = (pg-column-effective-storage column)
            unless (or (pg-column-dropped-p column)
                       (char= storage (sql-type-storage-code (pg-column-type column))))
              do (format stream "; ALTER TABLE ~a ALTER COLUMN ~a SET STORAGE ~a"
                         name (catalog-sql-quote-ident (pg-column-name column))
                         (case storage (#\p "PLAIN") (#\e "EXTERNAL")
                               (#\x "EXTENDED") (#\m "MAIN")))))))

(defun catalog-standalone-index-definition-sql (index table &key display-p qualify-p pretty)
  "Spell out the operator class in bootstrap DDL. As in ruleutils.c,
the display form omits a default class and quotes option values."
  (let ((identifier (if display-p #'catalog-display-identifier #'catalog-sql-quote-ident))
        (class (index-opclass-name index (not display-p)))
        (pages (pg-index-pages-per-range index)))
    (format nil "CREATE ~aINDEX ~a~a ON ~a~a~a (~{~a~^, ~})~@[ INCLUDE (~{~a~^, ~})~]~a~@[ WHERE ~a~]"
            (if (pg-index-unique-p index) "UNIQUE " "")
            (if display-p "" "IF NOT EXISTS ")
            (funcall identifier (pg-index-name index))
            (if qualify-p "public." "")
            (funcall identifier (pg-class-name table))
            (if (or display-p (not (btree-index-p index)))
                (format nil " USING ~(~a~)" (pg-index-method index)) "")
            (loop for key in (index-key-specifications index)
                  for overrides = (pg-index-key-collations index) then (rest overrides)
                  for sql = (catalog-index-key-sql key table display-p pretty)
                  collect (cond ((first overrides)
                                 (format nil "~a COLLATE ~a" sql (sql-collation-display-name (first overrides))))
                                (class (format nil "~a ~a" sql class))
                                (t sql)))
            (mapcar (lambda (attnum) (catalog-index-key-sql attnum table display-p pretty))
                    (pg-index-include-columns index))
            (cond (pages
                   (format nil (if display-p " WITH (pages_per_range='~d')" " WITH (pages_per_range=~d)") pages))
                  ((and (pg-index-unique-p index) (pg-index-nulls-not-distinct-p index))
                   " NULLS NOT DISTINCT")
                  (t ""))
            (when (pg-index-predicate index)
              (if display-p
                  (catalog-display-expression-sql (pg-index-predicate index) table pretty)
                  (catalog-canonical-expression-sql (pg-index-predicate index) table))))))

(defun catalog-sequence-definition-sql (sequence)
  (format nil "CREATE SEQUENCE IF NOT EXISTS ~a INCREMENT BY ~d MINVALUE ~d MAXVALUE ~d START WITH ~d"
          (catalog-sql-quote-ident (pg-sequence-name sequence))
          (pg-sequence-increment sequence)
          (pg-sequence-min-value sequence)
          (pg-sequence-max-value sequence)
          (pg-sequence-start-value sequence)))
