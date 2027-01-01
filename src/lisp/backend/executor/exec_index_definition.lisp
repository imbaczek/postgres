;;;; Validation, analysis and naming of index expressions in DDL.

(in-package #:pg)

(defvar *applying-transaction-ddl* nil
  "True while applying an ordered publisher operation inside the subscriber transaction.
Declare before index analysis, which rejects unsupported routine-backed replay.")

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
               ((:in :binop :any :all)
                (unless (immutable-index-operator-p node)
                  (ereport "42P17" "operator in ~a must be immutable" context)))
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
                (unless (immutable-index-operator-p node)
                  (ereport "42P17" "cast in ~a must be immutable" context)))
               (:nullif
                (let ((comparison-type (getf (cdddr node) :comparison-left-type)))
                  (unless (and (immutable-sql-cast-p (expr-type node) comparison-type)
                               (eq :immutable (btree-comparison-volatility
                                               comparison-type (expr-type (third node)))))
                    (ereport "42P17" "operator in ~a must be immutable" context))))
               (otherwise
                ;; Argument lists in the shared walker have no expression tag.
                (unless (consp tag)
                  (ereport "0A000" "unsupported expression node in ~a" context))))
             nil)))
    (declare (dynamic-extent #'visit))
    (some-local-plan-expression #'visit expression))
  expression)

(defun index-element-components (element)
  "As in ComputeIndexAttrs, the outer COLLATE on an index expression
sets the ordering without becoming part of the stored expression."
  (destructuring-bind (key &optional collation class)
      (if (and (consp element) (eq (first element) :index-element))
          (rest element)
          (list element))
    (let ((oid nil))
      (loop while (and (consp key) (eq (first key) :collate))
            do (let ((current (resolve-index-option #'resolve-sql-collation (cddr key))))
                 (unless oid (setf oid current)))
               (setf key (second key)))
      (values key (or (resolve-index-option #'resolve-sql-collation collation) oid)
              (resolve-index-option #'resolve-btree-operator-class class)))))

(defun index-collation-override (table key oid)
  "Validate a requested ordering and retain only a difference from the key."
  (let ((inherited (index-key-collation-oid table key))
        (type (index-key-type table key)))
    (cond ((zerop (sql-type-collation-oid type))
           (when oid (ereport "42804" "collations are not supported by type ~a" (sql-type-display-name type))))
          ((and (not oid) (zerop inherited))
           (ereport "42P22" "could not determine which collation to use for index expression"))
          ((and oid (/= oid inherited)) oid))))

(defun check-index-operator-class (type class)
  "Native B-trees encode one default operator family per input type."
  (unless (or (not class) (equal class (second (sql-btree-operator-class type))))
    (if (find class +sql-btree-operator-classes+ :key #'second :test #'equal)
        (ereport "42804" "operator class ~s does not accept data type ~a" class (sql-type-display-name type))
        (ereport "0A000" "unsupported B-tree operator class ~s" class))))

(defun analyze-index-definition (ast table)
  "Return analyzed keys, an optional Boolean predicate and sorted attribute dependencies.
Column keys remain integers. Expression keys carry their resolved types and typmods."
  (let ((dependencies nil)
        (collations nil)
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
                 expression))
             (cook-key (element)
               (multiple-value-bind (raw oid class) (index-element-components element)
                 (let ((key (if (stringp raw)
                                (let ((column (find-column table raw)))
                                  (unless column (ereport "42703" "column ~s does not exist" raw))
                                  (note-column (pg-column-attnum column))
                                  (pg-column-attnum column))
                                (let ((expression (cook raw "index expression")))
                                  (if (eq (first expression) :col) (second expression) expression)))))
                   (push (index-collation-override table key oid) collations)
                   (check-index-operator-class (index-key-type table key) class)
                   key))))
      (let ((keys (mapcar #'cook-key (or (getf ast :index-keys) (getf ast :columns))))
            (predicate (when (getf ast :predicate)
                         (cook (getf ast :predicate) "index predicate" t))))
        (values keys predicate (sort dependencies #'<)
                (when (some #'identity collations) (nreverse collations)))))))

(defun index-cast-function-name (source target)
  "Identify function-backed scalar casts for index names from C's pg_cast.dat.
Binary relabels and I/O coercions contribute no function name."
  (cond ((eq source target) nil)
        ((sql-scalar-cast-function source target) (string-downcase (symbol-name target)))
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

(defun make-analyzed-index-object (oid name table ast)
  "Create detached metadata for an analyzed partial or expression index."
  (multiple-value-bind (keys predicate dependencies collations) (analyze-index-definition ast table)
    (check-index-key-count keys)
    (dolist (key keys)
      (check-index-key-type (index-key-type table key)))
    (let ((expression-keys-p (some #'consp keys))
          (include (resolve-attnums table (getf ast :include))))
      (make-index-object oid name table (unless expression-keys-p keys)
                         :unique (getf ast :unique)
                         :nulls-not-distinct (getf ast :nulls-not-distinct)
                         :expression-keys (when expression-keys-p keys)
                         :key-collations collations
                         :include-columns include
                         :key-names (choose-index-attribute-names (append keys include) table)
                         :predicate predicate
                         :referenced-columns (when (or expression-keys-p predicate) dependencies)))))
