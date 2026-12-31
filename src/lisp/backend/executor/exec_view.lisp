;;;; Bind stored queries and collect catalog dependencies for views and routines.

(in-package #:pg)

(defun map-view-query-syntax (function node &optional after)
  "Copy query syntax, replacing terminal nodes before copying and annotating calls afterward."
  (let ((mapped (funcall function node)))
    (if (not (eq node mapped))
        mapped
        (let ((copy
                (cond ((sql-derived-relation-p node)
                       (make-sql-derived-relation
                        :query (map-view-query-syntax function (sql-derived-relation-query node) after)))
                      ((consp node)
                       (cons (map-view-query-syntax function (car node) after)
                             (map-view-query-syntax function (cdr node) after)))
                      (t node))))
          (if after (funcall after node copy) copy)))))

(defun view-query-attribute-dependencies (prepared &optional include-types-p)
  "Collect bound attributes, recording original types when requested."
  (let ((references (make-hash-table :test #'equal)))
    (visit-prepared-query-expressions
     (lambda (node depth)
       (declare (ignore depth))
       (let ((var (if (eq (first node) :outer-ref) (third node) node)))
         (when (eq (first var) :col)
           (let ((oid (getf (cddr var) :table-oid))
                 (attnum (getf (cddr var) :attnum)))
             (when (and oid (plusp oid) attnum (plusp attnum))
               (setf (gethash (list oid attnum) references)
                     (when include-types-p (list (expr-type var) (or (expr-typmod var) -1)))))))))
     prepared 0 nil (lambda (query) (not (getf query :stored-view-expansion-p)))
     ;; A named whole row depends on its relation, not on each current field.
     (lambda (node) (eq (first node) :whole-row)) t)
    (sort (loop for reference being the hash-keys of references using (hash-value type)
                collect (append reference type))
          (lambda (left right)
            (or (< (first left) (first right))
                (and (= (first left) (first right))
                     (< (second left) (second right))))))))

(defun analyze-persistent-query (query context prepare collect-attributes)
  "Prepare a query and record the syntax and identities needed to reanalyze it."
  (let* ((*view-source-bindings* (make-hash-table :test #'eq))
         (*view-literal-bindings* (make-hash-table :test #'eq))
         (*view-routine-bindings* (make-hash-table :test #'eq))
         (*view-routine-array-tails* (make-hash-table :test #'eq))
         (*persistent-expression-context* context)
         (routine-oids nil)
         (relation-literals nil)
         (sequence-literals nil)
         (*view-constant-sources* (make-hash-table :test #'eq))
         ;; Give each source name its own identity, even when a caller has
         ;; shared a string between lexical scopes with different CTEs.
         (syntax (map-view-query-syntax
                  (lambda (node)
                    (typecase node
                      (string (copy-seq node))
                      (sql-relation-name (copy-sql-relation-name node))
                      (t node)))
                  query))
         (prepared (clear-query-analysis-contexts (funcall prepare syntax))))
    (maphash (lambda (syntax binding)
               (declare (ignore syntax))
               (when (named-row-syntax-p binding)
                 (push (pg-class-oid (sql-composite-row-type-by-oid (fourth binding))) relation-literals))
               (when (eq (first binding) :view-bound-constant)
                 (let* ((constant (second binding))
                        (routine-oid (catalog-routine-dependency-oid constant))
                        (value (second constant)))
                   (when routine-oid (pushnew routine-oid routine-oids :test #'eql))
                   (when (integerp value)
                     (case (expr-type constant)
                       (:regtype
                        (let ((oid (getf (cddr constant) :stored-relation-literal-oid)))
                          (when oid (push oid relation-literals))))
                       (:regclass
                        (let ((relation (sql-public-relation-by-oid value (current-database))))
                          (typecase relation
                            ((or pg-class pg-index) (push value relation-literals))
                            (pg-sequence
                             (push (cons (pg-sequence-name relation) value) sequence-literals))))))))))
             *view-literal-bindings*)
    (values prepared
            (map-view-query-syntax
             (lambda (node)
               (or (gethash node *view-source-bindings*)
                   (gethash node *view-literal-bindings*)
                   node))
             syntax
             (lambda (node copy)
               (let ((binding (gethash node *view-routine-bindings*)))
                 (when binding
                   (when (and (consp binding) (integerp (car binding)))
                     (pushnew (car binding) routine-oids :test #'eql))
                   (setf (getf (cdddr copy) :view-routine-binding) binding)
                   (let ((tail (gethash node *view-routine-array-tails*)))
                     (when tail
                       (when (consp tail)
                         (setf (third copy)
                               (pack-raw-view-variadic-tail (third copy) (car tail) (cdr tail))))
                       (setf (getf (cdddr copy) :variadic) t)))))
               copy))
            (sort (remove-duplicates
                   (nconc
                    relation-literals
                    (loop for reference being the hash-values of *view-source-bindings*
                          collect (view-relation-reference-oid reference))
                    (loop for binding being the hash-values of *view-literal-bindings*
                          when (eq (first binding) :view-bound-nonsequence)
                            collect (third binding)))
                   :test #'eql)
                  #'<)
            (funcall collect-attributes prepared)
            (sort (remove-duplicates
                   (nconc sequence-literals
                          (loop for binding being the hash-values of *view-literal-bindings*
                                when (eq (first binding) :view-bound-sequence)
                                  collect (cons (second binding) (third binding))))
                   :test #'equal)
                  #'string< :key #'car)
            (sort routine-oids #'<))))

(defun analyze-view-query (query &key (context :view))
  "Return a bound SELECT and its catalog dependencies while the catalog is locked."
  (analyze-persistent-query query context #'prepare-select-internal
                            (lambda (prepared)
                              (view-query-attribute-dependencies prepared
                                                                 (eq context :sql-routine-body)))))
