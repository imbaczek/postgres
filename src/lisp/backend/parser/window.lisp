;;;; window.lisp -- syntax and query-owned window expressions.
(in-package #:pg)

(declaim (special *select-set-functions-allowed-p*))

(defvar *select-window-functions* nil)

(defvar *select-window-specifications* nil)

(defvar *window-analysis-targets* nil)

(defvar *window-key-targets* nil)

(defvar *select-named-windows* nil
  "Raw WINDOW declarations for the SELECT currently being analyzed.")
(defvar *inside-window-specification-p* nil)

(defun parse-window-bound (p &optional offsets-p)
  (cond ((match-kw p "unbounded")
         (cond ((match-kw p "preceding") :unbounded-preceding)
               ((match-kw p "following") :unbounded-following)
               (t (syntax-error p))))
        ((match-kw p "current") (expect-kw p "row") :current)
        (offsets-p
         (let ((expression (parse-comparison p t)))
           (cond ((match-kw p "preceding") (list :preceding expression))
                 ((match-kw p "following") (list :following expression))
                 (t (syntax-error p)))))
        (t (ereport "0A000" "window frame offsets are not supported"))))

(defun parse-window-definition (p)
  (with-parens (p)
    (let ((reference nil) (partition nil) (order nil) (frame nil))
      (when (and (eq (pkind p) :ident)
                 (or (token-quoted-p (pcur p))
                     (not (member (pval p) '("partition" "order" "rows" "range" "groups")
                                  :test #'string=))))
        (setf reference (pident p)))
      (when (match-kw p "partition")
        (expect-kw p "by") (setf partition (parse-expr-list p)))
      (when (match-kw p "order")
        (expect-kw p "by") (setf order (parse-order-list p)))
      (when (or (kw-p p "rows") (kw-p p "range"))
        (let* ((mode (if (match-kw p "rows") :rows
                         (progn (expect-kw p "range") :range)))
               (between (match-kw p "between"))
               (start (parse-window-bound p (eq mode :range)))
               (end (if between
                        (progn (expect-kw p "and") (parse-window-bound p (eq mode :range)))
                        :current)))
          (when (eq start :unbounded-following)
            (ereport "42P20" "frame start cannot be UNBOUNDED FOLLOWING"))
          (when (eq end :unbounded-preceding)
            (ereport "42P20" "frame end cannot be UNBOUNDED PRECEDING"))
          (cond ((or (consp start) (consp end))
                 (when (and (eq start :current) (consp end) (eq (first end) :preceding))
                   (ereport "42P20" "frame starting from current row cannot have preceding rows"))
                 (when (and (consp start) (eq (first start) :following))
                   (cond ((not between)
                          (ereport "42P20" "frame starting from following row cannot end with current row"))
                         ((or (eq end :current) (and (consp end) (eq (first end) :preceding)))
                          (ereport "42P20" "frame starting from following row cannot have preceding rows"))))
                 (setf frame (list :range-offset end start (if between :between :explicit))))
                ((eq start :current)
                 (unless (eq end :current)
                   (ereport "0A000" "window frame from CURRENT ROW to UNBOUNDED FOLLOWING is not supported"))
                 (setf frame (list mode end start (if between :between :explicit))))
                (t (setf frame (cond (between (list mode end nil :between))
                                     ((eq mode :range) (list mode end nil :explicit))
                                     (t (list mode end))))))))
      (when (or (kw-p p "groups") (kw-p p "exclude"))
        (ereport "0A000" "window GROUPS and exclusions are not supported"))
      (list :reference reference :partition partition :order order :frame frame))))

(defun parse-window-clause (p)
  (loop collect (let ((name (pident p)))
                  (expect-kw p "as")
                  (cons name (parse-window-definition p)))
        while (match-punct p #\,)))

(defun resolve-window-definition (raw definitions scope &key declaration-p)
  (let* ((direct (stringp raw))
         (name (if direct raw (getf raw :reference)))
         (parent (when name (cdr (assoc name definitions :test #'string=)))))
    (when (and name (null parent))
      (ereport "42704" "window \"~a\" does not exist" name))
    (when direct (return-from resolve-window-definition parent))
    (let ((conflict (when parent
                      (cond ((getf raw :partition)
                             "cannot override PARTITION BY clause of window \"~a\"")
                            ((and (getf parent :order) (getf raw :order))
                             "cannot override ORDER BY clause of window \"~a\"")
                            ((getf parent :frame)
                             "cannot copy window \"~a\" because it has a frame clause")))))
      (when conflict
        ;; C checks the child's keys before inheritance rules and its frame.
        (analyze-window-keys raw scope :finalize-p nil)
        (ereport "42P20" conflict name
                 :hint (when (and (not declaration-p)
                                  (not (or (getf raw :partition)
                                           (getf raw :order)
                                           (getf raw :frame))))
                         "Omit the parentheses in this OVER clause."))))
    (list :partition (or (getf raw :partition) (getf parent :partition))
          :order (or (getf raw :order) (getf parent :order))
          :frame (getf raw :frame))))

(defun analyze-named-windows (definitions scope)
  "Return expanded syntax for calls and typed declarations for view deparsing."
  (let ((resolved nil) (declarations nil))
    (dolist (definition definitions (values resolved (nreverse declarations)))
      (destructuring-bind (name . raw) definition
        (when (assoc name resolved :test #'string=)
          (ereport "42P20" "window \"~a\" is already defined" name))
        (let* ((spec (resolve-window-definition raw resolved scope :declaration-p t))
               (typed (analyze-window-specification spec scope))
               (parent (getf raw :reference)))
          (push (list :name name :reference parent
                      :partition (unless parent (getf typed :partition))
                      :order (when (getf raw :order) (getf typed :order))
                      :frame (getf typed :frame))
                declarations)
          (push (cons name spec) resolved))))))

(defun window-constant-expression-p (expression &optional immutable-p)
  (and (consp expression)
       (case (first expression)
         ((:const :bool) t)
         (:binop
          (let ((left (third expression)) (right (fourth expression))
                                          (numeric-types '(:int2 :int4 :int8 :float4 :float8 :numeric)))
            (and (or (not immutable-p)
                     (and (member (expr-type left) numeric-types)
                          (member (expr-type right) numeric-types)))
                 (window-constant-expression-p left immutable-p)
                 (window-constant-expression-p right immutable-p))))
         (:unary (window-constant-expression-p (third expression) immutable-p))
         (:cast
          (let ((source (second expression)))
            (and (or (not immutable-p)
                     (immutable-index-cast-p (expr-type source) (expr-type expression)))
                 (window-constant-expression-p source immutable-p))))
         (otherwise nil))))

(defvar *select-analysis-only-p* nil
  "Suppress planning work done during SELECT analysis when the caller will reject execution.")

(defun fold-window-key-constant (expression &optional immutable-p)
  (if (and (not *select-analysis-only-p*)
           (not *cte-definition-analysis-p*)
           (window-constant-expression-p expression immutable-p))
      (inherit-expression-collation
       (list :const (eval-expr expression #()) :type (expr-type expression)
             :typmod (expr-typmod expression))
       (list expression))
      expression))

(defvar *aggregate-disallowed-context* nil
  "Diagnostic context for expressions that cannot own an aggregate.")

(defun analyze-window-range-offset (raw scope)
  "Analyze a RANGE offset with its aggregate placement checked at the owning level."
  (let* ((*aggregate-disallowed-context* "window RANGE")
         (frame *select-analysis-frame*)
         (previous (getf frame :kind)))
    (unwind-protect
         (progn
           (when frame (setf (getf frame :kind) :window-frame-range))
           (analyze-expr raw scope))
      (when frame (setf (getf frame :kind) previous)))))

(defun analyze-window-range-bound (bound key-type scope)
  "Select an offset type from the ordering type's B-tree in_range signatures."
  (if (atom bound)
      bound
      (destructuring-bind (direction raw) bound
        (let* ((untyped-p (untyped-query-parameter-occurrence-p raw))
               (expression (unless untyped-p (analyze-window-range-offset raw scope)))
               (input-type (unless (or untyped-p (in-unknown-constant-p expression))
                             (expr-type expression)))
               (types (remove-duplicates
                       (loop for (nil left right support-number) in +sql-btree-support+
                             when (and (eq left key-type) (= support-number 3)) collect right)))
               (matching (if input-type
                             (remove-if-not (lambda (type) (sql-implicit-coercion-p input-type type)) types)
                             types))
               (preferred (or input-type key-type))
               (type (cond ((member preferred matching) preferred)
                           ((and matching (null (rest matching))) (first matching)))))
          (when (row-count-references-local-row-p expression)
            (ereport "42P10" "argument of RANGE must not contain variables"))
          (unless types
            (ereport "0A000" "RANGE with offset PRECEDING/FOLLOWING is not supported for column type ~a"
                     (sql-format-type-name key-type +null+)))
          (unless type
            (ereport "0A000"
                     (if matching
                         "RANGE with offset PRECEDING/FOLLOWING has multiple interpretations for column type ~a and offset type ~a"
                         "RANGE with offset PRECEDING/FOLLOWING is not supported for column type ~a and offset type ~a")
                     (sql-format-type-name key-type +null+)
                     (if input-type (sql-format-type-name input-type +null+) "unknown")))
          (when untyped-p
            (infer-query-parameter-type raw type)
            (setf expression (analyze-window-range-offset raw scope)))
          (list direction (coerce-scalar-builtin-argument expression type))))))

(defun analyze-window-frame (frame order scope)
  (if (eq (first frame) :range-offset)
      (progn
        (unless (= (length order) 1)
          (ereport "42P20" "RANGE with offset PRECEDING/FOLLOWING requires exactly one ORDER BY column"))
        (let ((key-type (expr-type (caar order))))
          (list* :range-offset
                 (analyze-window-range-bound (second frame) key-type scope)
                 (analyze-window-range-bound (third frame) key-type scope)
                 (cdddr frame))))
      (or frame '(:range :current))))

(defun analyze-window-keys (raw scope &key (finalize-p t))
  ;; Resolve expressions against selected and earlier window key targets.
  (let ((*inside-window-specification-p* t)
        (*select-set-functions-allowed-p* nil))
    (labels ((resolve-key (form)
               (let ((expression
                       (analyze-order-expression form scope
                                                 (append *window-analysis-targets* *window-key-targets*))))
                 (unless (find expression *window-key-targets*
                               :key (lambda (target) (getf target :expr)) :test #'eq)
                   (setf *window-key-targets*
                         (append *window-key-targets* (list (list :expr expression)))))
                 (if finalize-p
                     (fold-window-key-constant (require-sort-group-collation expression))
                     expression))))
      (values (loop for item in (getf raw :order)
                    for expression = (resolve-key (getf item :expr))
                    do (require-sql-ordering-operator (expr-type expression))
                    collect (cons expression (analyzed-order-direction item)))
              (loop for form in (getf raw :partition)
                    for expression = (resolve-key form)
                    do (require-sql-equality-operator (expr-type expression))
                    collect expression)))))

(defun analyze-window-specification (raw scope)
  (or (find raw *select-window-specifications* :key (lambda (spec) (getf spec :raw)) :test #'equal)
      (let ((*inside-window-specification-p* t)
            (*select-set-functions-allowed-p* nil))
        (multiple-value-bind (order partition) (analyze-window-keys raw scope)
          (let ((spec (list :raw raw :order order :partition partition
                            :frame (analyze-window-frame (getf raw :frame) order scope))))
            (vector-push-extend spec *select-window-specifications*)
            spec)))))

(defvar *scalar-call-before-over-check* nil
  "Raw call being resolved before rejecting an inapplicable OVER clause.")

(defun reject-scalar-over-call (call)
  "Report an OVER clause on a resolved scalar routine."
  (when (eq (first call) :func)
    (let ((schema (getf (cdddr call) :schema))
          (name (second call)))
      (ereport "42809" "OVER specified, but ~a is not a window function nor an aggregate function"
               (if schema (format nil "~a.~a" schema name) name))))
  (ereport "42809" "OVER requires a window or aggregate function"))

(defun identify-window-reference (raw)
  "Check bare OVER names and reuse declarations with matching inline syntax."
  (if (stringp raw)
      (progn
        (unless (assoc raw *select-named-windows* :test #'string=)
          (ereport "42704" "window \"~a\" does not exist" raw))
        raw)
      (or (car (find raw *select-named-windows* :key #'cdr :test #'equal))
          raw)))

(defun diagnose-window-positional-signature (name inputs arguments types scope &key require-over (unresolved nil unresolved-p))
  "Check a native window signature before coercing its known argument positions."
  (let ((pending-inputs (if unresolved-p (or unresolved (make-list (length inputs)))
                            (mapcar #'untyped-query-parameter-occurrence-p inputs))))
    (unless (and (= (length arguments) (length types))
                 (loop for input in inputs for argument in arguments for type in types for pending in pending-inputs
                       always (and (not (eq (first input) :named-arg))
                                   (or (member type '(:anyelement :anycompatible))
                                       pending
                                       (in-unknown-constant-p argument)
                                       (sql-implicit-coercion-p (expr-type argument) type)))))
      (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments)))
    (when require-over
      (ereport "42809" "window function ~a requires an OVER clause" name))
    (let ((compatible-type
            (when (member :anycompatible types)
              (let ((known (loop for argument in arguments for type in types for pending in pending-inputs
                                 when (and (eq type :anycompatible)
                                           (not pending)
                                           (not (in-unknown-constant-p argument)))
                                   collect argument)))
                (handler-case
                    (if known (common-expression-type known name) :text)
                  (pg-error (condition)
                    (unless (equal (pg-error-sqlstate condition) "42804") (error condition))
                    (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments))))))))
      (loop for input in inputs for argument in arguments for type in types for pending in pending-inputs
            for target = (if (eq type :anycompatible) compatible-type type)
            collect (cond
                      ((eq target :anyelement)
                       (when (or pending
                                 (in-unknown-constant-p argument))
                         (ereport "42804" "could not determine polymorphic type because input has type unknown"))
                       argument)
                      (pending
                       (resolve-deferred-query-parameter input target scope))
                      (t (coerce-scalar-builtin-argument argument target)))))))

(defun validate-native-window-signature (call scope &key require-over selected analyzed-arguments unresolved)
  "Check native window signatures and decorations before resolving OVER."
  (let* ((options (cdddr call))
         (schema (getf options :schema))
         (name (second call))
         (qualified-name (if schema (format nil "~a.~a" schema name) name))
         (inputs (third call))
         (arguments
           (if selected analyzed-arguments
               (analyze-catalog-call-inputs
                inputs scope :defer-untyped-p t
                             :before-named-validation (lambda () (analyze-aggregate-filter call scope))))))
    (prog1
        (cond
          (selected
           (diagnose-window-positional-signature qualified-name inputs arguments
                                                 (scalar-builtin-canonical-signature selected) scope
                                                 :require-over require-over :unresolved unresolved))
          ((string= name "ntile")
           (diagnose-window-positional-signature qualified-name inputs arguments '(:int4) scope
                                                 :require-over require-over))
          ((member name '("lead" "lag") :test #'string=)
           (diagnose-window-positional-signature
            qualified-name inputs arguments
            (case (length arguments)
              (1 '(:anyelement))
              (2 '(:anyelement :int4))
              (3 '(:anycompatible :int4 :anycompatible))
              (otherwise (ereport "42883" "function ~a(~a) does not exist"
                                  qualified-name (call-signature arguments))))
            scope :require-over require-over))
          ((member name '("first_value" "last_value" "nth_value") :test #'string=)
           (diagnose-window-positional-signature qualified-name inputs arguments
                                                 (if (string= name "nth_value")
                                                     '(:anyelement :int4)
                                                     '(:anyelement))
                                                 scope :require-over require-over))
          (arguments
           (ereport "42809" "WITHIN GROUP is required for ordered-set aggregate ~a"
                    qualified-name)))
      (when (getf options :call-distinct)
        (ereport "0A000" "DISTINCT is not implemented for window functions"))
      (when (getf options :call-order)
        (ereport "0A000" "aggregate ORDER BY is not implemented for window functions"))
      (when (getf options :call-filter)
        (ereport "0A000" "FILTER is not implemented for non-aggregate window functions")))))

(defun analyze-window-call-inputs (call scope kind arguments unresolved filter selected)
  "Prepare function inputs and FILTER for the window executor."
  (flet ((window-inputs ()
           (validate-native-window-signature call scope :selected selected
                                                        :analyzed-arguments arguments :unresolved unresolved)))
    (let ((input nil) (type :int8))
      (case kind
        ((:percent-rank :cume-dist)
         (window-inputs)
         (setf type :float8))
        ((:lead :lag :first-value :last-value :nth-value)
         (setf input (window-inputs) type (expr-type (first input))))
        (:ntile
         (setf input (first (window-inputs)) type :int4))
        ((:row-number :rank :dense-rank)
         (unless selected
           (let ((actual
                   (analyze-catalog-call-inputs
                    (third call) scope :defer-untyped-p t
                    :before-named-validation (lambda () (analyze-aggregate-filter call scope)))))
             (when actual
               (ereport "42883" "function ~@[~a.~]~a(~a) does not exist"
                        (getf (cdddr call) :schema) (second call) (call-signature actual))))))
        (otherwise
         (multiple-value-setq (input type)
           (analyze-aggregate-input
            call scope kind arguments unresolved t
            (when (and (null filter) (getf (cdddr call) :call-filter))
              (lambda () (setf filter (analyze-aggregate-filter call scope))))
            selected))))
      (values input type filter))))

(defun analyze-window-call (expression scope)
  ;; Window calls belong to their syntactic query; volatile inputs cannot share
  ;; an executable function slot even when specifications can share a stage.
  (unless (and *select-window-functions*
               (member (getf *select-analysis-frame* :kind) '(:select-target :order-by))
               (not *inside-window-specification-p*))
    (ereport "42P20" "~a"
             (if *analyzing-call-arguments-p*
                 "window functions are not allowed in CALL arguments"
                 "window functions are not allowed in this expression")))
  (let* ((*select-set-functions-allowed-p* nil)
         (call (second expression))
         (raw (third expression))
         (name (when (eq (first call) :func) (second call)))
         (schema (when name (getf (cdddr call) :schema)))
         (kind (or (raw-aggregate-kind call)
                   (unless (and (third call) (hypothetical-aggregate-kind-for-name name))
                     (raw-ranking-window-kind call))))
         (input nil) (type :int8) (analyzed-arguments nil) (unresolved nil)
         (argument-order nil) (analyzed-filter nil) (selected nil) (selected-aggregate-p nil))
    (when (eq (first call) :func)
      (when (getf (cdddr call) :call-within-group)
        (analyze-within-group-inputs call scope t))
      (check-function-call-arity call scope))
    (let ((candidates (when name (catalog-aggregate-overload-candidates call))))
      (when candidates
        (multiple-value-bind (stored descriptor arguments pending filter order)
            (rank-renamed-aggregate-overloads call scope candidates)
          (when stored (reject-scalar-over-call call))
          (multiple-value-setq (kind selected-aggregate-p)
            (selected-window-call-kind descriptor call))
          (setf selected descriptor analyzed-arguments arguments unresolved pending
                analyzed-filter filter argument-order order))))
    (when (and (not selected) kind (eq (first call) :func))
      (multiple-value-bind (stored arguments pending order filter)
          (analyze-competing-stored-aggregate-name call scope)
        (when stored (reject-scalar-over-call call))
        (setf analyzed-arguments arguments unresolved pending argument-order order
              analyzed-filter filter)))
    (unless kind
      (when (and (equal name "count") (member schema '(nil "pg_catalog") :test #'equal)
                 (not (native-call-namespace-overrides-p)))
        (when (stringp raw) (identify-window-reference raw))
        (ereport "0A000" "unsupported window function"))
      (let ((*scalar-call-before-over-check* call))
        (analyze-expr call scope))
      (reject-scalar-over-call call))
    (multiple-value-setq (input type analyzed-filter)
      (analyze-window-call-inputs call scope kind analyzed-arguments unresolved analyzed-filter selected))
    (when (and (eq (first call) :func) (getf (cdddr call) :call-distinct))
      (ereport "0A000" "DISTINCT is not implemented for window functions"))
    (when (and (eq (first call) :func) (getf (cdddr call) :call-order))
      (ereport "0A000" "aggregate ORDER BY is not implemented for window functions"))
    (when (and (getf (cdddr call) :call-filter) (member kind '(:row-number :rank :dense-rank)))
      (ereport "0A000" "FILTER is not implemented for non-aggregate window functions"))
    (when (and (getf (cdddr call) :null-treatment)
               (if selected selected-aggregate-p (raw-aggregate-kind call)))
      (ereport "42809" "aggregate functions do not accept RESPECT/IGNORE NULLS"))
    (let* ((filter (or analyzed-filter (unless selected (analyze-aggregate-filter call scope))))
           (null-treatment (getf (cdddr call) :null-treatment))
           (native-oid (record-aggregate-window-call call kind input nil
                                                     (when selected (native-implementation-oid selected))))
           (arguments (aggregate-window-call-arguments kind input))
           (raw-spec (progn
                       (when (some #'local-window-reference-p arguments)
                         (ereport "42P20" "window function calls cannot be nested"))
                       (identify-window-reference raw)))
           (descriptor (list* :kind kind :input input :type type :native-oid native-oid
                              :null-treatment null-treatment
                              :raw-spec raw-spec :named-clause-index nil
                              :window-parent nil :window-local-order-p nil
                              :aggregate-filter filter :partition nil :order nil :frame nil
                              (when argument-order (list :argument-order argument-order))))
           (key (subquery-semantic-key descriptor))
           (existing (unless (or (some #'analyzed-expression-volatile-p arguments)
                                 (analyzed-expression-volatile-p filter))
                       (position-if (lambda (other)
                                      (analyzed-expression-identical-p descriptor other))
                                    *select-window-functions*)))
           (index (or existing (length *select-window-functions*))))
      (unless existing (vector-push-extend descriptor *select-window-functions*))
      (inherit-expression-collation
       (list :window-ref index :type type :typmod -1
             :window-key (make-sql-expression-key :value key))
       (aggregate-collation-inputs kind input)))))

(defun resolve-query-window-specifications (scope targets &optional order group-keys)
  "Type named and inline window keys after the ordinary SELECT clauses."
  (let (named-windows
        (*window-analysis-targets*
          (append targets (mapcar (lambda (item) (list :expr (car item))) order)
                  (mapcar (lambda (key) (list :expr key)) group-keys))))
    ;; Named definitions are first in C's p_windowdefs, even when unused.
    (multiple-value-bind (definitions declarations) (analyze-named-windows *select-named-windows* scope)
      (setf named-windows declarations)
      (loop for descriptor across *select-window-functions*
            for raw = (getf descriptor :raw-spec :resolved)
            unless (eq raw :resolved)
              do (let ((spec (analyze-window-specification
                              (resolve-window-definition raw definitions scope) scope)))
                   (setf (getf descriptor :partition) (getf spec :partition)
                         (getf descriptor :order) (getf spec :order)
                         (getf descriptor :frame) (getf spec :frame)
                         (getf descriptor :window-parent) (when (and (listp raw) (getf raw :reference))
                                                            (position (getf raw :reference) *select-named-windows* :key #'car :test #'string=))
                         (getf descriptor :window-local-order-p) (and (listp raw) (not (null (getf raw :order))))
                         (getf descriptor :named-clause-index)
                         (when (stringp raw)
                           (position raw *select-named-windows* :key #'car :test #'string=)))
                   (remf descriptor :raw-spec))))
    (dolist (target *window-analysis-targets*)
      (some-local-plan-expression
       (lambda (expression walk)
         (case (first expression)
           (:window-ref
            (setf (getf (cddr expression) :window-key)
                  (make-sql-expression-key
                   :value (subquery-semantic-key
                           (aref *select-window-functions* (second expression)))))
            (values nil t))
           (:outer-ref (values nil t))
           (:subplan
            (funcall walk (sql-subplan-test (second expression)))
            (values nil t))))
       (getf target :expr)))
    named-windows))

(defun map-window-row-expressions (function descriptor &key (keys-p t))
  "Rewrite expressions evaluated against partition rows. RANGE offsets are evaluated separately."
  (setf (getf descriptor :input) (if (member (getf descriptor :kind) '(:lead :lag :first-value :last-value :nth-value))
                                     (mapcar function (getf descriptor :input))
                                     (funcall function (getf descriptor :input))))
  (when keys-p
    (setf (getf descriptor :partition) (mapcar function (getf descriptor :partition))
          (getf descriptor :order) (mapcar (lambda (item) (cons (funcall function (car item)) (cdr item)))
                                           (getf descriptor :order))))
  (when (getf descriptor :aggregate-filter)
    (setf (getf descriptor :aggregate-filter) (funcall function (getf descriptor :aggregate-filter)))))

(defun map-window-expressions (function descriptor)
  (map-window-row-expressions function descriptor)
  (let ((frame (getf descriptor :frame)))
    (when (eq (first frame) :range-offset)
      (setf (getf descriptor :frame)
            (cons :range-offset
                  (mapcar (lambda (bound)
                            (if (consp bound)
                                (list (first bound) (funcall function (second bound)))
                                bound))
                          (rest frame))))))
  descriptor)

(defun lower-window-references (expression width)
  (cond ((atom expression) expression)
        ((eq (first expression) :window-ref)
         (append (list :col (+ width 1 (second expression)))
                 (cddr expression) (list :window-output t)))
        ((eq (first expression) :outer-ref) expression)
        ((subquery-expression-p expression)
         ;; The comparison executes against the caller's row. The prepared
         ;; subquery has already lowered its own window references.
         (let ((descriptor (second expression)))
           (setf (sql-subplan-test descriptor)
                 (lower-window-references (sql-subplan-test descriptor) width)))
         expression)
        (t (map-local-expression-operands
            (lambda (part) (lower-window-references part width)) expression))))

(defun window-input-expression (expression)
  "Recover the analyzed input expression cached in a window replay slot."
  (or (when (eq (first expression) :col)
        (getf (cddr expression) :window-input-expression))
      expression))

(defun window-specification-keys (spec)
  (append (mapcar #'car (getf spec :order)) (copy-list (getf spec :partition))))

(defun window-input-keys-in-analysis-order (descriptors)
  "Return active keys in analysis order and any remaining CTE output keys.
An unused declaration cannot force an expression below an active window."
  (let ((required (loop for descriptor in descriptors append (window-specification-keys descriptor)))
        (keys nil) (junk nil))
    (loop for spec across (or *select-window-specifications* #())
          do (dolist (key (window-specification-keys spec))
               (cond ((find key required :test #'analyzed-expression-identical-p)
                      (pushnew key keys :test #'analyzed-expression-identical-p))
                     (*cte-definition-analysis-p*
                      (pushnew key junk :test #'analyzed-expression-identical-p)))))
    (dolist (key required)
      (pushnew key keys :test #'analyzed-expression-identical-p))
    (if descriptors
        (values (nreverse keys) (nreverse junk))
        (nreverse junk))))

(defun finalize-query-windows (targets order group-keys scope aggregate-p width)
  ;; C skips window paths without active windows. Shared CTE definitions
  ;; also keep analyzed keys from unused named windows for materialization.
  (when (and (zerop (length *select-window-functions*))
             (not (and *cte-definition-analysis-p* *window-key-targets*)))
    (return-from finalize-query-windows (values order width nil nil)))
  ;; Rewrite grouped inputs, assign shared key slots, then lower window references.
  (let ((keys nil) (used nil) (junk nil))
    ;; C's SQL99 target list evaluates selected expressions before independent
    ;; junk keys. Whole selected keys share a slot; arbitrary subexpressions do not.
    (when (and *cte-definition-analysis-p* *window-key-targets*
               (zerop (length *select-window-functions*)))
      (dolist (target targets)
        (let ((expression (getf target :expr)))
          (unless (or (analyzed-expression-contains-set-p expression :include-single-record t)
                      (find expression keys :test #'analyzed-expression-identical-p))
            (setf keys (append keys (list expression)))))))
    (let ((descriptors (coerce *select-window-functions* 'list)))
      (flet ((normalize (expression)
               (if aggregate-p (rewrite-aggregate-columns expression group-keys scope) expression)))
        (multiple-value-bind (inputs inactive) (window-input-keys-in-analysis-order descriptors)
          (dolist (key inputs)
            (let ((expression (normalize key)))
              (unless (find expression keys :test #'analyzed-expression-identical-p)
                (setf keys (append keys (list expression))))))
          (dolist (key inactive)
            (let* ((expression (normalize key))
                   (slot (position expression targets :key (lambda (item) (getf item :expr))
                                                      :test #'analyzed-expression-identical-p)))
              (cond (slot
                     ;; As in make_sort_input_target, a window sortgroupref
                     ;; keeps this selected expression below a later sort.
                     (setf (getf (nth slot targets) :window-sort-key) t))
                    ((not (or (find expression keys :test #'analyzed-expression-identical-p)
                              (find expression order :key #'car :test #'analyzed-expression-identical-p)))
                     (pushnew expression junk :test #'analyzed-expression-identical-p))))))
        (when aggregate-p
          (dolist (descriptor descriptors)
            (map-window-expressions #'normalize descriptor)))))
    ;; A selected expression used as a key precedes independent junk keys.
    (let ((unselected (length targets)))
      (setf keys
            (stable-sort keys #'< :key
                         (lambda (key)
                           (or (position key targets :key (lambda (item) (getf item :expr))
                                                     :test #'analyzed-expression-identical-p)
                               unselected)))))
    (let ((output-width (+ width (length keys) (length junk))))
      (labels ((key-reference (expression)
                 (let ((position (position expression keys :test #'analyzed-expression-identical-p)))
                   (cond (position
                          (pushnew position used)
                          (inherit-expression-collation
                           (list :col (+ width position 1) :type (expr-type expression)
                                 :typmod (expr-typmod expression)
                                 :window-input-expression expression)
                           (list expression)))
                         ((or (atom expression)
                              (member (first expression) '(:subplan :outer-ref :window-ref)))
                          expression)
                         (t (map-local-expression-operands #'key-reference expression))))))
        (dolist (descriptor (coerce *select-window-functions* 'list))
          (map-window-row-expressions #'key-reference descriptor))
        (dolist (target targets)
          (setf (getf target :expr)
                (lower-window-references (key-reference (getf target :expr)) output-width)))
        (values
         (mapcar (lambda (item)
                   (cons (lower-window-references (key-reference (car item)) output-width)
                         (cdr item)))
                 order)
         output-width
         (if junk (append keys (nreverse junk)) keys)
         (loop for position below (- output-width width) unless (member position used) collect position))))))
