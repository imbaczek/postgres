;;;; Query parameters, typed occurrences and local variable references.

(in-package #:pg)

(defvar *persistent-expression-context* nil
  "Dependency tracking for a stored expression, or NIL for ordinary analysis.")

(defvar *view-literal-bindings* nil
  "Map view syntax nodes to constants resolved at definition time.")

(defvar *view-routine-bindings* nil
  "Map raw call sites to their selected identity during CREATE VIEW.")

(defvar *view-routine-array-tails* nil
  "Canonical array arguments retained when saving a bound call.")

(defvar *rendering-bound-view-p* nil
  "Preserve qualification needed to recreate the view's native calls.")

(defvar *query-parameter-values* nil)

(defun query-parameter-slot (index vector)
  (unless (and (integerp index) (<= 1 index) (vectorp vector) (<= index (length vector)))
    (ereport "42P02" "there is no parameter $~a" index))
  (aref vector (1- index)))

(defvar *query-parameter-types* nil)

(defun report-unresolved-query-parameter (index)
  (ereport "42P18" "could not determine data type of parameter $~a" index))

(defun infer-query-parameter-type (raw type)
  "Assign TYPE to an unspecified parameter in a typed expression position."
  (when (and type (eq (first raw) :parameter)
             (null (query-parameter-slot (second raw) *query-parameter-types*)))
    (setf (aref *query-parameter-types* (1- (second raw))) type)))

(defun catalog-call-argument-index (raw position signature)
  (if (eq (first raw) :named-arg)
      (position (second raw) signature :key #'first :test #'equal)
      position))

(defun untyped-query-parameter-p (input)
  (and (eq (first input) :parameter)
       (null (query-parameter-slot (second input) *query-parameter-types*))))

(defun query-parameter-under-collation (input)
  "Return the raw parameter operand of a chain of COLLATE clauses."
  (loop while (eq (first input) :collate)
        do (setf input (second input)))
  (when (eq (first input) :parameter) input))

(defun untyped-query-parameter-occurrence-p (input)
  "Recognize an untyped parameter through any explicit COLLATE wrappers."
  (untyped-query-parameter-p
   (if (eq (first input) :collate) (query-parameter-under-collation input) input)))

(defun resolve-deferred-parameter-collation (input)
  "Resolve nested COLLATE names in the order the parser encounters them."
  (when (eq (first input) :collate)
    (resolve-deferred-parameter-collation (second input))
    (resolve-sql-collation (or (third input) "default") (fourth input))))

(defvar *prepared-coercions* nil
  "Literal values and parameter collation decisions selected at Parse.")

(defvar *record-prepared-coercions-p* nil)

(defun remember-prepared-coercion (key value)
  "Save a coercion result for subsequent analyses of the same prepared SQL."
  (when *record-prepared-coercions-p*
    (unless *prepared-coercions*
      (setf *prepared-coercions* (make-hash-table :test #'equal)))
    (setf (gethash key *prepared-coercions*) value))
  value)

(defun reject-ambiguous-unnest-input (builtin-name &optional (name builtin-name))
  "Keep C's ambiguity for unknown literals and parameters even though the
native catalog lacks the tsvector and anymultirange overloads of unnest."
  (when (equal builtin-name "unnest")
    (ereport "42725" "function ~a(unknown) is not unique" name)))

(defun resolve-deferred-query-parameter (input type table &optional builtin-name)
  "Assign the selected type to a previously untyped parameter occurrence."
  (let* ((collate-p (eq (first input) :collate))
         (parameter (if collate-p (query-parameter-under-collation input) input))
         (collation (when collate-p (resolve-deferred-parameter-collation input)))
         (number (second parameter))
         (inferred (query-parameter-slot number *query-parameter-types*)))
    (case type
      (:any (report-unresolved-query-parameter number))
      ((:anyarray :anyelement)
       (reject-ambiguous-unnest-input builtin-name)
       (ereport "42804" "could not determine polymorphic type because input has type unknown")))
    (when (and inferred (not (eq inferred type)))
      (ereport "42P08" "inconsistent types deduced for parameter $~d" number))
    (infer-query-parameter-type parameter type)
    (let ((expression (analyze-expr parameter table)))
      (when collate-p
        (if (plusp (sql-type-collation-oid type))
            (annotate-expression-collation expression collation t)
            (remember-prepared-coercion input type)))
      expression)))

(defvar *plpgsql-call-destinations* nil
  "Map analyzed variable references to their cells during static procedural CALL analysis.")

(defun plpgsql-call-destination (expression)
  (when *plpgsql-call-destinations*
    (gethash expression *plpgsql-call-destinations*)))

(defvar *sql-routine-parse-context* nil
  "Routine whose named arguments are in scope during SQL body analysis.")

(defstruct plpgsql-variable name type typmod value argument-slot constant-p qualifier positional-name collation-oid row-type-oid)

(defvar *plpgsql-execution-p* nil)

(defvar *plpgsql-variables* nil)

(defparameter +plpgsql-positional-names+
  (coerce (loop for position from 1 to 100 collect (format nil "$~d" position))
          'simple-vector)
  "Reusable names through C PostgreSQL's default FUNC_MAX_ARGS.")

(defun plpgsql-positional-name (position)
  "Reuse ordinary argument names across invocations and parameter analysis.
Other positions still get their canonical spelling for diagnostics and lookup."
  (if (<= 1 position (length +plpgsql-positional-names+))
      (svref +plpgsql-positional-names+ (1- position))
      (format nil "$~d" position)))

(defvar *sql-routine-input-collation* nil
  "The caller's resolved collation while analyzing a stored routine body.")

(defun note-plpgsql-call-destination (expression variable)
  (when *plpgsql-call-destinations*
    (setf (gethash expression *plpgsql-call-destinations*) variable))
  expression)

(defun plpgsql-variable-expression (variable)
  (let ((expression (list :const (plpgsql-variable-value variable) :explicit-cast t
                          :type (plpgsql-variable-type variable)
                          :typmod (plpgsql-variable-typmod variable))))
    (let ((oid (or (plpgsql-variable-collation-oid variable) *sql-routine-input-collation*)))
      (when oid (annotate-expression-collation expression oid nil)))
    (note-plpgsql-call-destination expression variable)))

(defun find-plpgsql-variable (name &optional qualifier)
  "Return the nearest matching procedural binding.
Scan unqualified names directly to avoid sequence dispatch during parameter rebinding."
  (if (or qualifier (and (plusp (length name)) (char= #\$ (char name 0))))
      (find-if (lambda (binding)
                 (and (or (null qualifier)
                          (equal qualifier (plpgsql-variable-qualifier binding)))
                      (or (equal name (plpgsql-variable-name binding))
                          (equal name (plpgsql-variable-positional-name binding)))))
               *plpgsql-variables*)
      (loop for binding in *plpgsql-variables*
            when (equal name (plpgsql-variable-name binding))
              return binding)))

(defun make-analyzed-query-parameter (position type)
  (let ((parameter (list :parameter position :type type :typmod -1)))
    (when (and *sql-routine-parse-context* *sql-routine-input-collation*)
      (annotate-expression-collation parameter *sql-routine-input-collation* nil))
    parameter))

(defun analyze-routine-column-fallback (expr table)
  (let* ((routine *sql-routine-parse-context*)
         (qualifier (and (third expr) (second expr)))
         (name (or (third expr) (second expr)))
         (slot (and routine (or (null qualifier) (equal qualifier (pg-routine-name routine)))
                    (position name (pg-routine-argument-names routine) :test #'equal)))
         (variable (when *plpgsql-execution-p*
                     (find-plpgsql-variable name qualifier)))
         (fallback
           (cond (variable (plpgsql-variable-expression variable))
                 (slot (make-analyzed-query-parameter
                        (1+ slot) (nth slot (pg-routine-argument-types routine)))))))
    (flet ((use-fallback ()
             (when (and slot (not variable)
                        (eq *persistent-expression-context* :sql-routine-body)
                        *view-literal-bindings*)
               (setf (gethash expr *view-literal-bindings*) (list :parameter (1+ slot) :routine-argument-name name)))
             fallback))
      (cond
        ;; Without a SQL source, the routine binding can be returned directly.
        ((and fallback (null table)) (use-fallback))
        (fallback
         (handler-case
             (let ((resolved (analyze-column-expression expr table)))
               (when *plpgsql-execution-p*
                 (ereport "42702" "column reference \"~a\" is ambiguous" name))
               resolved)
           (pg-error (condition)
             (unless (member (pg-error-sqlstate condition) '("42703" "42P01") :test #'equal)
               (error condition))
             (use-fallback))))
        (t (analyze-column-expression expr table))))))

(defun analyze-column-expression (expr table)
  (let ((name (if (third expr) (third expr) (second expr)))
        (qualifier (and (third expr) (second expr))))
    (cond
      ((typep table 'select-scope)
       (resolve-select-column table qualifier name))
      (t
       (when (and qualifier
                  (or (null table)
                      (not (table-matches-column-qualifier-p table qualifier))))
         (ereport "42P01" "missing FROM-clause entry for table \"~a\"" (sql-relation-base-name qualifier)))
       (unless table
         (ereport "42703" "column \"~a\" does not exist" name))
       (let ((col (find-column table name)))
         (unless col
           (ereport "42703" "column \"~a\" does not exist" name))
         (annotate-expression-collation
          (list :col (pg-column-attnum col)
                :type (pg-column-type col)
                :typmod (pg-column-typmod col)
                :notnull (pg-column-notnull col)
                :table-oid (pg-class-oid table)
                :attnum (pg-column-attnum col))
          (pg-column-collation-oid col) nil))))))

(declaim (inline analyze-column-in-context))

(defun analyze-column-in-context (expr table)
  (if (or *sql-routine-parse-context* *plpgsql-execution-p*)
      (analyze-routine-column-fallback expr table)
      (analyze-column-expression expr table)))

(defvar *unresolved-query-parameter-occurrences* :disabled
  "Parse-local parameter occurrences that received no type from their own context.")

(defun analyze-type-neutral-expression (input scope &optional previously-untyped-p)
  "Retain an unknown occurrence until extended Parse finishes analysis."
  (let ((parameter (if (eq (first input) :collate)
                       (query-parameter-under-collation input)
                       input)))
    (if (and (not (eq *unresolved-query-parameter-occurrences* :disabled))
             (or previously-untyped-p (untyped-query-parameter-p parameter)))
        (let ((occurrence (list :parameter (second parameter) :type :unknown :typmod -1))
              (collation (resolve-deferred-parameter-collation input)))
          (when collation
            (nconc occurrence (list :collation-oid collation :explicit-collation-p t)))
          (push occurrence *unresolved-query-parameter-occurrences*)
          occurrence)
        (analyze-expr input scope))))

(defun validate-query-parameter-occurrences ()
  "Reject unknown occurrences if a different occurrence established their slot's type."
  (dolist (occurrence (reverse *unresolved-query-parameter-occurrences*))
    (let ((number (second occurrence)))
      (when (and (eq (expr-type occurrence) :unknown)
                 (query-parameter-slot number *query-parameter-types*))
        (ereport "42P08" "could not determine data type of parameter $~d" number)))))
