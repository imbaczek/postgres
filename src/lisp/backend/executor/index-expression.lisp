;;;; Resolve the stored expressions of a B-tree definition.

(in-package #:pg)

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

(defun index-expression-identical-p (stored query)
  "Compare stored routines by OID, arguments and types, ignoring call spelling."
  (labels ((mutable-call-p (node walk)
             (declare (ignore walk))
             (let ((oid (catalog-routine-call-oid node)))
               (when oid
                 (let ((routine (or (getf (cdddr node) :portal-inline-routine)
                                    (sql-stored-routine-by-oid oid))))
                   (not (immutable-index-routine-call-p routine (third node)))))))
           (invalid-omission-p (node walk)
             (declare (ignore walk))
             (let* ((oid (catalog-routine-call-oid node))
                    (binding (and oid (getf (cdddr node) :index-inline-omitted))))
               (and binding (not (current-index-inline-mask (sql-stored-routine-by-oid oid) node binding)))))
           (normalize (node)
             (if (atom node)
                 node
                 (let* ((copy (map-local-expression-operands #'normalize node))
                        (oid (catalog-routine-call-oid copy)))
                   (when oid
                     (setf (second copy) oid)
                     (remf (cdddr copy) :portal-inline-routine)
                     (remf (cdddr copy) :portal-unary-routine-evaluator)
                     (remf (cdddr copy) :portal-unary-routine-length-evaluator)
                     (remf (cdddr copy) :portal-inline-unused-arguments)
                     (remf (cdddr copy) :index-inline-omitted)
                     (remf (cdddr copy) :routine-signature)
                     (remf (cdddr copy) :routine-named-arguments))
                   copy))))
    (if (catalog-expression-uses-routine-p stored)
        (and (not (some-local-plan-expression #'invalid-omission-p stored))
             (not (some-local-plan-expression #'mutable-call-p query))
             (analyzed-expression-identical-p (normalize stored) (normalize query)))
        (analyzed-expression-identical-p stored query))))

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
