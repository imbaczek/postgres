;;;; Common types, unknown literals and assignment conversions.

(in-package #:pg)

(defvar *view-constant-sources* nil
  "Map analyzed unknown strings back to their original view syntax nodes.")

(defun view-constant-source (expression)
  ;; UNION planning may copy the analyzed constant but keeps its string.
  (when *view-constant-sources*
    (or (gethash expression *view-constant-sources*)
        (and (stringp (second expression))
             (gethash (second expression) *view-constant-sources*)))))

(defun bind-persistent-constant (syntax constant)
  "Keep resolved literals in views and record persistent catalog identities."
  (let* ((type (expr-type constant))
         (named-relation (when (and *persistent-expression-context* (eq type :regtype)
                                    (integerp (second constant)))
                           (sql-composite-row-type-by-oid (second constant) t)))
         (oid (and *persistent-expression-context*
                   (member type '(:regproc :regprocedure))
                   (integerp (second constant))
                   (second constant))))
    (when (and oid (plusp oid) (sql-stored-routine-by-oid oid))
      (setf (getf (cddr constant) :stored-routine-literal-oid) oid))
    (when (and *persistent-expression-context* (eq type :regclass)
               (integerp (second constant))
               (or (find-table-by-oid (second constant))
                   (let ((index (find-index-by-oid (second constant))))
                     (and index (pg-index-logical-visible-p index)))))
      (setf (getf (cddr constant) :stored-relation-literal-oid) (second constant)))
    (when named-relation
      (setf (getf (cddr constant) :stored-relation-literal-oid) (pg-class-oid named-relation)))
    (when (and *view-literal-bindings* syntax
               (or (and (eq type :regclass)
                        ;; Sequence calls already selected their durable syntax.
                        (not (gethash syntax *view-literal-bindings*)))
                   named-relation
                   (member type '(:regproc :regprocedure))
                   (member (or (sql-array-element-type type) type)
                           '(:date :time :timetz :timestamp :timestamptz :interval))))
      (setf (gethash syntax *view-literal-bindings*)
            (list :view-bound-constant constant (target-default-name syntax)))))
  constant)

(defun cast-sql-text-literal (text type typmod)
  "Reuse the value resolved at Parse when reanalyzing a prepared statement."
  (if (and (stringp text) (or *prepared-coercions* *record-prepared-coercions-p*))
      (let ((key (list text type typmod)))
        (multiple-value-bind (value found-p)
            (when *prepared-coercions* (gethash key *prepared-coercions*))
          (cond (found-p value)
                ((and (eq type :regclass) *prepared-routine-bindings*
                      *record-prepared-coercions-p*)
                 (multiple-value-bind (oid version observation-key)
                     (resolve-sql-regclass-input text t t)
                   (push (list observation-key oid version)
                         (prepared-routine-bindings-regclass-literals *prepared-routine-bindings*))
                   (remember-prepared-coercion key oid)))
                (t (remember-prepared-coercion key (sql-cast-value text :text type typmod t))))))
      (sql-cast-value text :text type typmod t)))

(defun coerce-in-constant (expr type &optional (typmod -1))
  "Coerce unknown literals through the shared SQL type input functions."
  (if (in-unknown-constant-p expr)
      (let ((constant (list :const (cast-sql-text-literal (second expr) type typmod)
                            :type type :typmod typmod)))
        ;; Folding replaces the literal at the clause's syntactic site.
        (when (and (member :collate-clause-p expr)
                   (plusp (sql-type-collation-oid type)))
          (annotate-expression-collation constant (expr-collation expr) t)
          (nconc constant (list :collate-clause-p t)))
        (bind-persistent-constant (view-constant-source expr) constant))
      expr))

(defun coerce-numeric-expression-to-oid (expression)
  "Preserve C's int4 binary cast and int8 checked conversion in OID operators.
Keep a registered input type during deparsing so its output can name the object."
  (let ((source (expr-type expression)))
    (if (or (member source '(:int2 :int4 :int8))
            (pg.sql-types::sql-oid-alias-type-p source))
        (if (and (eq (first expression) :const)
                 (not (and *rendering-bound-view-p*
                           (pg.sql-types::sql-oid-alias-type-p source))))
            (list :const (sql-cast-value (second expression) source :oid -1)
                  :type :oid :typmod -1 :explicit-cast t)
            (list :cast expression :type :oid :typmod -1))
        expression)))

(defun sql-type-category (type)
  "Group operands for common-type expression coercion in the supported cast families."
  (cond ((or (member type '(:int2 :int4 :int8 :oid :oid8 :numeric :float4 :float8))
             (pg.sql-types::sql-oid-alias-type-p type)) :numeric)
        ((member type '(:date :time :timetz :timestamp :timestamptz)) :datetime)
        ((member type '(:text :varchar :name)) :string)
        ((or (member type '(:int2vector :oidvector)) (sql-array-element-type type)) :array)
        ((member type '(:char :pg-node-tree)) :internal)
        (t type)))

(defun sql-implicit-coercion-p (source target)
  "The supported implicit pg_cast edges; explicit I/O casts are broader."
  (or (eq source target)
      (pg.sql-types::sql-routine-oid-alias-cast-p source target)
      (and (member source '(:bit :varbit)) (member target '(:bit :varbit)))
      (and (pg.sql-types::sql-oid-alias-type-p target) (member source '(:oid :int2 :int4 :int8)))
      (and (eq target :oid) (pg.sql-types::sql-oid-alias-type-p source))
      (and (eq target :regclass) (member source '(:text :varchar)))
      (and (eq target :oid8) (member source '(:int2 :int4 :int8)))
      (and (eq source :int2vector) (sql-array-element-type target)
           (sql-implicit-coercion-p :int2 (sql-array-element-type target)))
      (and (sql-array-element-type source) (sql-array-element-type target)
           (sql-implicit-coercion-p (sql-array-element-type source)
                                    (sql-array-element-type target)))
      (member (list source target)
              '((:int2 :int4) (:int2 :int8) (:int2 :oid) (:int4 :int8) (:int4 :oid) (:int8 :oid)
                (:int2 :numeric) (:int4 :numeric) (:int8 :numeric)
                (:int2 :float4) (:int4 :float4) (:int8 :float4) (:numeric :float4)
                (:int2 :float8) (:int4 :float8) (:int8 :float8) (:numeric :float8)
                (:float4 :float8)
                (:date :timestamp) (:date :timestamptz) (:timestamp :timestamptz) (:time :timetz) (:time :interval)
                (:name :text) (:text :name) (:text :varchar)
                (:varchar :text) (:varchar :name)
                (:char :text) (:pg-node-tree :text))
              :test #'equal)))

(defun sql-assignment-coercion-p (source target)
  "Recognize supported assignment casts, including element-wise array casts."
  (or (sql-implicit-coercion-p source target)
      (and (pg.sql-types::sql-oid-alias-type-p source) (member target '(:int4 :int8)))
      (and (eq source :oid8) (eq target :int8))
      (and (eq source :oid) (eq target :oid8))
      (and (eq target :date) (member source '(:timestamp :timestamptz)))
      (and (eq target :time) (member source '(:timestamp :timestamptz :timetz :interval)))
      (and (eq source :timestamptz) (member target '(:timestamp :timetz)))
      (and (member source '(:json :jsonb)) (member target '(:json :jsonb)))
      (member target '(:text :varchar))
      (and (member target '(:int2 :int4 :int8 :numeric :oid :float4 :float8))
           (member source '(:int2 :int4 :int8 :numeric :oid :float4 :float8)))
      (let ((from (sql-array-element-type source))
            (to (heap-varlena-array-element-type target)))
        (and from to (sql-assignment-coercion-p from to)))))

(defun immutable-sql-cast-p (source target)
  "Classify resolved casts whose result is independent of session settings."
  (let ((function (sql-scalar-cast-function source target)))
    (when function
      (return-from immutable-sql-cast-p (eq (or (eighth function) :immutable) :immutable))))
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

(defun union-common-type (left right &optional (context "UNION"))
  (let* ((left-type (when (or (getf left :values-common-type-p)
                              (not (in-unknown-constant-p (getf left :expr))))
                      (getf left :type)))
         (right-type (when (or (getf right :values-common-type-p)
                               (not (in-unknown-constant-p (getf right :expr))))
                       (getf right :type)))
         (type (or left-type right-type :text)))
    (when (and left-type right-type (not (eq left-type right-type)))
      (unless (eq (sql-type-category left-type) (sql-type-category right-type))
        (ereport "42804" "~a types ~a and ~a cannot be matched"
                 context (sql-type-display-name left-type) (sql-type-display-name right-type)))
      (when (and (not (member type '(:text :oid :bool)))
                 (sql-implicit-coercion-p left-type right-type)
                 (not (sql-implicit-coercion-p right-type left-type)))
        (setf type right-type)))
    (dolist (source (list left-type right-type))
      (when (and source (not (sql-implicit-coercion-p source type)))
        (ereport "42846" "~a could not convert type ~a to ~a"
                 context (sql-type-display-name source) (sql-type-display-name type))))
    (values type
            (if (and (eq left-type type) (eq right-type type)
                     (= (getf left :typmod) (getf right :typmod)))
                (getf left :typmod) -1))))

(defun pending-common-type-parameter (expression)
  (when (eq (first expression) :const)
    (getf (cddr expression) :pending-common-type-parameter)))

(defun coerce-common-expression (expression type)
  (cond
    ((in-unknown-constant-p expression)
     (if *defer-function-constant-coercion-p*
         (inherit-expression-collation (list :cast expression :type type :typmod -1)
                                       (list expression))
         (let ((constant (coerce-in-constant expression type)))
           (if (member :collate-clause-p constant)
               constant
               (inherit-expression-collation constant (list expression))))))
    ((eq type (expr-type expression)) expression)
    ((sql-implicit-coercion-p (expr-type expression) type)
     (inherit-expression-collation
      (list :cast expression :type type :typmod -1) (list expression)))
    (t (ereport "42846" "cannot implicitly convert ~a to ~a" (expr-type expression) type))))

(defun common-expression-type (expressions context)
  "Choose a common type while deferring all-unknown groups until the final choice."
  (let ((known (remove-if #'in-unknown-constant-p expressions)))
    (unless known (return-from common-expression-type :text))
    (let ((target (list :expr (first known) :type (expr-type (first known))
                        :typmod (expr-typmod (first known)))))
      (dolist (expression (rest known))
        (multiple-value-bind (type typmod)
            (union-common-type target
                               (list :expr expression :type (expr-type expression)
                                     :typmod (expr-typmod expression))
                               context)
          (setf target (list :expr (list :col 0 :type type :typmod typmod)
                             :type type :typmod typmod))))
      (getf target :type))))

(defun common-expression-typmod (expressions)
  "Retain a typmod only when all already-coerced expressions agree."
  (let ((typmod (expr-typmod (first expressions))))
    (if (every (lambda (expression) (= typmod (expr-typmod expression))) expressions)
        typmod -1)))

(defun analyze-common-type-input (input scope &optional collated-parameters-p)
  "Defer a bare parameter occurrence until its expression chooses a common type."
  (unless (and *query-parameter-types*
               (if collated-parameters-p
                   (untyped-query-parameter-occurrence-p input)
                   (untyped-query-parameter-p input)))
    (analyze-expr input scope)))

(defun coerce-common-type-inputs (inputs arguments scope context)
  "Coerce analyzed operands and resolve deferred ones in common-type order."
  (let ((type (common-expression-type (remove nil arguments) context)))
    (values (mapcar (lambda (input argument)
                      (if argument
                          (coerce-common-expression argument type)
                          (resolve-deferred-query-parameter input type scope)))
                    inputs arguments)
            type)))

(defun coerce-catalog-oid-argument (argument name)
  (unless (or (in-unknown-constant-p argument)
              (member (expr-type argument) '(:int2 :int4 :int8 :oid)))
    (ereport "42883" "function ~a(~a) does not exist" name (typed-arg-name argument)))
  (coerce-numeric-expression-to-oid (coerce-in-constant argument :oid)))
