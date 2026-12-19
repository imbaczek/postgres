;;;; Resolve the stored expressions of a B-tree definition.

(in-package #:pg)

(defvar *applying-transaction-ddl* nil
  "True while applying an ordered publisher operation inside the subscriber transaction.
Declare before index analysis, which rejects unsupported routine-backed replay.")

(defun index-scalar-cast-function (source target)
  "Find the canonical function behind an admitted scalar cast."
  (find-if (lambda (entry) (and (eq (second entry) source) (eq (third entry) target)))
           +sql-scalar-cast-functions+))

(defun immutable-index-cast-p (source target)
  "Classify resolved casts whose result is independent of session settings."
  (let ((function (index-scalar-cast-function source target)))
    (when function
      (return-from immutable-index-cast-p (eq (or (eighth function) :immutable) :immutable))))
  (or (eq source target)
      (and (member source '(:date :timestamp :time))
           (member target '(:date :timestamp :time)))
      (and (or (eq source :bytea) (eq target :bytea))
           (member source '(:bytea :int2 :int4 :int8))
           (member target '(:bytea :int2 :int4 :int8)))
      (let ((scalar-types '(:bool :int2 :int4 :int8 :float4 :float8 :numeric
                            :text :varchar :name :bit :oid :oid8)))
        (and (member source scalar-types)
             (member target scalar-types)
             ;; Like C float4out/float8out, this conversion observes extra_float_digits.
             (not (and (member source '(:float4 :float8))
                       (member target '(:text :varchar :name))))))))

(defun immutable-index-routine-call-p (routine arguments &key prove-omissions-p)
  "Recognize immutable calls and optionally prove unused slots during index analysis."
  (when routine
    (let ((declared-immutable-p (eq (pg-routine-volatility routine) :immutable)))
      (if (and declared-immutable-p (not prove-omissions-p))
          (values t 0)
          (multiple-value-bind (admitted-p omitted)
              (portal-inline-sql-routine-p routine arguments)
            (if admitted-p
                (values t omitted)
                (values declared-immutable-p 0)))))))

(defun validate-index-expression (expression context note-column &key replay-sql-p)
  "Verify supported immutable nodes and report referenced table attribute numbers."
  (flet ((visit (node walk)
           (let ((tag (first node)))
             (case tag
               (:col (funcall note-column (second node)))
               (:const
                ;; Analysis can fold a literal cast using the current DateStyle,
                ;; TimeZone, or clock before the resolved cast is checked below.
                (when (and replay-sql-p
                           (member (expr-type node) '(:date :time :timetz :timestamp :timestamptz :interval)))
                  (ereport "0A000" "temporal literals in ~a cannot be replayed from SQL" context)))
               ((:bool :scalar-array-const :not :is-null :is-bool :is-json :and :or
                 :case :simple-case :case-test :array :coalesce :array-length :array-subscript :array-slice
                 :unary :concat :join-relabel) nil)
               (:in
                (dolist (comparison (getf (cddddr node) :comparisons))
                  (unless (eq :immutable (btree-comparison-volatility
                                          (expr-type (first comparison))
                                          (expr-type (second comparison))))
                    (ereport "42P17" "operator in ~a must be immutable" context))))
               (:func
                (let* ((oid (getf (cdddr node) :routine-oid))
                       (routine (when oid (sql-stored-routine-by-oid oid))))
                  (multiple-value-bind (immutable-p omitted)
                      (if oid
                          (immutable-index-routine-call-p routine (third node) :prove-omissions-p t)
                          (eq :immutable (analyzed-native-call-volatility node)))
                    (unless immutable-p
                      (ereport "42P17" "functions in ~a must be marked IMMUTABLE" context))
                    (when (and replay-sql-p oid)
                      (ereport "0A000" "routine-backed index expressions cannot be replayed from SQL"))
                    (when (and omitted (plusp omitted))
                      (setf (getf (cdddr node) :index-inline-omitted)
                            (cons (pg-routine-generation routine) omitted))
                      (loop for argument in (third node) for slot from 0
                            do (if (logbitp slot omitted)
                                   (some-local-plan-expression
                                    (lambda (item descend)
                                      (declare (ignore descend))
                                      (when (eq (first item) :col) (funcall note-column (second item)))
                                      nil)
                                    argument)
                                   (funcall walk argument)))
                      (return-from visit (values nil t))))))
               (:cast
                (unless (immutable-index-cast-p (expr-type (second node)) (expr-type node))
                  (ereport "42P17" "cast in ~a must be immutable" context)))
               (:nullif
                (let ((comparison-type (getf (cdddr node) :comparison-left-type)))
                  (unless (and (immutable-index-cast-p (expr-type node) comparison-type)
                               (eq :immutable (btree-comparison-volatility
                                               comparison-type (expr-type (third node)))))
                    (ereport "42P17" "operator in ~a must be immutable" context))))
               ((:binop :any :all)
                (let* ((left (expr-type (third node)))
                       (right (expr-type (fourth node)))
                       (right (or (sql-array-element-type right) right)))
                  (when (and (not (eq left right))
                             (or (eq left :timestamptz) (eq right :timestamptz)))
                    (ereport "42P17" "operator in ~a must be immutable" context))))
               (otherwise
                ;; Argument lists in the shared walker have no expression tag.
                (unless (consp tag)
                  (ereport "0A000" "unsupported expression node in ~a" context))))
             nil)))
    (declare (dynamic-extent #'visit))
    (some-local-plan-expression #'visit expression))
  expression)

(defun analyze-index-definition (ast table)
  "Return analyzed keys, an optional Boolean predicate and sorted attribute dependencies.
Column keys remain integers. Expression keys carry their resolved types and typmods."
  (let ((dependencies nil)
        (*select-set-functions-allowed-p* nil)
        (*persistent-expression-context* :index-expression))
    (labels ((note-column (attnum) (pushnew attnum dependencies :test #'eql))
             (cook (raw context &optional predicate-p)
               (let ((expression (analyze-stored-expression raw context table)))
                 (validate-index-expression
                  (if predicate-p (coerce-boolean-expression expression context) expression)
                  context #'note-column)
                 (when (and *applying-transaction-ddl* (catalog-expression-uses-routine-p expression))
                   (ereport "0A000" "routine-backed index expressions cannot be replayed from SQL"))
                 (check-stored-routine-expression-publication expression)
                 expression)))
      (let ((keys (mapcar (lambda (key)
                            (if (stringp key)
                                (let ((column (find-column table key)))
                                  (unless column (ereport "42703" "column ~s does not exist" key))
                                  (let ((attnum (pg-column-attnum column)))
                                    (note-column attnum)
                                    attnum))
                                (let ((expression (cook key "index expression")))
                                  (if (eq (first expression) :col) (second expression) expression))))
                          (or (getf ast :index-keys) (getf ast :columns))))
            (predicate (when (getf ast :predicate)
                         (cook (getf ast :predicate) "index predicate" t))))
        (values keys predicate (sort dependencies #'<))))))

(defun index-cast-function-name (source target)
  "Identify function-backed scalar casts for index names from C's pg_cast.dat.
Binary relabels and I/O coercions contribute no function name."
  (cond ((eq source target) nil)
        ((index-scalar-cast-function source target) (string-downcase (symbol-name target)))
        ((and (eq target :name) (member source '(:text :varchar))) "name")
        ((and (member target '(:text :varchar)) (member source '(:name :char :inet :bool))) "text")
        ((and (eq target :oid) (eq source :int8)) "oid")
        ((and (eq target :oid) (eq source :int2)) "int4")
        ((and (eq source :oid) (eq target :int8)) "int8")
        ((and (eq source :int4) (eq target :bool)) "bool")
        ((and (eq source :bool) (eq target :int4)) "int4")))

(defun index-expression-attribute-name (expression columns)
  "Collect the column names, constants and function names used by C's index naming rule."
  (let ((parts nil))
    (flet ((visit (node walk)
             (case (first node)
               (:col (push (pg-column-name (aref columns (1- (second node)))) parts))
               (:const
                (let ((value (second node)))
                  (push (if (eq value +null+)
                            "NULL"
                            (remove-if-not
                             (lambda (character)
                               (or (> (char-code character) 127)
                                   (find character "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")))
                             (pg.sql-runtime::sql-format-value-text value (expr-type node))))
                        parts)))
               (:func
                (when (stringp (second node))
                  (push (second node) parts)))
               (:cast
                (let* ((input (second node))
                       (source (expr-type input))
                       (target (expr-type node))
                       (typmod (expr-typmod node))
                       (function-name (index-cast-function-name source target)))
                  (when (and (>= typmod 0) (member target '(:numeric :varchar :bit :varbit)))
                    ;; C's typmod functions contain the modifier as an extra argument.
                    ;; Bit casts from integers carry the length in the conversion itself.
                    (push (string-downcase (symbol-name target)) parts)
                    (when function-name (push function-name parts))
                    (funcall walk input)
                    (push (format nil "~d" typmod) parts)
                    (when (or (member target '(:varchar :varbit))
                              (and (eq target :bit) (not (member source '(:int4 :int8)))))
                      (push "t" parts))
                    (return-from visit (values nil t)))
                  (when function-name (push function-name parts)))))
             nil))
      (some-local-plan-expression #'visit expression))
    (let ((name (sql-name-input (format nil "~{~a~^_~}" (nreverse parts)))))
      (if (zerop (length name)) "expr" name))))

(defun choose-index-attribute-names (keys table)
  "Derive names from both plain and analyzed expression keys."
  (let ((columns (pg-class-columns table)))
    (distinct-index-attribute-names
     (loop for key in keys
           collect (if (integerp key)
                       (pg-column-name (aref columns (1- key)))
                       (index-expression-attribute-name key columns))))))

(defun index-build-routine-bindings (index)
  "Snapshot the bound routine definitions while reserving an index build."
  (let ((bindings nil))
    (map-index-expression-routine-oids
     (lambda (oid)
       (let ((routine (sql-stored-routine-by-oid oid)))
         (unless routine (ereport "40001" "function with OID ~d changed during index build" oid))
         (pushnew routine bindings)))
     index)
    bindings))

(defun make-analyzed-index-object (oid name table ast)
  "Create detached metadata for an analyzed partial or expression index."
  (multiple-value-bind (keys predicate dependencies) (analyze-index-definition ast table)
    (check-index-key-count keys)
    (dolist (key keys)
      (check-index-key-type (if (integerp key)
                                (pg-column-type (aref (pg-class-columns table) (1- key)))
                                (expr-type key))))
    (let ((expression-keys-p (some #'consp keys)))
      (make-index-object oid name table (unless expression-keys-p keys)
                         :unique (getf ast :unique)
                         :nulls-not-distinct (getf ast :nulls-not-distinct)
                         :expression-keys (when expression-keys-p keys)
                         :key-names (choose-index-attribute-names keys table)
                         :predicate predicate
                         :referenced-columns (when (or expression-keys-p predicate) dependencies)))))

(defun index-tuple-qualifies-p (index row)
  "Check the stored predicate against logical values. SQL NULL excludes the row."
  (let ((predicate (pg-index-predicate index)))
    (or (null predicate) (eq t (eval-expr predicate row)))))

(defun evaluate-index-key (index row)
  "Evaluate index keys in definition order from the logical row."
  (let ((keys (pg-index-expression-keys index)))
    (if keys
        (loop for key in keys collect (if (integerp key)
                                          (aref row (1- key))
                                          (eval-expr key row)))
        (index-values index row))))

(defun index-has-expressions-p (index)
  (or (pg-index-predicate index) (pg-index-expression-keys index)))

(defun usable-plain-unique-index-p (index)
  "True when an equality probe covers the whole column key, including during index DDL."
  (and (pg-index-live-p index)
       (pg-index-ready-p index)
       (pg-index-valid-p index)
       (pg-index-unique-p index)
       (not (index-has-expressions-p index))))

(defun prepare-expression-index-row-keys (indexes row)
  "Evaluate keys before any heap write and retain them across uniqueness waits."
  (loop for index in indexes
        when (and (index-has-expressions-p index) (index-tuple-qualifies-p index row))
          collect (cons index (evaluate-index-key index row))))

(defun index-row-key-values (index row expression-keys)
  "Return NIL only for an index whose predicate excludes this row."
  (if (index-has-expressions-p index)
      (cdr (assoc index expression-keys :test #'eq))
      (index-values index row)))
