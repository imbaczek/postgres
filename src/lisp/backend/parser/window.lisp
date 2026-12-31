;;;; Window scope, function and frame analysis, and descriptor traversal.
(in-package #:pg)

(defvar *select-window-functions* nil)

(defvar *select-window-specifications* nil)

(defvar *window-key-targets* nil)

(defvar *select-named-windows* nil
  "Raw WINDOW declarations for the SELECT currently being analyzed.")
(defvar *inside-window-specification-p* nil)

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
