;;;; analyze.lisp -- Name resolution, SELECT scopes, and shared expression types.

(in-package #:pg)

(defvar *select-source-identity-counter* 0)

(defvar *select-source-identity-lock*
  (sb-thread:make-mutex :name "query source identities"))

(defun next-select-source-identity-locked ()
  ;; Caller holds *SELECT-SOURCE-IDENTITY-LOCK*.
  (when (= *select-source-identity-counter* most-positive-fixnum)
    (error "query source identities exhausted"))
  (incf *select-source-identity-counter*))

(defun make-select-source-identity ()
  (sb-thread:with-mutex (*select-source-identity-lock*)
    (next-select-source-identity-locked)))

(defun ensure-select-source-identity (source)
  (unless (consp source) (error "missing query source descriptor"))
  (sb-thread:with-mutex (*select-source-identity-lock*)
    (or (getf source :identity)
        (let ((identity (next-select-source-identity-locked)))
          ;; Preserve the plist head so existing aliases see the identity.
          (nconc source (list :identity identity))
          identity))))

;; A relation supplies a qualifier and a slice of the input row at OFFSET
;; with WIDTH entries.  ORIGINS carries source metadata; LATERAL-FORBIDDEN-P
;; retains an entry for lookup so an invalid reference can be diagnosed.
(defstruct select-relation
  name
  ;; Runtime source ID. Prepared SELECT descriptors share it with this namespace;
  ;; DML target and excluded namespaces allocate IDs directly. The query-local
  ;; :source-index in an expression is used only for semantic keys.
  (identity nil :read-only t)
  alias
  table
  whole-row-table
  origins
  lateral-forbidden-p
  ;; Distinguish a scalar function source from a one-column derived record.
  (scalar-function-p nil :read-only t)
  (offset 0)
  (width 0))

;; A visible column pairs its name and executable expression with type,
;; typmod, and source table/attribute metadata used for result descriptions.
;; Its expression need not be a simple attribute (e.g. JOIN USING output).
(defstruct select-column
  name
  expr
  type
  (typmod -1)
  (table-oid 0)
  (attnum 0))

;; RELATIONS provides qualified lookup while COLUMNS is the unqualified
;; visible output, including merged JOIN USING columns.  PARENT links lexical
;; scopes; WIDTH is the input row width.  ANALYSIS-FRAME is transient statement
;; analysis ownership and is cleared after the complete statement is analyzed.
(defstruct select-scope
  (parent *select-outer-scope*)
  (analysis-frame *select-analysis-frame*)
  relations
  system-column-relations
  columns
  (source-index-base 0)
  (width 0))

(defun select-relation-qualifier (relation)
  (or (select-relation-alias relation)
      (sql-relation-base-name (select-relation-name relation))))

(defvar *dml-source-target-scope* nil)

(defun find-select-qualified-relation (scope qualifier)
  (let ((matches (remove-if-not
                  (lambda (relation) (equal qualifier (select-relation-qualifier relation)))
                  (select-scope-relations scope))))
    (when (and matches (select-relation-lateral-forbidden-p (first matches)))
      (ereport "42P10" "invalid reference to the target table in a FROM subquery"))
    (when (rest matches)
      (ereport "42P09" "table reference \"~a\" is ambiguous" qualifier))
    (first matches)))

(defun resolve-select-qualified-relation (scope qualifier)
  (loop for current = (and (typep scope 'select-scope) scope)
          then (select-scope-parent current)
        for depth from 0 while current
        for relation = (find-select-qualified-relation current qualifier)
        when relation do (return-from resolve-select-qualified-relation
                           (values relation depth current)))
  (ereport "42P01" "missing FROM-clause entry for table \"~a\"" qualifier))

(defun select-outer-reference (expression depth)
  (if (zerop depth) expression
      (list :outer-ref depth expression :type (expr-type expression)
                                        :typmod (expr-typmod expression))))

(defun expression-named-row-metadata (expression)
  "Return the declared row type of a whole-row expression across query levels."
  (loop while (eq (first expression) :outer-ref) do (setf expression (third expression)))
  (when (eq (first expression) :whole-row) (cdddr expression)))

(defun expression-named-row-type-oid (expression)
  "Return the nominal type independently of the expression's wire column origin."
  (loop while (eq (first expression) :outer-ref) do (setf expression (third expression)))
  (case (first expression)
    ((:whole-row :func :set-func :single-record) (getf (cdddr expression) :row-type-oid))
    ((:subplan :col :const :row-constructor) (getf (cddr expression) :row-type-oid))))

(defun select-catalog-tableoid (relation scope)
  "Build the system attribute for a projected catalog base relation."
  (let* ((oid (pg-class-oid (select-relation-table relation)))
         (descriptor (sql-system-relation-definition oid)))
    (when (and descriptor
               (char= (sql-system-relation-descriptor-kind descriptor) #\r))
      (list :tableoid (select-relation-identity relation)
            :type :oid :typmod -1 :table-oid oid :attnum -6
            :source-index (+ (select-scope-source-index-base scope)
                             (position relation (select-scope-relations scope) :test #'eq))))))

(defvar *merge-returning-action-slot* nil
  "The query level and hidden text slot of an enclosing MERGE RETURNING.")

(defun resolve-select-column (scope qualifier name)
  ;; Search one scope at a time; outer references retain their lexical depth.
  ;; A forbidden matching entry raises 42P10 before ambiguity, matching C's
  ;; per-entry LATERAL check instead of treating the target as invisible.
  (loop for current = scope then (select-scope-parent current)
        for depth from 0 while current
        for relation = (and qualifier (find-select-qualified-relation current qualifier))
        for columns = (if qualifier
                          (and relation (select-relation-columns relation))
                          (select-scope-columns current))
        for matches = (remove-if-not
                       (lambda (column) (string= name (select-column-name column))) columns)
        for system-columns = (when (string= name "tableoid")
                               (if qualifier
                                   (when (and relation (null matches))
                                     (let ((expression (select-catalog-tableoid relation current)))
                                       (when expression (list expression))))
                                   (loop for item in (select-scope-system-column-relations current)
                                         for expression = (select-catalog-tableoid item current)
                                         when expression collect expression)))
        do (when (if qualifier
                     (and relation (select-relation-lateral-forbidden-p relation))
                     (some (lambda (item)
                             (and (select-relation-lateral-forbidden-p item)
                                  (find name (select-relation-columns item)
                                        :key #'select-column-name :test #'equal)))
                           (select-scope-relations current)))
             (ereport "42P10" "invalid reference to the target table in a FROM subquery"))
           (when (or (rest matches) (rest system-columns) (and matches system-columns))
             (ereport "42702" "column reference \"~a\" is ambiguous" name))
           (when matches
             (let ((expression (select-column-expr (first matches))))
               (return-from resolve-select-column
                 (if (zerop depth) expression
                     (list :outer-ref depth expression
                           :type (expr-type expression) :typmod (expr-typmod expression))))))
           (when (and (null qualifier)
                      (eq (getf (select-scope-analysis-frame current) :kind) :returning)
                      (null *merge-returning-action-slot*)
                      (find name (select-scope-relations current)
                            :key #'select-relation-qualifier :test #'equal))
             (ereport "0A000" "whole-row RETURNING requires named composite types"))
           (when system-columns
             (return-from resolve-select-column (select-outer-reference (first system-columns) depth)))
           (when relation
             (ereport "42703" "column \"~a\" does not exist" name)))
  (if qualifier
      (ereport "42P01" "missing FROM-clause entry for table \"~a\"" qualifier)
      (if (loop for current = scope then (select-scope-parent current)
                while current
                  thereis (find-select-qualified-relation current name))
          (resolve-select-whole-row scope name)
          (ereport "42703" "column \"~a\" does not exist" name))))

(defvar *select-live-whole-row-fields-p* t
  "Use live field names for whole-row values; explicit field access uses bound names.")

(defun resolve-select-whole-row (scope qualifier)
  ;; A scalar function alias denotes its scalar column, even with a column alias.
  ;; Other sources build a record, including one-column derived relations.
  (multiple-value-bind (relation depth owner)
      (resolve-select-qualified-relation scope qualifier)
    (when (select-relation-scalar-function-p relation)
      (return-from resolve-select-whole-row
        (select-outer-reference (select-column-expr (first (select-relation-columns relation))) depth)))
    (when (and (eq (getf (select-scope-analysis-frame owner) :kind) :returning)
               (null *merge-returning-action-slot*))
      (ereport "0A000" "whole-row RETURNING requires named composite types"))
    (let* ((columns (select-relation-columns
                     relation (or (and *select-live-whole-row-fields-p*
                                       (select-relation-whole-row-table relation))
                                  (select-relation-table relation))))
           (identity (select-relation-identity relation))
           (row-table (or (select-relation-whole-row-table relation) (select-relation-table relation)))
           (row-type (when (and *merge-returning-action-slot* row-table)
                       (pg-class-row-type-oid row-table)))
           (expression
             (list :whole-row identity (mapcar #'select-column-expr columns)
                   :type :record :typmod -1
                   :source-index (+ (select-scope-source-index-base owner)
                                    (position relation (select-scope-relations owner) :test #'eq))
                   :fields (mapcar (lambda (column)
                                     (list (select-column-name column) (select-column-type column)
                                           (select-column-typmod column)))
                                   columns))))
      (when row-type
        (setf (getf (cdddr expression) :row-type-oid) row-type
              (getf (cdddr expression) :table-oid) (pg-class-oid row-table)))
      (unless identity (ereport "XX000" "whole-row source has no query identity"))
      (select-outer-reference expression depth))))

(defun clear-query-analysis-contexts (prepared)
  "Drop transient ownership frames after the entire statement has been analyzed."
  (let ((queries (make-hash-table :test #'eq))
        (scopes (make-hash-table :test #'eq)))
    (labels ((scope (current)
               (when (and current (not (gethash current scopes)))
                 (setf (gethash current scopes) t
                       (select-scope-analysis-frame current) nil)
                 (scope (select-scope-parent current))))
             (query (state)
               (unless (gethash state queries)
                 (setf (gethash state queries) t)
                 (scope (getf state :scope))
                 (dolist (definition (getf state :ctes))
                   (query (sql-cte-prepared definition)))
                 (dolist (descriptor (getf state :sublinks))
                   (query (sql-subplan-prepared descriptor)))
                 (dolist (relation (getf state :source-relations))
                   (when (getf relation :subquery-prepared)
                     (query (getf relation :subquery-prepared))))
                 (when (getf state :set-operation)
                   (query (getf state :left))
                   (query (getf state :right))))))
      (query prepared)))
  prepared)

(defvar *sql-prng-state* nil
  "Connection-local xoroshiro128** state, initialized on first use.")

(defun sql-prng-u64 (value)
  (logand value #xffffffffffffffff))

(defun sql-prng-rotl (value bits)
  (sql-prng-u64 (logior (ash value bits) (ash value (- bits 64)))))

(defun sql-prng-seed (seed)
  (let ((value (sql-prng-u64 seed)))
    (flet ((next ()
             (setf value (sql-prng-u64 (+ value #x9e3779b97f4a7c15)))
             (let ((v value))
               (setf v (sql-prng-u64 (* (logxor v (ash v -30)) #xbf58476d1ce4e5b9)))
               (setf v (sql-prng-u64 (* (logxor v (ash v -27)) #x94d049bb133111eb)))
               (logxor v (ash v -31)))))
      (setf *sql-prng-state* (vector (next) (next))))))

(defun sql-prng-next ()
  (unless *sql-prng-state*
    (sql-prng-seed (random (ash 1 64) (make-random-state t))))
  (let* ((s0 (aref *sql-prng-state* 0))
         (sx (logxor (aref *sql-prng-state* 1) s0))
         (value (sql-prng-u64 (* (sql-prng-rotl (sql-prng-u64 (* s0 5)) 7) 9))))
    (setf (aref *sql-prng-state* 0)
          (sql-prng-u64 (logxor (sql-prng-rotl s0 24) sx (ash sx 16)))
          (aref *sql-prng-state* 1) (sql-prng-rotl sx 37))
    value))

(defun sql-prng-range (minimum maximum)
  (if (<= maximum minimum)
      minimum
      (let* ((range (- maximum minimum))
             (shift (- 64 (integer-length range))))
        (+ minimum (loop for value = (ash (sql-prng-next) (- shift))
                         when (<= value range) return value)))))

(defmacro sql-strict-let (bindings &body body)
  "Evaluate all BINDINGS once, returning SQL NULL if any value is NULL."
  `(let* ,bindings
     (if (or ,@(mapcar (lambda (binding)
                         `(eq ,(first binding) +null+))
                       bindings))
         +null+
         (progn ,@body))))

(defun expr-type (expr)
  (let ((tail (member :type expr)))
    (and tail (second tail))))
(defun expr-typmod (expr)
  (let ((tail (member :typmod expr)))
    (and tail (second tail))))

(defun expr-collation (expression)
  "Return the analyzed expression's collation OID and whether it is explicit."
  (let ((annotation (member :collation-oid expression)))
    (if annotation
        (values (second annotation)
                (not (null (second (member :explicit-collation-p expression)))))
        (cond
          ((eq (first expression) :outer-ref)
           (expr-collation (third expression)))
          ((and (eq (first expression) :col)
                (getf (cddr expression) :set-function-expression))
           (expr-collation (getf (cddr expression) :set-function-expression)))
          (t (values (sql-type-collation-oid (expr-type expression)) nil))))))

(defun merge-expression-collations (inputs)
  "Return the strongest OID and whether it is explicit.
NIL means no collatable input and zero means conflicting implicit inputs."
  (let ((selected nil)
        (explicit-p nil)
        (default (sql-type-collation-oid :text)))
    (dolist (input inputs)
      (multiple-value-bind (oid explicit-input-p) (expr-collation input)
        (cond
          (explicit-input-p
           (when (and explicit-p (/= oid selected))
             (ereport "42P21" "collation mismatch between explicit collations ~a and ~a"
                      (sql-collation-display-name selected)
                      (sql-collation-display-name oid)))
           (setf selected oid explicit-p t))
          ((and (not explicit-p)
                (not (in-unknown-constant-p input))
                ;; An indeterminate projected column has no preference.
                (not (and (zerop oid) (member (first input) '(:col :outer-ref))))
                (plusp (sql-type-collation-oid (expr-type input))))
           (cond ((null selected) (setf selected oid))
                 ((or (zerop selected) (zerop oid)) (setf selected 0))
                 ((= selected default) (setf selected oid))
                 ((and (/= oid default) (/= selected oid)) (setf selected 0)))))))
    (values selected explicit-p)))

(defun annotate-expression-collation (result oid explicit-p)
  "Record a nondefault or explicit collation on a fresh collatable expression."
  (let ((default (sql-type-collation-oid (expr-type result))))
    (when (and (plusp default) oid (or explicit-p (/= oid default)))
      (nconc result (list :collation-oid oid :explicit-collation-p explicit-p))))
  result)

(defun inherit-expression-collation (result inputs)
  "Set a fresh collatable result's collation from the strongest input."
  (when (plusp (sql-type-collation-oid (expr-type result)))
    (multiple-value-bind (oid explicit-p) (merge-expression-collations inputs)
      (annotate-expression-collation result oid explicit-p)))
  result)

(defun typed-arg-name (expr)
  "Return the PostgreSQL spelling used in function lookup errors."
  (sql-type-display-name (expr-type expr)))

(defun call-signature (args &optional names)
  "Describe uncoerced argument types and optional names in caller order."
  (format nil "~{~a~^, ~}"
          (loop for argument in args
                for remaining = names then (cdr remaining)
                for name = (car remaining)
                for type = (if (in-unknown-constant-p argument)
                               "unknown" (typed-arg-name argument))
                collect (if name (format nil "~a => ~a" name type) type))))

(defun admin-arg-coercible-p (expr target-type)
  "Whether EXPR can resolve to an admin function's declared integer type."
  (or (and (eq (first expr) :const)
           (or (eq (second expr) +null+)
               (stringp (second expr))))
      (case target-type
        (:int4 (eq (expr-type expr) :int4))
        (:int8 (member (expr-type expr) '(:int4 :int8))))))

(defun builtin-function-name (name schema)
  "Resolve explicit qualification without splitting literal identifier contents."
  (when (and schema
             (or (not (string= schema "pg_catalog"))
                 (member name '("user" "current_catalog") :test #'string=)))
    (ereport "42883" "function ~a.~a(...) does not exist" schema name))
  name)

(defvar *select-set-functions-allowed-p* nil)

(defvar *inside-aggregate-input-p* nil)

(defvar *defer-function-constant-coercion-p* nil
  "Defer input conversion while checking decorated scalar calls.")

(defun coerce-catalog-oid-argument (argument name)
  (unless (or (in-unknown-constant-p argument)
              (member (expr-type argument) '(:int2 :int4 :int8 :oid)))
    (ereport "42883" "function ~a(~a) does not exist" name (typed-arg-name argument)))
  (coerce-numeric-expression-to-oid (coerce-in-constant argument :oid)))

(defun sql-text-octet-length (text)
  "Count UTF-8 bytes, using the encoder to report invalid input."
  (or (when (stringp text)
        (let ((end (length text)))
          (if (<= end 4096)
              (%string-span-utf8-size text 0 end)
              (loop for start from 0 below end by 4096
                    for span = (%string-span-utf8-size text start (min end (+ start 4096)))
                    unless span return nil
                      sum span))))
      (length (string->bytes text))))

(defun sql-lower-c (value)
  "Match formatting.c:asc_tolower for the supported C/POSIX collation."
  (map 'string (lambda (character)
                 (let ((code (char-code character)))
                   (if (<= 65 code 90) (code-char (+ code 32)) character)))
       value))

(defun check-case-mapping-collation (call name)
  "Report an indeterminate collation for a strict text case-mapping call."
  (when (and call (zerop (expr-collation (first (third call)))))
    (ereport "42P22" "could not determine which collation to use for ~a() function" name
             :hint "Use the COLLATE clause to set the collation explicitly.")))

(defun eval-sql-lower (call arguments)
  "Check lower's input collation before applying the C/POSIX case mapping."
  (check-case-mapping-collation call "lower")
  (sql-lower-c (first arguments)))

(defun eval-sql-upper (call arguments)
  "Match formatting.c:asc_toupper for the supported C/POSIX collation."
  (check-case-mapping-collation call "upper")
  (map 'string (lambda (character)
                 (let ((code (char-code character)))
                   (if (<= 97 code 122) (code-char (- code 32)) character)))
       (first arguments)))

(defun eval-sql-initcap (call arguments)
  "Capitalize ASCII alphanumeric runs as PostgreSQL does for C/POSIX."
  (check-case-mapping-collation call "initcap")
  (let ((in-word-p nil))
    (map 'string
         (lambda (character)
           (let* ((code (char-code character))
                  (letter-p (or (<= 65 code 90) (<= 97 code 122)))
                  (result (cond ((not letter-p) character)
                                (in-word-p (char-downcase character))
                                (t (char-upcase character)))))
             (setf in-word-p (or letter-p (<= 48 code 57)))
             result))
         (first arguments))))

(defun eval-sql-regex-substring (call arguments)
  "Check the regex function's input collation before compiling its pattern."
  (when (getf (cdddr call) :indeterminate-collation-p)
    (report-indeterminate-comparison-collation "~"))
  (apply #'sql-regex-substring arguments))

(defun eval-sql-regexp-like (call arguments)
  "Check SQL match flags before reporting an unresolved input collation."
  (when (getf (cdddr call) :indeterminate-collation-p)
    (sql-regexp-like-flags (or (third arguments) ""))
    (report-indeterminate-comparison-collation "~"))
  (apply #'sql-regexp-like arguments))

(defun sql-wal-lsn-diff (left right)
  "Match pg_lsn_mi without signed-int64 truncation or floating point."
  (- left right))

(defun sql-wal-filename (location)
  "Compute the PostgreSQL filename for LOCATION on the current timeline."
  (when (recovery-in-progress-p)
    (ereport "55000" "recovery is in progress"
             :hint "pg_walfile_name() cannot be executed during recovery."))
  (subseq (wal-segment-filename (floor location +wal-segment-size+)
                                *wal-insert-timeline* :timeline) 0 24))

(defun cast-expression-to-text (argument)
  (if (eq (expr-type argument) :text) argument
      (list :cast argument :type :text :typmod -1)))
