;;;; exec_select_scope.lisp -- SELECT relation namespaces and JOIN USING resolution.

(in-package #:pg)

(defun select-relation-initial-scope (relation)
  "Construct the first FROM namespace from one relation's columns and width."
  (make-select-scope :relations (list relation)
                     :system-column-relations (list relation)
                     :columns (select-relation-columns relation)
                     :width (select-relation-width relation)))

(defun make-base-select-scope (name alias table &optional whole-row-table)
  (select-relation-initial-scope
   (make-select-relation :name (sql-relation-base-name name) :alias alias
                         :identity (make-select-source-identity)
                         :table table :whole-row-table whole-row-table :offset 0
                         :width (length (pg-class-columns table)))))

(defun extend-select-scope (scope relation)
  (let* ((qualifier (select-relation-qualifier relation))
         (duplicate
           (and qualifier
                (find qualifier (select-scope-relations scope)
                      :key #'select-relation-qualifier
                      :test (lambda (a b) (and b (string= a b)))))))
    (when duplicate
      (ereport "42712" "table name \"~a\" specified more than once"
               qualifier))
    (make-select-scope
     :relations (append (select-scope-relations scope) (list relation))
     :system-column-relations (append (select-scope-system-column-relations scope) (list relation))
     :columns (append (select-scope-columns scope)
                      (select-relation-columns relation))
     :width (+ (select-scope-width scope) (select-relation-width relation)))))

(defun visible-column-by-name (columns name)
  (let ((matches (remove-if-not
                  (lambda (column)
                    (string= name (select-column-name column)))
                  columns)))
    (cond
      ((null matches)
       (ereport "42703" "column \"~a\" specified in USING clause does not exist"
                name))
      ((rest matches)
       (ereport "42702" "column reference \"~a\" is ambiguous" name))
      (t (first matches)))))

(defun common-using-type (left-type right-type name)
  (cond
    ((eq left-type right-type) left-type)
    ((mixed-datetime-comparison-p left-type right-type)
     (if (or (eq left-type :timestamptz) (eq right-type :timestamptz))
         :timestamptz
         :timestamp))
    ((and (member left-type '(:int2 :int4 :int8 :numeric :float4 :float8))
          (member right-type '(:int2 :int4 :int8 :numeric :float4 :float8))
          (or (member left-type '(:float4 :float8)) (member right-type '(:float4 :float8))))
     (if (or (eq left-type :float8) (eq right-type :float8)) :float8 :float4))
    ((and (member left-type '(:int2 :int4 :int8 :numeric))
          (member right-type '(:int2 :int4 :int8 :numeric))
          (or (eq left-type :numeric) (eq right-type :numeric)))
     :numeric)
    ((and (member left-type '(:int2 :int4 :int8))
          (member right-type '(:int2 :int4 :int8)))
     (if (or (eq left-type :int8) (eq right-type :int8)) :int8 :int4))
    (t
     (ereport "42804" "JOIN/USING types ~a and ~a cannot be matched for column ~a"
              left-type right-type name))))

(defun common-using-typmod (left right common-type)
  (if (and (eq (select-column-type left) common-type)
           (eq (select-column-type right) common-type)
           (= (select-column-typmod left) (select-column-typmod right)))
      (select-column-typmod left)
      -1))

(defun using-column-expression (column type typmod)
  (let ((expr (select-column-expr column)))
    (if (and (eq (select-column-type column) type)
             (= (select-column-typmod column) typmod))
        expr
        (if (and (not (eq (select-column-type column) type))
                 (or (member type '(:float4 :float8))
                     (mixed-datetime-comparison-p (select-column-type column) type)))
            (list :cast expr :type type :typmod typmod)
            (list :join-relabel expr :type type :typmod typmod)))))

(defun using-column-pairs (left-columns right-columns names)
  (when (null names)
    (ereport "42601" "USING requires at least one column"))
  (let ((seen '()))
    (loop for name in names
          collect
          (progn
            (when (member name seen :test #'string=)
              (ereport "42701" "column \"~a\" specified more than once in USING clause"
                       name))
            (push name seen)
            (let* ((left (visible-column-by-name left-columns name))
                   (right (visible-column-by-name right-columns name))
                   (type (common-using-type (select-column-type left)
                                            (select-column-type right)
                                            name)))
              (list :left left :right right :type type
                    :typmod (common-using-typmod left right type)))))))

(defun using-join-qual (pairs)
  (let ((equalities
          (mapcar (lambda (pair)
                    (let ((operands (analyze-comparison-operands
                                     (select-column-expr (getf pair :left))
                                     (select-column-expr (getf pair :right))
                                     "=" t)))
                      (list :binop "=" (first operands) (second operands) :type :bool :typmod -1)))
                  pairs)))
    (conjoin-quals equalities)))

(defun using-output-column (name pair join-type)
  (let* ((left (getf pair :left))
         (right (getf pair :right))
         (type (getf pair :type))
         (typmod (getf pair :typmod))
         ;; C's buildMergedJoinVar relabels only inputs whose type or typmod
         ;; differs from the common output. Keep plain Vars plain so origin
         ;; metadata remains available when the selected side needs no cast.
         (left-expr (using-column-expression left type typmod))
         (right-expr (using-column-expression right type typmod))
         (expr (case join-type
                 (:right right-expr)
                 (:full (list :join-coalesce left-expr right-expr
                              :type type :typmod typmod))
                 (:inner (cond ((eq (first left-expr) :col) left-expr)
                               ((eq (first right-expr) :col) right-expr)
                               (t left-expr)))
                 (t left-expr))))
    (make-select-column
     :name name :expr expr :type type :typmod typmod
     ;; PostgreSQL does not mark a merged JOIN USING alias as a direct
     ;; reference unless the selected expression remains a plain base Var.
     :table-oid (if (eq (first expr) :col) (or (getf expr :table-oid) 0) 0)
     :attnum (if (eq (first expr) :col)
                 (or (getf expr :attnum) (second expr))
                 0))))

(defun using-output-columns (left-columns right-columns names pairs join-type)
  (append
   (loop for name in names
         for pair in pairs
         collect (using-output-column name pair join-type))
   (remove-if (lambda (column)
                (member (select-column-name column) names :test #'string=))
              left-columns)
   (remove-if (lambda (column)
                (member (select-column-name column) names :test #'string=))
              right-columns)))

(defvar *reuse-prepared-select-relation-locks-p* nil)

(defun prepared-virtual-relation-reads-held-p (bindings)
  "Check saved virtual source opens against this transaction's access history."
  (every (lambda (oid)
           (and *backend* (member oid (backend-virtual-relation-reads *backend*) :test #'eql)))
         (prepared-routine-bindings-virtual-relation-reads bindings)))

(defun select-virtual-relation-oid (table)
  (when (or (sql-system-relation-p table) (pg-class-view-definition table))
    (pg-class-oid table)))

(defun transaction-select-relation-held-p (table)
  (let ((oid (select-virtual-relation-oid table)))
    (if oid
        (and *backend* (member oid (backend-virtual-relation-reads *backend*) :test #'eql))
        (transaction-relation-access-held-p (table-admission-node table)))))

(defun open-select-relation (table)
  "Accept pending changes at a query source open and remember virtual read ownership."
  (unless (and *reuse-prepared-select-relation-locks-p* table
               (transaction-select-relation-held-p table))
    (accept-relation-catalog-changes))
  (let ((oid (and table (select-virtual-relation-oid table))))
    (when oid
      (when (and *backend* (eq (backend-state *backend*) :in-progress))
        (pushnew oid (backend-virtual-relation-reads *backend*) :test #'eql))
      (when *prepared-routine-bindings*
        (pushnew oid (prepared-routine-bindings-virtual-relation-reads *prepared-routine-bindings*)
                 :test #'eql))))
  table)

(defun select-table-or-error (name)
  (multiple-value-bind (table other) (lookup-sql-relation name)
    (or (open-select-relation table)
        (typecase other
          (pg-index (ereport "42809" "cannot open relation \"~a\"" (pg-index-name other)))
          (pg-sequence (ereport "0A000" "direct sequence scans are not supported"))
          (t (missing-sql-relation name))))))

(defun select-virtual-row-source (table)
  (sql-system-row-source table))

(defun make-select-relation-spec (name alias table offset)
  (let ((row-source (select-virtual-row-source table)))
    (list :name (sql-relation-base-name name) :alias alias :table table
          :columns (pg-class-columns table)
          :offset offset
          :width (length (pg-class-columns table))
          :virtual-p (not (null (or row-source (pg-class-partitioning table))))
          :row-source row-source)))

(defun prepared-query-lateral-reference-p (prepared &optional (reference-p (constantly t)))
  ;; Include references in unused CTEs: join legality is an analysis property,
  ;; even when the referenced producer will never execute.
  (visit-prepared-query-expressions
   (lambda (form depth)
     (when (and (eq (first form) :outer-ref) (= (second form) (1+ depth))
                (funcall reference-p (third form)))
       (return-from prepared-query-lateral-reference-p t)))
   prepared)
  nil)
