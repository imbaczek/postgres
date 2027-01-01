;;;; Column definitions, constraints, partitions and table operations.

(in-package #:pg)

(defun normalize-create-table-constraints (constraints)
  "Merge equivalent index keys, taking names in declaration order."
  (let* ((primary (find :primary constraints :key (lambda (c) (getf c :kind))))
         (keys (make-hash-table :test #'equal))
         (result (when primary (list primary))))
    (when primary
      (setf (gethash (list (getf primary :columns) (getf primary :include) nil) keys) primary))
    (dolist (constraint constraints)
      (cond
        ((eq constraint primary))
        ((eq (getf constraint :kind) :unique)
         (let* ((signature (list (getf constraint :columns) (getf constraint :include)
                                 (getf constraint :nulls-not-distinct)))
                (prior (gethash signature keys)))
           (if prior
               (unless (getf prior :name)
                 (setf (getf prior :name) (getf constraint :name)))
               (progn
                 (setf (gethash signature keys) constraint)
                 (push constraint result)))))
        (t (push constraint result))))
    (nreverse result)))

(defun autovacuum-table-option-key (name)
  (or (find name +autovacuum-table-option-keys+
            :key (lambda (key) (string-downcase (symbol-name key))) :test #'string=)
      (ereport "22023" "unrecognized table parameter ~s" name)))

(defun parse-autovacuum-numeric-option-text (p name)
  "Collect signed numeric tokens or a quoted value for reloption conversion."
  (let ((sign (cond ((match-op p "-") "-") ((match-op p "+") "+"))))
    (unless (or (member (pkind p) '(:integer :numeric))
                (and (null sign) (eq (pkind p) :string)))
      (ereport "22023" "invalid numeric value for table parameter ~s" name))
    (let ((text (prog1 (princ-to-string (pval p)) (pnext p))))
      (if sign (concatenate 'string sign text) text))))

(defun parse-autovacuum-integer-option (p name)
  "Use PostgreSQL's base-zero parsing and rounding, with no unit suffix."
  (let ((text (parse-autovacuum-numeric-option-text p name)))
    (handler-case
        (multiple-value-bind (number suffix) (port-numeric-prefix text)
          (when (zerop (length suffix)) (return-from parse-autovacuum-integer-option (round number))))
      (error () nil))
    (ereport "22023" "invalid integer value for table parameter ~s" name)))

(defun parse-autovacuum-table-option-value (p name key)
  (case key
    (:autovacuum_enabled
     (let ((text (if (eq (pkind p) :ident)
                     (prog1 (pval p) (pnext p))
                     (parse-autovacuum-numeric-option-text p name))))
       (handler-case (sql-cast-boolean-input text :trim-whitespace nil)
         (pg-error () (ereport "22023" "invalid Boolean value for table parameter ~s" name)))))
    ((:autovacuum_analyze_scale_factor :autovacuum_vacuum_scale_factor :autovacuum_vacuum_insert_scale_factor)
     (let* ((text (parse-autovacuum-numeric-option-text p name))
            (value (handler-case (sql-float-input text :float8)
                     (pg-error ()
                       (ereport "22023" "invalid scale factor for table parameter ~s" name)))))
       (unless (valid-autovacuum-option-value-p key value)
         (ereport "22023" "table parameter ~s must be between 0 and 100" name))
       value))
    (otherwise
     (let ((value (parse-autovacuum-integer-option p name)))
       (unless (valid-autovacuum-option-value-p key value)
         (ereport "22023" "table parameter ~s is out of range" name))
       value))))

(defun parse-autovacuum-table-options (p &key alter-p reset-p)
  "Return typed options or RESET keys. For ALTER SET also return a heap-only
option addressed to TOAST. ATExecSetRelOptions validates it only when the
table actually has TOAST storage. Never put it in the stored options."
  (with-parens (p)
    (let ((options nil) (keys nil) (invalid-toast nil))
      (loop
        (let* ((first-name (pident p))
               (namespace (when (match-punct p #\.) first-name))
               (name (if namespace (pident p) first-name))
               (value-key (autovacuum-table-option-key name))
               (key (cond ((null namespace) value-key)
                          ((string= namespace "toast") (cdr (assoc value-key +toast-autovacuum-option-keys+)))
                          (t (ereport "22023" "unrecognized table parameter ~a.~a" namespace name)))))
          (cond
            ((null key)
             (unless alter-p (ereport "22023" "unrecognized table parameter toast.~a" name))
             (unless reset-p
               (setf invalid-toast (or invalid-toast name))
               (when (match-op p "=")
                 (if (eq (pkind p) :ident) (pnext p)
                     (parse-autovacuum-numeric-option-text p name)))))
            (reset-p (pushnew key keys))
            (t
             (when (member key keys)
               (ereport "22023" "table parameter ~s specified more than once" name))
             (push key keys)
             (setf (getf options key)
                   (cond ((match-op p "=") (parse-autovacuum-table-option-value p name value-key))
                         ((eq value-key :autovacuum_enabled) t)
                         (t (ereport "22023" "missing value for table parameter ~s" name)))))))
        (unless (match-punct p #\,)
          (return (values (if reset-p keys options) invalid-toast)))))))

(defun merge-not-null-constraint-name (prior name)
  (when (and prior name (not (equal prior name)))
    (ereport "42601" "conflicting not-null constraint names ~s and ~s" prior name))
  (or prior name))

(defun normalize-table-not-null-constraints (table columns constraints)
  "Merge table-level NOT NULL declarations into their column definitions."
  (loop for constraint in constraints
        if (eq (getf constraint :kind) :not-null)
          do (let* ((name (getf constraint :column))
                    (column (find name columns :key (lambda (item) (getf item :name)) :test #'equal))
                    (constraint-name (getf constraint :name)))
               (unless column
                 (ereport "42703" "column ~s of relation ~s does not exist" name table))
               (setf (getf column :notnull) t
                     (getf column :notnull-name)
                     (merge-not-null-constraint-name (getf column :notnull-name) constraint-name)))
        else collect constraint))

(defun parse-range-column (p)
  (expect-kw p "by")
  (unless (match-kw p "range")
    (ereport "0A000" "only RANGE partitioning is supported"))
  (with-parens (p)
    (unless (eq (pkind p) :ident)
      (ereport "0A000" "partition expression keys are not supported"))
    (prog1 (pident p)
      (unless (punct-p p #\))
        (ereport "0A000" "RANGE partitioning requires a single column")))))

(defun parse-range-endpoint (p)
  (with-parens (p)
    (prog1 (cond ((match-kw p "minvalue") :minvalue)
                 ((match-kw p "maxvalue") :maxvalue)
                 (t (parse-expr p)))
      (when (punct-p p #\,)
        (ereport "0A000" "RANGE partition bounds require one value")))))

(defun parse-partition-bound (p)
  (when (kw-p p "default")
    (ereport "0A000" "DEFAULT partitions are not supported"))
  (expect-kw p "for")
  (expect-kw p "values")
  (unless (match-kw p "from")
    (ereport "0A000" "only RANGE partition bounds are supported"))
  (let ((lower (parse-range-endpoint p)))
    (expect-kw p "to")
    (list lower (parse-range-endpoint p))))

(defun parse-create-partition (p target if-not-exists)
  (expect-kw p "of")
  (let* ((parent (parse-public-ddl-relation p))
         (bound (parse-partition-bound p)))
    (when (kw-p p "partition")
      (ereport "0A000" "subpartitioning is not supported"))
    (list :type :create-table :name (first target) :schema (second target)
          :if-not-exists if-not-exists :partition-of parent :partition-bound bound
          :autovacuum-options (when (match-kw p "with") (parse-autovacuum-table-options p)))))

(defun parse-create-table (p)
  (let* ((if-not-exists (match-if-not-exists p))
         (target (multiple-value-list (parse-public-ddl-relation-name p)))
         (name (first target))
         (columns '())
         (constraints '()))
    (when (match-kw p "partition")
      (return-from parse-create-table (parse-create-partition p target if-not-exists)))
    (with-parens (p)
      (loop
        (if (or (kw-p p "primary") (kw-p p "unique") (kw-p p "constraint") (kw-p p "check")
                (kw-p p "foreign") (kw-p p "not"))
            (push (parse-table-constraint p) constraints)
            (multiple-value-bind (column keys) (parse-column-def p)
              (push column columns)
              (dolist (key keys) (push key constraints))))
        (unless (match-punct p #\,)
          (return))))
    (setf columns (nreverse columns))
    (let ((result (list :type :create-table
                        :name name
                        :if-not-exists if-not-exists
                        :columns columns
                        :constraints (normalize-create-table-constraints
                                      (normalize-table-not-null-constraints name columns (nreverse constraints))))))
      (when (second target) (setf (getf result :schema) (second target)))
      (when (match-kw p "partition")
        (setf (getf result :partition-key) (parse-range-column p)))
      (when (match-kw p "with")
        (setf (getf result :autovacuum-options) (parse-autovacuum-table-options p)))
      result)))

(defun parser-expression-sql (p start)
  "Render a consumed token span without retaining the original statement."
  (format nil "~{~a~^ ~}"
          (loop for i from start below (sql-parser-pos p) for token = (svref (sql-parser-tokens p) i)
                collect (case (token-kind token)
                          (:ident (if (token-quoted-p token)
                                      (catalog-sql-quote-ident (token-value token))
                                      (token-value token)))
                          (:string (catalog-sql-literal (token-value token)))
                          (:integer (format nil "~d" (token-value token)))
                          (:bit-string (concatenate 'string (subseq (token-value token) 0 1)
                                                    (catalog-sql-literal (subseq (token-value token) 1))))
                          (otherwise (token-value token))))))

(defun parse-stored-expression (p &optional column-default-p)
  (let* ((start (sql-parser-pos p))
         (*column-default-start* (and column-default-p start))
         ;; CREATE column DEFAULT uses gram.y's b_expr. A following NOT NULL
         ;; belongs to the column, while parentheses admit a full a_expr.
         (expression (if column-default-p (parse-comparison p t) (parse-expr p))))
    (values expression (parser-expression-sql p start))))

(defun parse-check-body (p &optional name)
  (multiple-value-bind (expression sql) (with-parens (p) (parse-stored-expression p))
    (list :kind :check :name name :expression expression :sql sql)))

(defun parse-foreign-key-action (p)
  (cond ((match-kw p "cascade") :cascade)
        ((match-kw p "restrict") :restrict)
        ((match-kw p "no") (expect-kw p "action") :no-action)
        ((match-kw p "set")
         (cond ((match-kw p "null") :set-null)
               ((match-kw p "default") :set-default)
               (t (syntax-error p))))
        (t (syntax-error p))))

(defun parse-foreign-key-reference (p name columns)
  "Parse the common clause after REFERENCES in column and table constraints."
  (let* ((table (parse-public-ddl-relation p))
         (target-columns (when (punct-p p #\()
                           (with-parens (p) (parse-ident-list p))))
         (options nil))
    (flet ((record (key value)
             (when (get-properties options (list key))
               (syntax-error p "repeated foreign key option"))
             (setf options (list* key value options))))
      (loop
        (cond
          ((match-kw p "match")
           (record :match-type
                   (cond ((match-kw p "simple") :simple)
                         ((match-kw p "full") :full)
                         ((match-kw p "partial") :partial)
                         (t (syntax-error p)))))
          ((match-kw p "on")
           (let ((key (cond ((match-kw p "update") :update-action)
                            ((match-kw p "delete") :delete-action)
                            (t (syntax-error p)))))
             (record key (parse-foreign-key-action p))))
          ((match-kw p "deferrable") (record :deferrable t))
          ((let ((start (sql-parser-pos p)))
             (when (match-kw p "not")
               (or (match-kw p "deferrable")
                   (progn (setf (sql-parser-pos p) start) nil))))
           (record :deferrable nil))
          ((match-kw p "initially")
           (record :initially-deferred
                   (cond ((match-kw p "deferred") t)
                         ((match-kw p "immediate") nil)
                         (t (syntax-error p)))))
          (t (return)))))
    (when (getf options :initially-deferred)
      (when (and (get-properties options '(:deferrable)) (not (getf options :deferrable)))
        (syntax-error p "INITIALLY DEFERRED constraint must be DEFERRABLE"))
      (setf (getf options :deferrable) t))
    (list* :kind :foreign-key :name name :columns columns
           :referenced-table table :referenced-columns target-columns options)))

(defun parse-column-def (p)
  (let* ((name (pident p)) (type nil) (typmod -1))
    (multiple-value-setq (type typmod) (parse-type p))
    (when (match-punct p #\[)
      (unless (heap-varlena-array-element-type (sql-array-type type))
        (ereport "0A000" "array storage for type ~a is not supported" type))
      (expect-punct p #\])
      (loop while (match-punct p #\[) do (expect-punct p #\]))
      (setf type (sql-array-type type)))
    (let ((notnull nil) (notnull-name nil) (primary nil)
                        (default-expression nil) (default-sql nil) (checks nil) (constraint-name nil)
                        (keys nil) (collation nil))
      (loop
        (cond
          ((match-kw p "collate")
           (when constraint-name (syntax-error p))
           (when collation (ereport "42601" "multiple COLLATE clauses not allowed"))
           (setf collation (multiple-value-list (parse-optionally-qualified-name p))))
          ((match-kw p "constraint")
           (when constraint-name (syntax-error p))
           (setf constraint-name (pident p)))
          ((match-kw p "not")
           (expect-kw p "null")
           (setf notnull t notnull-name (merge-not-null-constraint-name notnull-name constraint-name) constraint-name nil))
          ((match-kw p "null") (setf constraint-name nil))
          ((match-kw p "primary")
           (expect-kw p "key")
           (when primary (ereport "42P16" "multiple primary keys for one column are not allowed"))
           (push (list :kind :primary :name constraint-name :columns (list name)) keys)
           (setf primary t notnull t constraint-name nil))
          ((match-kw p "unique")
           (push (list :kind :unique :name constraint-name :columns (list name)
                       :nulls-not-distinct (parse-unique-null-treatment p))
                 keys)
           (setf constraint-name nil))
          ((match-kw p "default")
           (when default-expression (ereport "42601" "multiple default values specified"))
           (multiple-value-setq (default-expression default-sql) (parse-stored-expression p t))
           (setf constraint-name nil))
          ((match-kw p "check")
           (push (parse-check-body p constraint-name) checks)
           (setf constraint-name nil))
          ((match-kw p "references")
           (push (parse-foreign-key-reference p constraint-name (list name)) keys)
           (setf constraint-name nil))
          (t (when constraint-name (syntax-error p)) (return))))
      (values
       (list* :name name :type type :typmod typmod :notnull notnull :notnull-name notnull-name
              :default-expression default-expression :default-sql default-sql
              :checks (nreverse checks) (when collation (list :collation collation)))
       (nreverse keys)))))

(defun parse-unique-null-treatment (p)
  "Parse optional NULLS [NOT] DISTINCT; return value and whether specified."
  (if (match-kw p "nulls")
      (let ((not-distinct (match-kw p "not")))
        (expect-kw p "distinct")
        (values not-distinct t))
      (values nil nil)))

(defun parse-index-include (p ast)
  "Read optional non-key columns after an index or constraint key list."
  (when (match-kw p "include")
    (setf (getf ast :include)
          (with-parens (p)
            (loop do (when (punct-p p #\()
                       (ereport "0A000" "expressions are not supported in included columns"))
                  collect (pident p)
                  while (match-punct p #\,)))))
  ast)

(defun parse-table-constraint (p)
  (let ((cname nil))
    (when (match-kw p "constraint")
      (setf cname (pident p)))
    (cond
      ((match-kw p "check") (parse-check-body p cname))
      ((match-kw p "not")
       (expect-kw p "null")
       (list :kind :not-null :name cname :column (pident p)))
      ((match-kw p "foreign")
       (expect-kw p "key")
       (let ((columns (with-parens (p) (parse-ident-list p))))
         (expect-kw p "references")
         (parse-foreign-key-reference p cname columns)))
      ((match-kw p "primary")
       (expect-kw p "key")
       (parse-index-include p (list :kind :primary :name cname
                                    :columns (with-parens (p) (parse-ident-list p)))))
      ((match-kw p "unique")
       (let ((nulls-not-distinct (parse-unique-null-treatment p)))
         (parse-index-include p (list :kind :unique :name cname
                                      :columns (with-parens (p) (parse-ident-list p))
                                      :nulls-not-distinct nulls-not-distinct))))
      (t
       (ereport "0A000" "unsupported table constraint")))))

(defun parse-alter-table (p)
  (let* ((if-exists (match-if-exists p))
         (only-p (match-kw p "only"))
         (table (parse-public-ddl-relation p)))
    (when (match-kw p "owner")
      (expect-kw p "to")
      (return-from parse-alter-table
        (list :type :alter-table :table table :if-exists if-exists
              :action :owner :owner (parse-sql-role-specifier p))))
    (when only-p (ereport "0A000" "ALTER TABLE ONLY is supported for OWNER TO"))
    (let ((actions (list (parse-alter-table-action p))))
      (loop while (match-punct p #\,)
            do (push (parse-alter-table-action p) actions))
      (when (and (cdr actions)
                 (some (lambda (item) (member (getf item :action)
                                              '(:attach-partition :detach-partition :rename-table)))
                       actions))
        (syntax-error p))
      (if (cdr actions)
          (list :type :alter-table :table table :if-exists if-exists
                :actions (nreverse actions))
          (append (list :type :alter-table :table table :if-exists if-exists)
                  (first actions))))))

(defun parse-alter-column-type (p column)
  (multiple-value-bind (type typmod) (parse-type p)
    (list :action :alter-column-type :column column :target-type type :target-typmod typmod
          :using (when (match-kw p "using") (parse-expr p)))))

(defun parse-alter-column-action (p)
  (match-kw p "column")
  (let ((column (pident p)))
    (cond ((match-kw p "type") (parse-alter-column-type p column))
          ((match-kw p "set")
           (cond
             ((match-kw p "data")
              (expect-kw p "type")
              (parse-alter-column-type p column))
             ((match-kw p "storage")
              (list :action :set-storage :column column :storage (pident p)))
             ((match-kw p "not")
              (expect-kw p "null")
              (list :action :set-not-null :column column))
             (t
              (expect-kw p "default")
              (multiple-value-bind (expression sql) (parse-stored-expression p)
                (list :action :set-default :column column :expression expression :sql sql)))))
          ((match-kw p "drop")
           (if (match-kw p "not")
               (progn (expect-kw p "null") (list :action :drop-not-null :column column))
               (progn (expect-kw p "default") (list :action :drop-default :column column))))
          (t (syntax-error p)))))

(defun parse-partition-action (p attach-p)
  (expect-kw p "partition")
  (let ((child (parse-public-ddl-relation p)))
    (cond (attach-p
           (list :action :attach-partition :partition child :partition-bound (parse-partition-bound p)))
          ((or (kw-p p "concurrently") (kw-p p "finalize"))
           (ereport "0A000" "only blocking DETACH PARTITION is supported"))
          (t (list :action :detach-partition :partition child)))))

(defun parse-alter-table-action (p)
  (cond
    ((match-kw p "set")
     (multiple-value-bind (options invalid-toast) (parse-autovacuum-table-options p :alter-p t)
       (list* :action :set-autovacuum-options :autovacuum-options options
              (when invalid-toast (list :invalid-toast-option invalid-toast)))))
    ((match-kw p "reset")
     (list :action :reset-autovacuum-options
           :autovacuum-options (parse-autovacuum-table-options p :alter-p t :reset-p t)))
    ((match-kw p "alter") (parse-alter-column-action p))
    ((match-kw p "attach") (parse-partition-action p t))
    ((match-kw p "detach") (parse-partition-action p nil))
    ((match-kw p "validate")
     (expect-kw p "constraint")
     (list :action :validate-constraint :constraint-name (pident p)))
    ((match-kw p "rename")
     (when (match-kw p "to")
       (return-from parse-alter-table-action (list :action :rename-table :new-name (pident p))))
     (let ((constraint-p (match-kw p "constraint")))
       (unless constraint-p (match-kw p "column"))
       (let ((name (pident p)))
         (expect-kw p "to")
         (if constraint-p
             (list :action :rename-constraint :constraint-name name :new-name (pident p))
             (list :action :rename-column :column name :new-name (pident p))))))
    ((match-kw p "drop")
     (let ((constraint-p (match-kw p "constraint")))
       (unless constraint-p (match-kw p "column"))
       (let ((if-exists (match-if-exists p))
             (name (pident p))
             (cascade-p (parse-cascade-or-restrict p)))
         (if constraint-p
             (progn
               (when cascade-p (ereport "0A000" "DROP CONSTRAINT CASCADE is not supported"))
               (list :action :drop-constraint :constraint-name name :constraint-if-exists if-exists))
             (list :action :drop-column :column name :column-if-exists if-exists
                   :cascade cascade-p)))))
    ((match-kw p "add")
     (let ((cname nil))
       (when (match-kw p "constraint")
         (setf cname (pident p)))
       (cond
         ((match-kw p "not")
          (expect-kw p "null")
          (list :action :set-not-null :column (pident p) :constraint-name cname))
         ((match-kw p "foreign")
          (expect-kw p "key")
          (let ((columns (with-parens (p) (parse-ident-list p))))
            (expect-kw p "references")
            (let ((constraint (parse-foreign-key-reference p cname columns)))
              (when (match-kw p "not")
                (expect-kw p "valid")
                (setf (getf constraint :not-valid) t))
              (list :action :add-foreign-key :foreign-key constraint))))
         ((match-kw p "check")
          (let ((check (parse-check-body p cname)))
            (when (match-kw p "not") (expect-kw p "valid") (setf (getf check :not-valid) t))
            (list :action :add-check :check check)))
         ((match-kw p "primary")
          (expect-kw p "key")
          (if (match-kw p "using")
              (progn
                (expect-kw p "index")
                (list :action :add-primary-key
                      :using-index (parse-mutation-relation-identifier p)
                      :constraint-name cname))
              (parse-index-include p (list :action :add-primary-key
                                           :columns (with-parens (p) (parse-ident-list p))
                                           :constraint-name cname))))
         ((match-kw p "unique")
          (multiple-value-bind (nulls-not-distinct null-treatment-specified)
              (parse-unique-null-treatment p)
            (when (and null-treatment-specified (kw-p p "using"))
              (syntax-error p))
            (if (match-kw p "using")
                (progn
                  (expect-kw p "index")
                  (list :action :add-unique
                        :using-index (parse-mutation-relation-identifier p)
                        :constraint-name cname
                        :nulls-not-distinct nulls-not-distinct))
                (parse-index-include p (list :action :add-unique
                                             :columns (with-parens (p) (parse-ident-list p))
                                             :constraint-name cname
                                             :nulls-not-distinct nulls-not-distinct)))))
         (cname
          (ereport "0A000" "unsupported ALTER TABLE constraint"))
         (t
          (match-kw p "column")
          (let ((if-not-exists (match-if-not-exists p)))
            (multiple-value-bind (column keys) (parse-column-def p)
              (list :action :add-column :column-definition column
                    :column-keys keys :column-if-not-exists if-not-exists)))))))
    (t
     (ereport "0A000" "unsupported ALTER TABLE action"))))
