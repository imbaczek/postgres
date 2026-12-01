;;;; catalog-replication-schema.lisp -- Canonical schema SQL and logical replication bootstrap.

(in-package #:pg)

(defun catalog-sql-quote-ident (name)
  (with-output-to-string (stream)
    (write-char #\" stream)
    (loop for char across name
          do (when (char= char #\") (write-char #\" stream))
             (write-char char stream))
    (write-char #\" stream)))

(defun catalog-sql-literal (value)
  (with-output-to-string (stream)
    (write-char #\' stream)
    (loop for char across value
          do (when (char= char #\') (write-char #\' stream))
             (write-char char stream))
    (write-char #\' stream)))

(defun catalog-temporal-constant-p (expression)
  "Detect cooked temporal constants whose meaning must survive replay."
  (and (consp expression)
       (or (and (eq (first expression) :const)
                (member (getf (cddr expression) :type)
                        '(:date :time :timetz :timestamp :timestamptz :interval)))
           (and (member (first expression) '(:any :all))
                (consp (fourth expression)) (eq (first (fourth expression)) :scalar-array-const)
                (member (getf (cddddr expression) :element-target)
                        '(:date :time :timetz :timestamp :timestamptz :interval)))
           (catalog-temporal-constant-p (car expression))
           (catalog-temporal-constant-p (cdr expression)))))

(defun catalog-expression-type-sql (type typmod)
  "Render an expression type and its effective typmod for canonical replay."
  (case type
    (:date "date") (:time (if (minusp typmod) "time" (format nil "time(~d)" typmod)))
    (:timetz (format nil "time~a with time zone" (if (minusp typmod) "" (format nil "(~d)" typmod))))
    ((:timestamp :timestamptz)
     (format nil "timestamp~a~a" (if (minusp typmod) "" (format nil "(~d)" typmod))
             (if (eq type :timestamptz) " with time zone" "")))
    (:interval
     (multiple-value-bind (range precision) (sql-interval-typmod-components typmod)
       (if (and (not (minusp typmod)) (/= precision #xffff)
                (/= range #x7fff) (not (logbitp 12 range)))
           (format nil "\"interval\"(~d,~d)" range precision)
           (format nil "interval~a" (sql-interval-typmod-sql typmod)))))
    (:numeric (if (< typmod 4) "numeric"
                  (multiple-value-bind (precision scale) (sql-numeric-typmod-components typmod)
                    (format nil "numeric(~d,~d)" precision scale))))
    (:varchar (let ((length (sql-varchar-typmod-length typmod)))
                (if length (format nil "varchar(~d)" length) "varchar")))
    ((:varchar-array :date-array :time-array :timetz-array :timestamp-array
                     :timestamptz-array :interval-array)
     (concatenate 'string (catalog-expression-type-sql (sql-array-element-type type) typmod) "[]"))
    (:bit (if (minusp typmod) "\"bit\"" (format nil "bit(~d)" typmod)))
    ((:int2 :int4 :int8 :float4 :float8 :bool :uuid :text :json :jsonb :bytea :name
      :oid :oid8 :pg-lsn :char :int2vector :text-array :bytea-array :json-array :jsonb-array
            :bool-array :int2-array :int4-array :int8-array :uuid-array)
     (sql-type-display-name type))
    (otherwise (ereport "0A000" "cannot serialize stored expression type ~a" type))))

(defun catalog-temporal-value-text (value type)
  "Format a temporal value in a session-independent representation."
  (case type
    (:date (sql-date-output value)) (:time (sql-time-output value))
    (:timetz (sql-timetz-output value)) (:timestamp (sql-timestamp-output value nil))
    (:timestamptz (sql-timestamp-output value t)) (:interval (sql-interval-output value))
    (otherwise (ereport "0A000" "cannot serialize temporal array type ~a" type))))

(defun catalog-canonical-constant-sql (expression)
  "Render a cooked constant without consulting session format settings."
  (let* ((value (second expression)) (type (getf (cddr expression) :type))
                                     (typmod (or (getf (cddr expression) :typmod) -1))
                                     (type-sql (unless (or (eq type :pg-node-tree)
                                                           (and (eq type :record) (eq value +null+)))
                                                 (catalog-expression-type-sql type typmod))))
    (when (eq type :pg-node-tree)
      (unless (eq value +null+) (ereport "0A000" "cannot serialize pg_node_tree constant"))
      (return-from catalog-canonical-constant-sql "NULL"))
    (if (eq value +null+)
        (if type-sql (format nil "CAST(NULL AS ~a)" type-sql) "NULL")
        (let ((text (case type
                      (:date (sql-date-output value)) (:time (sql-time-output value))
                      (:timetz (sql-timetz-output value)) (:timestamp (sql-timestamp-output value nil))
                      (:timestamptz (sql-timestamp-output value t))
                      (:interval (sql-interval-output value))
                      ((:date-array :time-array :timetz-array :timestamp-array
                        :timestamptz-array :interval-array)
                       (sql-array-output value #'catalog-temporal-value-text))
                      ((:float4 :float8) (sql-float-output value type 3))
                      (:numeric (sql-numeric-output value))
                      (:bool (if value "true" "false"))
                      ((:int2 :int4 :int8 :oid) (princ-to-string value))
                      ((:text :varchar :name) value)
                      (otherwise (value->text value type)))))
          (format nil "CAST(~a AS ~a)" (catalog-sql-literal text) type-sql)))))

(defun catalog-canonical-expression-sql (expression &optional table column-renderer outer-renderer subquery-renderer row-renderer)
  "Deparse a cooked expression, using COLUMN-RENDERER for query-scope slots when supplied."
  (labels ((render (node)
             (unless (consp node) (ereport "0A000" "cannot serialize stored expression ~s" node))
             (case (first node)
               (:assignment (render (second node)))
               (:outer-ref
                (unless outer-renderer
                  (ereport "0A000" "cannot serialize an outer reference without its query scope"))
                (funcall outer-renderer (second node) (third node)))
               (:subplan
                (unless subquery-renderer
                  (ereport "0A000" "cannot serialize a subquery without its query scope"))
                (funcall subquery-renderer (second node)))
               (:whole-row
                (unless row-renderer
                  (ereport "0A000" "cannot serialize a whole row without its query scope"))
                (funcall row-renderer (getf (cdddr node) :source-index)))
               (:const
                (if (or (getf (cddr node) :view-sequence-oid)
                        (getf (cddr node) :view-nonsequence-oid)
                        (getf (cddr node) :view-missing-regclass-oid))
                    (catalog-sql-literal (or (getf (cddr node) :view-regclass-literal)
                                             (second node)))
                    (catalog-canonical-constant-sql node)))
               (:bool (if (second node) "TRUE" "FALSE"))
               (:col (if column-renderer
                         (funcall column-renderer (second node))
                         (let* ((index (1- (second node)))
                                (columns (and table (pg-class-columns table))))
                           (unless (and columns (<= 0 index) (< index (length columns)))
                             (ereport "0A000" "cannot serialize stored expression column"))
                           (catalog-sql-quote-ident (pg-column-name (aref columns index))))))
               ((:cast :join-relabel) (format nil "CAST(~a AS ~a)" (render (second node))
                                              (catalog-expression-type-sql (getf (cddr node) :type)
                                                                           (or (getf (cddr node) :typmod) -1))))
               (:unary (format nil "(~a ~a)" (second node) (render (third node))))
               (:binop (format nil "(~a ~a ~a)" (render (third node)) (second node) (render (fourth node))))
               (:concat (format nil "(~a || ~a)" (render (second node)) (render (third node))))
               ((:and :or) (format nil "(~a ~a ~a)" (render (second node))
                                   (if (eq (first node) :and) "AND" "OR") (render (third node))))
               (:not (format nil "(NOT ~a)" (render (second node))))
               (:is-null (format nil "(~a IS ~aNULL)" (render (second node)) (if (third node) "NOT " "")))
               (:is-bool (format nil "(~a IS ~a~a)" (render (second node))
                                 (if (third node) "NOT " "") (if (fourth node) "TRUE" "FALSE")))
               (:in (format nil "(~a ~aIN (~{~a~^, ~}))" (render (second node))
                            (if (fourth node) "NOT " "") (mapcar #'render (third node))))
               ((:any :all)
                (let* ((array (fourth node))
                       (element-type (getf (cddddr node) :element-target))
                       (array-sql
                         (cond
                           ((and (consp array) (eq (first array) :scalar-array-const))
                            (catalog-sql-literal
                             (sql-text-array-output
                              (map 'vector (lambda (value)
                                             (cond ((eq value +null+) +null+)
                                                   ((member element-type '(:date :time :timetz :timestamp :timestamptz :interval))
                                                    (catalog-temporal-value-text value element-type))
                                                   ((member element-type '(:float4 :float8))
                                                    (sql-float-output value element-type 3))
                                                   (t (value->text value element-type))))
                                   (second array)))))
                           ((and (consp array) (eq (first array) :const) (eq (second array) +null+)
                                 (not (getf (cddr array) :explicit-cast))) "NULL")
                           (t (render array)))))
                  (format nil "(~a ~a ~a (~a))" (render (third node)) (second node)
                          (if (eq (first node) :any) "ANY" "ALL") array-sql)))
               (:array (if (second node)
                           (format nil "ARRAY[~{~a~^, ~}]" (mapcar #'render (second node)))
                           "CAST('{}' AS text[])"))
               (:record-field
                (let* ((record (second node))
                       (call (and (eq (first record) :col)
                                  (getf (cddr record) :set-function-expression)))
                       (fields (getf (cdddr (or call record)) :fields))
                       (field (nth (third node) fields)))
                  (unless field (ereport "0A000" "cannot serialize stored record field"))
                  (format nil "(~a).~a" (render record) (catalog-sql-quote-ident (first field)))))
               (:array-slice
                (format nil "(~a)~{[~a:~a]~}" (render (second node))
                        (loop for (lower upper) in (third node)
                              append (list (if lower (render lower) "")
                                           (if upper (render upper) "")))))
               (:array-subscript (format nil "(~a)~{[~a]~}" (render (second node))
                                         (mapcar #'render (third node))))
               (:array-length (format nil "array_length(~a, ~a)" (render (second node)) (render (third node))))
               ((:func :single-record :set-func)
                (when (and (eq (first node) :set-func) (null column-renderer))
                  (ereport "0A000" "cannot serialize a set-returning call outside a query"))
                (let ((arguments (mapcar #'render (third node))))
                  (when (and arguments (getf (cdddr node) :variadic))
                    (setf (car (last arguments)) (concatenate 'string "VARIADIC " (car (last arguments)))))
                  (let ((signature (getf (cdddr node) :routine-signature)))
                    (if signature
                        (format nil "~a.~a(~{~a~^, ~})"
                                (catalog-sql-quote-ident (first signature))
                                (catalog-sql-quote-ident (second signature)) arguments)
                        (format nil "~a(~{~a~^, ~})" (catalog-sql-quote-ident (second node)) arguments)))))
               (:join-coalesce
                (format nil "COALESCE(~a, ~a)" (render (second node)) (render (third node))))
               (:coalesce (format nil "COALESCE(~{~a~^, ~})" (mapcar #'render (second node))))
               (:case (format nil "(CASE~{ WHEN ~a THEN ~a~} ELSE ~a END)"
                              (loop for (condition result) in (second node)
                                    append (list (render condition) (render result)))
                              (render (third node))))
               (otherwise (ereport "0A000" "cannot serialize stored expression node ~a" (first node))))))
    (render expression)))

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
                  :numeric :text :json :jsonb :bytea :bytea-array :json-array :jsonb-array :varchar
                        :bool-array :int2-array :int4-array :int8-array :text-array :varchar-array :uuid-array)
                 (catalog-expression-type-sql type typmod))
                (otherwise (error "cannot publish unsupported type ~a" type)))))
    (when (pg-column-notnull column) (write-string " NOT NULL" stream))
    (cond ((pg-column-default-sql column)
           (let* ((expression (pg-column-default-expression column))
                  (sql (if (and expression (catalog-temporal-constant-p expression))
                           (catalog-canonical-expression-sql expression)
                           (pg-column-default-sql column))))
             (format stream " DEFAULT ~a" sql)))
          ((pg-column-default-sequence-name column)
           (format stream " DEFAULT nextval(~a)" (catalog-sql-literal (pg-column-default-sequence-name column)))))))

(defun catalog-table-constraint-sql (index table)
  (let ((columns (mapcar (lambda (attnum)
                           (catalog-sql-quote-ident
                            (pg-column-name
                             (aref (pg-class-columns table) (1- attnum)))))
                         (pg-index-columns index))))
    (format nil "CONSTRAINT ~a ~a~a (~{~a~^, ~})"
            (catalog-sql-quote-ident (pg-index-name index))
            (if (pg-index-primary-p index) "PRIMARY KEY" "UNIQUE")
            (if (and (pg-index-nulls-not-distinct-p index)
                     (not (pg-index-primary-p index)))
                " NULLS NOT DISTINCT" "")
            columns)))

(defun catalog-check-expression-sql (check table)
  (let ((expression (getf check :expression)))
    (if (and expression (catalog-temporal-constant-p expression))
        (catalog-canonical-expression-sql expression table)
        (getf check :sql))))

(defun catalog-table-definition-sql (table &optional database)
  (let* ((checks (sort (copy-list (pg-class-checks table)) #'string< :key (lambda (check) (getf check :name))))
         (constraints (mapcar (lambda (index) (catalog-table-constraint-sql index table))
                              (sort (remove-if-not #'pg-index-constraint-owned-p (table-indexes table database))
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

(defun catalog-standalone-index-definition-sql (index table)
  (format nil "CREATE ~aINDEX IF NOT EXISTS ~a ON ~a (~{~a~^, ~})~a~@[ WHERE ~a~]"
          (if (pg-index-unique-p index) "UNIQUE " "")
          (catalog-sql-quote-ident (pg-index-name index))
          (catalog-sql-quote-ident (pg-class-name table))
          (mapcar (lambda (key)
                    (if (integerp key)
                        (catalog-sql-quote-ident
                         (pg-column-name (aref (pg-class-columns table) (1- key))))
                        (format nil "(~a)" (catalog-canonical-expression-sql key table))))
                  (index-key-specifications index))
          (if (and (pg-index-unique-p index)
                   (pg-index-nulls-not-distinct-p index))
              " NULLS NOT DISTINCT" "")
          (when (pg-index-predicate index)
            (catalog-canonical-expression-sql (pg-index-predicate index) table))))

(defun catalog-sequence-definition-sql (sequence)
  (format nil "CREATE SEQUENCE IF NOT EXISTS ~a INCREMENT BY ~d MINVALUE ~d MAXVALUE ~d START WITH ~d"
          (catalog-sql-quote-ident (pg-sequence-name sequence))
          (pg-sequence-increment sequence)
          (pg-sequence-min-value sequence)
          (pg-sequence-max-value sequence)
          (pg-sequence-start-value sequence)))

(defun catalog-sequence-state-data (sequence)
  (list :name (pg-sequence-name sequence)
        :oid (pg-sequence-oid sequence)
        :start (pg-sequence-start-value sequence)
        :increment (pg-sequence-increment sequence)
        :min (pg-sequence-min-value sequence)
        :max (pg-sequence-max-value sequence)
        :last (pg-sequence-last-value sequence)
        :called (pg-sequence-called-p sequence)))

(defun catalog-sequence-bootstrap-entry (sequence)
  (list :definition (catalog-sequence-definition-sql sequence)
        :state (catalog-sequence-state-data sequence)))

(defun catalog-sequence-bootstrap-snapshot (db)
  "Copy sequence definitions and state while the caller holds *WRITE-LOCK*."
  (sort (loop for sequence being the hash-values of (database-sequences db)
              collect (catalog-sequence-bootstrap-entry sequence))
        #'string< :key (lambda (entry) (getf (getf entry :state) :name))))

(defun catalog-replication-bootstrap-data (db &optional snapshot)
  "Return supported schema and sequence state for the imported base snapshot.

Only table columns backed by the implemented int4/int8/varchar types, btree
indexes, and integer sequences are serialized, matching catalog SQL helpers and
the feature boundary in pg_dump.c's schema/data phases. Standalone index entries
carry their owning table, as pg_index.indrelid does in PostgreSQL's catalog."
  (let ((tables (sort (loop for table being the hash-values of
                                                            (database-tables db)
                            unless (pg-class-view-definition table)
                              collect table)
                      #'string< :key #'pg-class-name))
        (sequences
          (if (and snapshot
                   (snapshot-sequence-state-captured-p snapshot)
                   (= (snapshot-sequence-database-oid snapshot)
                      (database-oid db)))
              (snapshot-sequence-states snapshot)
              (catalog-sequence-bootstrap-snapshot db))))
    (list :database-oid (database-oid db)
          :tables
          (mapcar (lambda (table)
                    (list :name (pg-class-name table)
                          :sql (concatenate
                                'string "CREATE TABLE IF NOT EXISTS "
                                (subseq (catalog-table-definition-sql table db)
                                        (length "CREATE TABLE ")))))
                  tables)
          :indexes
          (loop for table in tables
                append (loop for index in (sort (table-indexes table db)
                                                #'string<
                                                :key #'pg-index-name)
                             when (and (pg-index-logical-visible-p index)
                                       (not (pg-index-constraint-owned-p index)))
                               collect
                             ;; pg_index.indrelid records index ownership;
                             ;; preserve that relation before schema filtering.
                               (list :table-name (pg-class-name table)
                                     :name (pg-index-name index)
                                     :sql
                                     (catalog-standalone-index-definition-sql
                                      index table))))
          :sequences sequences)))

(defun publication-definition-data (publication db)
  (list :database-oid (database-oid db)
        :name (pg-publication-name publication)
        :all-tables (pg-publication-all-tables-p publication)
        :generation (pg-publication-generation publication)
        :publish-actions (copy-list (pg-publication-publish-actions publication))
        :tables (if (pg-publication-all-tables-p publication)
                    (mapcar (lambda (name)
                              (list :name name
                                    :table-oid
                                    (pg-class-oid (gethash name
                                                           (database-tables db)))
                                    :filter nil))
                            (publication-selected-table-names publication db))
                    (copy-tree (pg-publication-tables publication)))
        :sequences
        (loop for name in (publication-sequence-names publication db)
              for sequence = (gethash name (database-sequences db))
              when sequence
                collect (list :name name
                              :oid (pg-sequence-oid sequence)
                              :start (pg-sequence-start-value sequence)
                              :increment (pg-sequence-increment sequence)
                              :last (pg-sequence-last-value sequence)
                              :called (pg-sequence-called-p sequence)))))

(defun catalog-readable-data-string (data)
  (with-output-to-string (stream)
    (with-standard-io-syntax
      (let ((*print-readably* t) (*print-pretty* nil))
        (prin1 data stream)))))
