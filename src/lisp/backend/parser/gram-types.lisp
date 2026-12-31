;;;; Parse storage types, casts, array bounds and modifiers.

(in-package #:pg)

(defun named-row-syntax-p (type)
  (and (consp type) (eq (first type) :named-row)))

(defun parse-array-type-bounds (p)
  "Consume SQL array suffixes. Declared bounds do not change the type identity."
  (cond
    ((match-kw p "array")
     (when (match-punct p #\[)
       (parse-integer-literal p)
       (expect-punct p #\]))
     t)
    ((punct-p p #\[)
     (loop while (match-punct p #\[)
           do (unless (punct-p p #\]) (parse-integer-literal p))
              (expect-punct p #\]))
     t)))

(defun parse-array-type-suffix (p type)
  "Apply array suffixes to a type with an admitted array representation."
  (if (parse-array-type-bounds p)
      (or (sql-array-type type)
          (ereport "0A000" "arrays of this type are not supported"))
      type))

(defstruct drop-argument-type-issue
  "An unresolved DROP signature input whose diagnostic depends on lookup order."
  kind
  name
  sqlstate
  message)

(defun parse-float-type (p)
  "Resolve SQL FLOAT precision to float4 or float8 as gram.y does."
  (if (match-punct p #\()
      (with-parens (p :opening-consumed t)
        (let ((precision (parse-integer-literal p)))
          (unless (<= 1 precision 53)
            (ereport "22023" "precision for type float must be at least 1 bit and less than 54 bits"))
          (if (<= precision 24) :float4 :float8)))
      :float8))

(defun parse-temporal-type (p with-zone with-zone-type without-zone-type
                            &optional reject-negative-message)
  "Resolve TIME or TIMESTAMP precision and optional WITH/WITHOUT TIME ZONE."
  (let ((typmod (if (match-punct p #\()
                    (with-parens (p :opening-consumed t)
                      (let ((precision (parse-integer-literal p)))
                        (when (and reject-negative-message (minusp precision))
                          (ereport "22023" "~a" reject-negative-message))
                        (min precision 6)))
                    -1)))
    (cond ((match-kw p "with") (expect-kw p "time") (expect-kw p "zone") (setf with-zone t))
          ((match-kw p "without") (expect-kw p "time") (expect-kw p "zone") (setf with-zone nil)))
    (values (if with-zone with-zone-type without-zone-type) typmod)))

(defun parse-time-type (p &optional with-zone)
  "Resolve TIME precision and its explicit time zone clause."
  (parse-temporal-type p with-zone :timetz :time "time precision must not be negative"))

(defun parse-timestamp-type (p &optional with-zone)
  "Resolve TIMESTAMP precision and optional WITH/WITHOUT TIME ZONE."
  (parse-temporal-type p with-zone :timestamptz :timestamp))

(defun parse-interval-typmod (p)
  "Parse SQL interval field ranges and fractional second precision."
  (labels ((precision ()
             (with-parens (p)
               (let ((value (parse-signed-integer-literal p)))
                 (when (minusp value) (ereport "22023" "interval precision must not be negative"))
                 (min value 6))))
           (field ()
             (cond ((match-kw p "year") :year) ((match-kw p "month") :month)
                   ((match-kw p "day") :day) ((match-kw p "hour") :hour)
                   ((match-kw p "minute") :minute) ((match-kw p "second") :second))))
    (when (punct-p p #\()
      (return-from parse-interval-typmod (sql-interval-typmod #x7fff (precision))))
    (let ((start (field)))
      (unless start (return-from parse-interval-typmod -1))
      (let* ((end (and (match-kw p "to")
                       (or (field) (syntax-error p "expected interval field"))))
             (range (sql-interval-range-mask start end))
             (fraction (if (and (eq (or end start) :second) (punct-p p #\())
                           (precision) #xffff)))
        (unless range (syntax-error p "invalid interval field range"))
        (sql-interval-typmod range fraction)))))

(defparameter +sql-simple-storage-type-names+
  '(("bool" . :bool) ("uuid" . :uuid) ("int2" . :int2) ("date" . :date)
    ("int4" . :int4) ("int8" . :int8) ("float4" . :float4) ("float8" . :float8)
    ("text" . :text) ("name" . :name) ("bytea" . :bytea) ("inet" . :inet)
    ("oid" . :oid) ("xid" . :xid) ("xid8" . :xid8) ("oid8" . :oid8)
    ("pg_lsn" . :pg-lsn) ("regcollation" . :regcollation)
    ("json" . :json) ("jsonb" . :jsonb)))

(defparameter +sql-simple-storage-type-aliases+
  '(("boolean" . :bool) ("smallint" . :int2) ("int" . :int4) ("integer" . :int4)
    ("bigint" . :int8) ("real" . :float4)))

(defparameter +sql-simple-expression-only-type-names+
  '(("record" . :record) ("aclitem" . :aclitem) ("cstring" . :cstring)
    ("regtype" . :regtype) ("regclass" . :regclass) ("regnamespace" . :regnamespace)
    ("regproc" . :regproc) ("regprocedure" . :regprocedure) ("regoperator" . :regoperator)
    ("int2vector" . :int2vector) ("oidvector" . :oidvector)))

(defun lookup-sql-simple-type (name &key allow-aliases-p expression-p)
  (or (cdr (assoc name +sql-simple-storage-type-names+ :test #'string=))
      (and allow-aliases-p
           (cdr (assoc name +sql-simple-storage-type-aliases+ :test #'string=)))
      (and expression-p
           (cdr (assoc name +sql-simple-expression-only-type-names+ :test #'string=)))))

(defun parse-type (p)
  "Parse a scalar storage type and its modifier.
Qualified names use catalog cast syntax, with admission checked against the heap layout."
  (let ((next (pcur p 1)))
    (when (and (eq (pkind p) :ident) next (eq (token-kind next) :punct)
               (string= (token-value next) "."))
      (multiple-value-bind (type typmod) (parse-scalar-cast-type p)
        (unless (or (heap-varlena-type-p type)
                    (column-fixed-size (make-pg-column :type type)))
          (ereport "0A000" "unsupported storage type \"~a\"" (sql-type-display-name type)))
        (return-from parse-type (values type typmod)))))
  (when (token-quoted-p (pcur p))
    (let* ((name (pident p))
           (simple (lookup-sql-simple-type name)))
      (return-from parse-type
        (cond (simple (values simple -1))
              ((string= name "interval") (values :interval (parse-interval-generic-typmod p)))
              ((string= name "numeric") (values :numeric (parse-numeric-typmod p)))
              ((string= name "varchar") (values :varchar (parse-varchar-typmod p)))
              ((string= name "varbit") (values :varbit (parse-bit-typmod p -1)))
              ((string= name "bit") (values :bit (parse-bit-typmod p -1)))
              (t (ereport "0A000" "unsupported storage type \"~a\"" name))))))
  (let* ((kw (when (eq (pkind p) :ident) (pval p)))
         (simple (and kw (lookup-sql-simple-type kw :allow-aliases-p t))))
    (cond
      (simple (pnext p) (values simple -1))
      ((match-kw p "interval") (values :interval (parse-interval-typmod p)))
      ((match-kw p "time") (parse-time-type p))
      ((match-kw p "timetz") (parse-time-type p t))
      ((match-kw p "timestamp") (parse-timestamp-type p))
      ((match-kw p "timestamptz") (parse-timestamp-type p t))
      ((match-kw p "float") (values (parse-float-type p) -1))
      ((and (match-kw p "double") (progn (expect-kw p "precision") t))
       (values :float8 -1))
      ((or (match-kw p "numeric") (match-kw p "decimal"))
       (values :numeric (parse-numeric-typmod p)))
      ((match-kw p "varchar") (values :varchar (parse-varchar-typmod p)))
      ((match-kw p "varbit") (values :varbit (parse-bit-typmod p -1)))
      ((match-kw p "bit")
       (if (match-kw p "varying")
           (values :varbit (parse-bit-typmod p -1))
           (values :bit (parse-bit-typmod p 1))))
      ((match-kw p "character")
       (expect-kw p "varying")
       (values :varchar (parse-varchar-typmod p)))
      ((match-kw p "serial")
       (ereport "0A000" "type serial is not supported"))
      (t
       (ereport "0A000" "unsupported type \"~a\"" (pval p))))))

(defun parse-varchar-typmod (p)
  (if (match-punct p #\()
      (sql-varchar-typmod
       (with-parens (p :opening-consumed t)
         (parse-integer-literal p)))
      -1))

(defun type-modifier-input-string (expression)
  "Match typenameTypeMod's constant/identifier validation before integer input."
  (cond
    ((eq (first expression) :numeric-literal) (second expression))
    ((and (eq (first expression) :const) (integerp (second expression)))
     (format nil "~d" (second expression)))
    ((and (eq (first expression) :const) (stringp (second expression)))
     (second expression))
    ((and (eq (first expression) :column) (= (length expression) 2))
     (second expression))
    (t (ereport "42601" "type modifiers must be simple constants or identifiers"))))

(defun parse-bit-typmod (p default)
  (if (match-punct p #\()
      (let* ((strings (mapcar #'type-modifier-input-string
                              (let ((*parse-type-modifiers-p* t))
                                (with-parens (p :opening-consumed t) (parse-expr-list p)))))
             (lengths (mapcar (lambda (text) (sql-cast-integer-input text :int4)) strings)))
        (unless (= (length lengths) 1) (ereport "22023" "invalid type modifier"))
        (sql-bit-validate-typmod (first lengths)))
      default))

(defun parse-numeric-typmod (p)
  "Parse and pack numeric precision and scale as in numerictypmodin."
  (if (match-punct p #\()
      (let* ((strings (mapcar #'type-modifier-input-string
                              (let ((*parse-type-modifiers-p* t))
                                (with-parens (p :opening-consumed t) (parse-expr-list p)))))
             (numbers (mapcar (lambda (text) (sql-cast-integer-input text :int4)) strings)))
        (unless (<= 1 (length numbers) 2)
          (ereport "22023" "invalid NUMERIC type modifier"))
        (sql-numeric-typmod (first numbers) (or (second numbers) 0)))
      -1))

(defun parse-interval-generic-typmod (p)
  "Parse the raw range and precision arguments of a qualified interval type."
  (unless (match-punct p #\() (return-from parse-interval-generic-typmod -1))
  (let* ((strings (mapcar #'type-modifier-input-string
                          (let ((*parse-type-modifiers-p* t))
                            (with-parens (p :opening-consumed t) (parse-expr-list p)))))
         (numbers (mapcar (lambda (text) (sql-cast-integer-input text :int4)) strings))
         (range (first numbers)) (precision (second numbers)))
    (unless (and (<= 1 (length numbers) 2)
                 (sql-interval-range-fields range))
      (ereport "22023" "invalid INTERVAL type modifier"))
    (when (and precision (minusp precision)) (ereport "22023" "interval precision must not be negative"))
    (if (and (= range 32767) (null precision)) -1
        (sql-interval-typmod range (if precision (min precision 6) #xffff)))))

(defun skip-type-database-qualifier (parser)
  "Validate a database-qualified type and leave its schema at the cursor."
  (flet ((dot-at-p (offset)
           (let ((token (pcur parser offset)))
             (and token (eq (token-kind token) :punct)
                  (string= (token-value token) ".")))))
    (when (and (eq (pkind parser) :ident) (dot-at-p 1) (dot-at-p 3))
      (let ((start (sql-parser-pos parser)))
        (sql-reg-routine-name (parse-reg-routine-name parser))
        (setf (sql-parser-pos parser) (+ start 2))))))

(defun parse-scalar-cast-type (p &optional named-row-p)
  "Resolve supported expression types independently of table storage aliases."
  (skip-type-database-qualifier p)
  (let* ((quoted (token-quoted-p (pcur p)))
         (name (pident p))
         (qualified (match-punct p #\.)))
    (when qualified
      (when (and named-row-p (not (string= name "pg_catalog")))
        (return-from parse-scalar-cast-type (values (list :named-row (pident p) name) -1)))
      (unless (string= name "pg_catalog")
        (unless (find name (sql-namespace-rows) :key (lambda (row) (aref row 1))
                                                :test #'string=)
          (ereport "3F000" "schema ~s does not exist" name))
        (ereport "42704" "type \"~a.~a\" does not exist" name (pval p)))
      (setf quoted (token-quoted-p (pcur p)) name (pident p)))
    (let ((simple (lookup-sql-simple-type name
                                          :allow-aliases-p (and (not quoted) (not qualified))
                                          :expression-p t)))
      (cond
        (simple (values simple -1))
        ((or (string= name "numeric")
             (and (not quoted) (not qualified) (string= name "decimal")))
         (values :numeric (parse-numeric-typmod p)))
        ((and (not quoted) (not qualified) (string= name "float"))
         (values (parse-float-type p) -1))
        ((and (not quoted) (not qualified) (string= name "double") (match-kw p "precision"))
         (values :float8 -1))
        ((string= name "interval")
         (values :interval (if (or quoted qualified)
                               (parse-interval-generic-typmod p)
                               (parse-interval-typmod p))))
        ((string= name "time") (parse-time-type p))
        ((string= name "timetz") (parse-time-type p t))
        ((string= name "timestamp") (parse-timestamp-type p))
        ((string= name "timestamptz") (parse-timestamp-type p t))
        ((or (string= name "varbit")
             (and (string= name "bit") (not quoted) (not qualified) (match-kw p "varying")))
         (values :varbit (parse-bit-typmod p -1)))
        ((string= name "bit")
         (values :bit (parse-bit-typmod p (if (or quoted qualified) -1 1))))
        ((and (string= name "char") (or quoted qualified)) (values :char -1))
        ((string= name "varchar") (values :varchar (parse-varchar-typmod p)))
        ((and (not quoted) (not qualified)
              (or (member name '("char" "character" "nchar") :test #'string=)
                  (and (string= name "national")
                       (or (match-kw p "char") (match-kw p "character")))))
         (let* ((varying (match-kw p "varying"))
                (typmod (parse-varchar-typmod p)))
           (if varying
               (values :varchar typmod)
               (ereport "0A000" "unsupported expression type \"~a\"" name))))
        ((and named-row-p (not qualified)) (values (list :named-row name nil) -1))
        (t (ereport "0A000" "unsupported expression type \"~a\"" name))))))

(defun parse-cast-type (p &optional named-row-p)
  (let ((start (when *statement-structural-tokens* (sql-parser-pos p))))
    (multiple-value-bind (type typmod) (parse-scalar-cast-type p named-row-p)
      (setf type (parse-array-type-suffix p type))
      (when start
        (loop for i from start below (sql-parser-pos p) for token = (svref (sql-parser-tokens p) i)
              when (member (token-kind token) '(:integer :numeric))
                do (push token *statement-structural-tokens*)))
      (values type typmod))))

(defun validate-unresolved-generic-type (parser start terminator-p)
  "Check generic type syntax before reporting an unresolved identity."
  (setf (sql-parser-pos parser) start)
  (match-kw parser "setof")
  (let ((parts (parse-reg-routine-name parser)))
    (when (punct-p parser #\()
      (with-parens (parser)
        (loop do (parse-expr parser)
              while (match-punct parser #\,))))
    (let ((array-p (parse-array-type-bounds parser)))
      (unless (funcall terminator-p parser) (syntax-error parser))
      (values parts array-p))))

(defun sql-regtype-input (text)
  "Resolve a numeric OID or the supported SQL type-name syntax."
  (cond
    ((string= text "-") 0)
    ((and (plusp (length text)) (every (lambda (c) (find c "0123456789")) text))
     (sql-oid-input text))
    (t
     (let* ((tokens (tokenize text))
            (p (make-sql-parser :tokens tokens))
            (start (progn (skip-type-database-qualifier p) (sql-parser-pos p)))
            (quoted (token-quoted-p (pcur p)))
            (name (when (eq (pkind p) :ident) (pident p)))
            (schema (when (and name (match-punct p #\.))
                      (prog1 name (setf name (pident p))))))
       (let* ((array-syntax (and name (parse-array-type-bounds p)))
              (oid (when (and name (at-eof-p p)
                              ;; The standard spellings in C's type grammar select pg_catalog.
                              (or schema quoted
                                  (not (member name '("int" "integer" "smallint" "bigint" "real"
                                                      "float" "double" "numeric" "decimal" "dec" "boolean"
                                                      "character" "char" "nchar" "national" "varchar"
                                                      "bit" "interval" "time" "timestamp")
                                               :test #'equal))))
                     (sql-visible-type-name-oid name schema array-syntax))))
         (if oid
             oid
             (progn
               (setf (sql-parser-pos p) start)
               (handler-case
                   (let ((type (parse-cast-type p)))
                     (unless (at-eof-p p) (syntax-error p "unexpected input after type name"))
                     (type-oid type))
                 (pg-error (condition)
                   (when (member (pg-error-sqlstate condition) '("0A000" "42704") :test #'string=)
                     (unless (at-eof-p p)
                       (validate-unresolved-generic-type p start #'at-eof-p))
                     (ereport "42704" "type ~s does not exist" text))
                   (error condition))))))))))

(defun read-routine-signature-type (parser)
  "Read one identity input after the caller validates database qualification."
  (let* ((start (sql-parser-pos parser))
         (name (when (eq (pkind parser) :ident) (pident parser))))
    (when (and (equal name "pg_catalog") (match-punct parser #\.))
      (setf name (pident parser)))
    (let ((pseudo (find name +sql-catalog-pseudotypes+ :key #'third :test #'equal)))
      (when (and pseudo (or (punct-p parser #\,) (punct-p parser #\))))
        (return-from read-routine-signature-type (first pseudo))))
    (setf (sql-parser-pos parser) start)
    (parse-cast-type parser)))

(defun parse-regprocedure-argument-type (parser)
  "Read a signature type and discard any input typmod."
  ;; Keep qualification errors outside the soft handling for unsupported types.
  (skip-type-database-qualifier parser)
  (let ((start (sql-parser-pos parser)))
    (handler-case (read-routine-signature-type parser)
      (pg-error (condition)
        (when (and (member (pg-error-sqlstate condition) '("0A000" "42704") :test #'string=)
                   (not (or (punct-p parser #\,) (punct-p parser #\)))))
          (validate-unresolved-generic-type
           parser start (lambda (p) (or (punct-p p #\,) (punct-p p #\))))))
        (if (string= (pg-error-sqlstate condition) "0A000")
            (ereport "42704" "~a" (pg-error-message condition))
            (error condition))))))

(defun parse-drop-signature-argument-type (parser)
  "Retain an unresolved DROP input type after validating its syntax."
  (let ((start (sql-parser-pos parser)))
    (handler-case (progn
                    (skip-type-database-qualifier parser)
                    (read-routine-signature-type parser))
      (pg-error (condition)
        (let ((state (pg-error-sqlstate condition)))
          (unless (member state '("42704" "3F000" "0A000" "42601" "22023") :test #'string=)
            (error condition))
          (multiple-value-bind (parts array-p)
              (validate-unresolved-generic-type
               parser start (lambda (p) (or (punct-p p #\,) (punct-p p #\)))))
            ;; Qualifier errors belong to type lookup, after any earlier missing input.
            (when (cddr parts)
              (handler-case (sql-reg-routine-name parts)
                (pg-error (qualification)
                  (return-from parse-drop-signature-argument-type
                    (make-drop-argument-type-issue
                     :kind :error :sqlstate (pg-error-sqlstate qualification)
                     :message (pg-error-message qualification))))))
            (cond ((string= state "3F000")
                   (make-drop-argument-type-issue :kind :schema :name (second (reverse parts))))
                  ((member state '("42704" "0A000") :test #'string=)
                   (make-drop-argument-type-issue
                    :kind :type :name (format nil "~{~a~^.~}~:[~;[]~]" parts array-p)))
                  ;; FLOAT precision is checked by the C grammar itself.
                  ((and (string= state "22023")
                        (not (equal parts '("float"))))
                   (make-drop-argument-type-issue
                    :kind :error :sqlstate state :message (pg-error-message condition)))
                  (t (error condition)))))))))

(defun validate-reg-signature-framing (parser text type)
  "Check signature framing before type parsing can raise a hard error."
  (let ((depth 0)
        (after-comma nil))
    (loop for index from 0
          for token = (pcur parser index)
          for kind = (token-kind token)
          for value = (token-value token)
          do (cond
               ((eq kind :eof) (return))
               ((and (eq kind :punct) (string= value ")")
                     (eq (token-kind (pcur parser (1+ index))) :eof))
                (when (and (zerop depth) (not after-comma))
                  (return-from validate-reg-signature-framing))
                (return))
               ((and (eq kind :punct) (zerop depth) (string= value ","))
                (when (or (zerop index) after-comma) (return))
                (setf after-comma t))
               (t
                (setf after-comma nil)
                (when (eq kind :punct)
                  (cond ((member value '("(" "[") :test #'string=) (incf depth))
                        ((member value '(")" "]") :test #'string=) (decf depth))))))))
  (ereport "22P02" "invalid input syntax for type ~a: ~s" type text))

(defun parse-reg-signature-arguments (parser text type &optional allow-none-p)
  "Parse types after the outer left parenthesis has been consumed."
  (validate-reg-signature-framing parser text type)
  (flet ((at-end () (and (punct-p parser #\)) (eq (token-kind (pcur parser 1)) :eof)))
         (missing-argument-p ()
           (when (and allow-none-p (kw-p parser "none"))
             (let ((next (pcur parser 1)))
               (unless (and (eq (token-kind next) :punct)
                            (member (token-value next) '("," ")") :test #'string=))
                 (syntax-error parser)))
             (pnext parser)
             t)))
    (unless (at-end)
      (loop for index from 0
            for argument = (unless (missing-argument-p)
                             (parse-regprocedure-argument-type parser))
            when (>= index +max-routine-input-arguments+)
              do (ereport "54023" "too many arguments")
            collect argument
            while (match-punct parser #\,)
            finally (unless (at-end) (syntax-error parser))))))

(defun parse-regproc-reference (text)
  "Read a routine identity with no signature."
  (handler-case
      (let* ((parser (make-sql-parser :tokens (tokenize text)))
             (names (parse-reg-routine-name parser)))
        (unless (at-eof-p parser) (syntax-error parser))
        names)
    (pg-error ()
      (ereport "42602" "invalid name syntax"))))

(defun parse-regprocedure-reference (text)
  "Parse the signature envelope before resolving its argument type names."
  (multiple-value-bind (parser reference)
      (handler-case
          (let* ((parser (make-sql-parser :tokens (tokenize text)))
                 (reference (parse-reg-routine-name parser)))
            (expect-punct parser #\()
            (values parser reference))
        (pg-error (condition)
          (if (string= (pg-error-sqlstate condition) "42601")
              (ereport "22P02" "invalid input syntax for type regprocedure: ~s" text)
              (error condition))))
    (values reference (parse-reg-signature-arguments parser text "regprocedure"))))

(defun parse-regoperator-reference (text)
  "Read an optional schema, operator token, and two signature types."
  (multiple-value-bind (parser operator schema)
      (handler-case
          (let* ((parser (make-sql-parser :tokens (tokenize text)))
                 (schema (when (and (eq (pkind parser) :ident)
                                    (let ((next (pcur parser 1)))
                                      (and next (eq (token-kind next) :punct)
                                           (string= (token-value next) "."))))
                           (prog1 (pident parser) (expect-punct parser #\.))))
                 (operator (if (or (eq (pkind parser) :op)
                                   (and (eq (pkind parser) :ident)
                                        (token-quoted-p (pcur parser))))
                               (prog1 (pval parser) (pnext parser))
                               (syntax-error parser))))
            (expect-punct parser #\()
            (values parser operator schema))
        (pg-error (condition)
          (if (string= (pg-error-sqlstate condition) "42601")
              (ereport "22P02" "invalid input syntax for type regoperator: ~s" text)
              (error condition))))
    (let ((types (parse-reg-signature-arguments parser text "regoperator" t)))
      (case (length types)
        (1 (ereport "42P02" "missing argument"
                    :hint "Use NONE to denote the missing argument of a unary operator."))
        (2 (values operator schema (first types) (second types)))
        (otherwise (ereport "54023" "too many arguments"
                            :hint "Provide two argument types for operator."))))))
