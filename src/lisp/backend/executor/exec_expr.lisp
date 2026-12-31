;;;; Evaluate analyzed expressions, including subquery frames and datum origins.

(in-package #:pg)

(defun constrain-varchar-array-assignment (array typmod)
  "Apply varchar assignment length to every non-NULL element, preserving array bounds."
  (let ((elements (sql-array-elements array))
        (adjusted nil))
    (loop for item across elements for index from 1
          when (zerop (logand index 4095)) do (check-for-interrupts)
            unless (eq item +null+)
              do (let ((value (sql-varchar-assignment-value item typmod)))
                   (unless (eq item value)
                     (unless adjusted (setf adjusted (copy-seq elements)))
                     (setf (aref adjusted (1- index)) value))))
    (if adjusted
        (let ((copy (copy-sql-array array)))
          (setf (sql-array-elements copy) adjusted)
          copy)
        array)))

(defun check-bit-assignment-width (value type typmod)
  "Check the destination width without applying an explicit cast's padding or truncation."
  (unless (eq value +null+)
    (ecase type
      (:bit
       (unless (= (length value) typmod)
         (ereport "22026" "bit string length ~d does not match type bit(~d)"
                  (length value) typmod)))
      (:varbit
       (when (> (length value) typmod)
         (ereport "22001" "bit string too long for type bit varying(~d)" typmod))))))

(defun coerce-dml-assignment-value (input source target typmod &optional interval-literal-p)
  "Apply the destination's assignment rules to an input datum."
  (let ((value (pg.sql-runtime:sql-cast-value input source target
                                              (if (member target '(:varchar :varchar-array :bit :bit-array :varbit :varbit-array)) -1 typmod)
                                              interval-literal-p)))
    (cond ((eq value +null+) +null+)
          ((eq target :varchar) (sql-varchar-assignment-value value typmod))
          ((and (member target '(:bit :varbit)) (plusp typmod))
           (check-bit-assignment-width value target typmod)
           value)
          ((and (member target '(:bit-array :varbit-array)) (plusp typmod))
           (let ((element-type (sql-array-element-type target)))
             (loop for item across (sql-array-elements value)
                   for index from 0
                   when (zerop (logand index 4095)) do (check-for-interrupts)
                     do (check-bit-assignment-width item element-type typmod)))
           value)
          ((and (eq target :varchar-array) (>= typmod 4))
           (constrain-varchar-array-assignment value typmod))
          (t value))))

(defun coerce-subquery-assignment-value (expression input-value)
  (coerce-dml-assignment-value input-value (expr-type (second expression))
                               (expr-type expression) (expr-typmod expression)))

(defun eval-subquery-assignment (expression environment)
  (coerce-subquery-assignment-value expression (eval-expr (second expression) environment)))

(defun eval-in-expression (expr env)
  "Evaluate C-style array groups followed by short-circuit row comparisons."
  (let ((array-items (getf (nthcdr 4 expr) :array-items))
        (negated-p (fourth expr))
        (null-seen-p nil))
    (when array-items
      (let* ((left (eval-expr (getf (nthcdr 4 expr) :array-left) env))
             (result (if (every (lambda (item) (eq (first item) :const)) array-items)
                         (sql-in-value left array-items nil #'second)
                         (sql-in-value left (mapcar (lambda (item) (eval-expr item env)) array-items)
                                       nil))))
        (when (eq result t) (return-from eval-in-expression (not negated-p)))
        (when (eq result +null+) (setf null-seen-p t))))
    (dolist (comparison (getf (nthcdr 4 expr) :comparisons))
      (let ((result (eval-typed-sql-comparison "=" (eval-expr (first comparison) env)
                                               (eval-expr (second comparison) env)
                                               (first comparison) (second comparison))))
        (when (eq result t) (return-from eval-in-expression (not negated-p)))
        (when (eq result +null+) (setf null-seen-p t))))
    (let ((result (if null-seen-p +null+ nil)))
      (if negated-p (sql-3val-not result) result))))

(defun eval-coalesce-expression (expression environment)
  "Evaluate left to right and stop at the first SQL non-NULL, including NIL or zero."
  (dolist (argument (second expression) +null+)
    (let ((value (eval-expr argument environment)))
      (unless (eq value +null+) (return value)))))

(defun eval-nullif-expression (expression environment)
  "Evaluate each operand once, returning the first unless equality is true."
  (let* ((left (eval-expr (second expression) environment))
         (right (eval-expr (third expression) environment))
         (type (expr-type expression))
         (comparison-type (getf (cdddr expression) :comparison-left-type))
         (comparison-left (if (eq type comparison-type) left
                              (sql-cast-value left type comparison-type -1))))
    (let* ((right-type (expr-type (third expression)))
           (same (if (mixed-datetime-comparison-p comparison-type right-type)
                     (sql-strict-let ((a comparison-left) (b right))
                       (zerop (sql-mixed-datetime-compare a b comparison-type right-type)))
                     (sql-compare "=" comparison-left right))))
      (if (eq t same) +null+ left))))

(defun eval-case-expression (expression environment)
  (dolist (branch (second expression))
    (when (eq (eval-expr (first branch) environment) t)
      (return-from eval-case-expression (eval-expr (second branch) environment))))
  (eval-expr (third expression) environment))

(defvar +subquery-frame-origins-key+ (gensym "SUBQUERY-FRAME-ORIGINS-"))

(defvar +subquery-frame-presence-key+ (gensym "SUBQUERY-FRAME-PRESENCE-"))

(defun make-subquery-parameter-frame (environment &key copy-p (capture-p t))
  ;; COPY-P detaches the environment; otherwise the frame borrows it.
  ;; Presence is always detached, or known empty when CAPTURE-P is false.
  (let ((frame (cons (if copy-p
                         (map 'vector #'copy-query-datum environment)
                         environment)
                     (make-hash-table :test #'eq))))
    (setf (gethash +subquery-frame-presence-key+ (cdr frame))
          (if capture-p (copy-seq *query-row-presence*) #()))
    (when (and capture-p *datum-origin-capture*)
      (setf (gethash +subquery-frame-origins-key+ (cdr frame))
            (when *query-row-origins*
              (map 'vector #'copy-owned-datum-origin *query-row-origins*))))
    frame))

(defun eval-outer-reference (expression &optional with-origin)
  ;; Both evaluation paths use the outer frame's origins and presence, rather
  ;; than the metadata of the row currently executing the subquery.
  (let* ((depth (second expression))
         (frame (nth (1- depth) *subquery-outer-frames*))
         (*subquery-outer-frames* (nthcdr depth *subquery-outer-frames*)))
    (unless frame (error "Missing outer query parameter frame"))
    (let ((*query-row-presence* (gethash +subquery-frame-presence-key+ (cdr frame)))
          (*query-row-origins* (gethash +subquery-frame-origins-key+ (cdr frame))))
      (if with-origin
          (eval-expr-with-origin (third expression) (car frame) *query-row-origins*)
          (eval-expr (third expression) (car frame))))))

(defun datum-origin-coercion-compatible-p (source-type source-typmod target-type target-typmod)
  "Match PostgreSQL's binary relabel and varchar/numeric typmod support rules."
  (cond ((and (member source-type '(:text :varchar)) (member target-type '(:text :varchar)))
         (or (eq target-type :text) (< target-typmod 0)
             (and (>= source-typmod 0) (<= source-typmod target-typmod))))
        ((and (eq source-type :numeric) (eq target-type :numeric))
         (or (< target-typmod 4)
             (and (>= source-typmod 4)
                  (multiple-value-bind (source-precision source-scale)
                      (sql-numeric-typmod-components source-typmod)
                    (multiple-value-bind (target-precision target-scale)
                        (sql-numeric-typmod-components target-typmod)
                      (and (= source-scale target-scale) (<= source-precision target-precision)))))))
        (t (and (eq source-type target-type) (= source-typmod target-typmod)))))

(defun eval-expr-with-origin (expression environment origins)
  "Evaluate once, returning a logical value and any preserved physical origin.
Direct column and scalar subquery references, compatible relabels and casts,
and the selected CASE or COALESCE branch retain origin. Other computations clear it."
  (case (first expression)
    (:col
     (let ((value (eval-expr expression environment))
           (slot (1- (second expression))))
       (values value (and origins (< -1 slot (length origins))
                          (not (eq value +null+)) (aref origins slot)))))
    (:cast
     (let ((argument (second expression)))
       (multiple-value-bind (raw origin) (eval-expr-with-origin argument environment origins)
         (let* ((type (expr-type expression))
                (typmod (expr-typmod expression))
                (value (sql-cast-value raw (expr-type argument) type typmod))
                (column (and origin (make-pg-column :type type :typmod typmod))))
           (values value
                   (and origin
                        (datum-origin-coercion-compatible-p (expr-type argument) (expr-typmod argument) type typmod)
                        (equalp (aref (nth-value 2 (heap-tuple-layout (vector raw) (vector column))) 0)
                                (aref (nth-value 2 (heap-tuple-layout (vector value) (vector column))) 0))
                        origin))))))
    (:subplan
     (let ((*query-row-origins* origins))
       (eval-sublink-result expression environment)))
    (:outer-ref (eval-outer-reference expression t))
    (:join-coalesce
     (multiple-value-bind (value origin) (eval-expr-with-origin (second expression) environment origins)
       (if (eq value +null+)
           (eval-expr-with-origin (third expression) environment origins)
           (values value origin))))
    (:join-relabel
     (eval-expr-with-origin (second expression) environment origins))
    (:coalesce
     (dolist (argument (second expression) (values +null+ nil))
       (multiple-value-bind (value origin) (eval-expr-with-origin argument environment origins)
         (unless (eq value +null+) (return (values value origin))))))
    (:simple-case
     (let ((*simple-case-value* (eval-expr (second expression) environment)))
       (eval-expr-with-origin (third expression) environment origins)))
    (:case
        (dolist (branch (second expression))
          (when (eq (eval-expr (first branch) environment) t)
            (return-from eval-expr-with-origin
              (eval-expr-with-origin (second branch) environment origins))))
      (eval-expr-with-origin (third expression) environment origins))
    (otherwise (values (eval-expr expression environment) nil))))

(defun eval-any-expression (expression environment)
  "Match C ScalarArrayOp's ANY/ALL identity, short circuit and NULL semantics."
  (let* ((operator (second expression))
         (left (eval-expr (third expression) environment))
         (array (eval-expr (fourth expression) environment))
         (all-p (eq (first expression) :all))
         (indeterminate-p (getf (cddddr expression) :indeterminate-collation-p))
         (left-type (expr-type (third expression)))
         (element-type (getf (cddddr expression) :element-target))
         (mixed-datetime-p (mixed-datetime-comparison-p left-type element-type))
         (null-seen nil))
    (when (eq array +null+) (return-from eval-any-expression +null+))
    (when (sql-array-p array) (setf array (sql-array-elements array)))
    ;; Convert the complete array before comparison, as C's array input does:
    ;; a decisive first element cannot hide an invalid later input value.
    (unless mixed-datetime-p
      (setf array (map 'vector
                       (lambda (element)
                         (sql-cast-value element (getf (cddddr expression) :element-source)
                                         element-type -1))
                       array)))
    (loop for value across array
          for result = (progn
                         (when (and indeterminate-p (not (or (eq left +null+) (eq value +null+))))
                           (report-indeterminate-comparison-collation (second expression)))
                         (if mixed-datetime-p
                             (sql-strict-let ((a left) (b value))
                               (sql-compare operator
                                            (sql-mixed-datetime-compare a b left-type element-type)
                                            0))
                             (sql-compare operator left value)))
          do (when (eq result (not all-p)) (return-from eval-any-expression result))
             (when (eq result +null+) (setf null-seen t)))
    (if null-seen +null+ all-p)))

(defun eval-typed-sql-comparison (operator left right left-expression right-expression)
  "Use operand types when runtime representations are shared between SQL types."
  (let ((left-type (expr-type left-expression))
        (right-type (expr-type right-expression)))
    (cond
      ((and (eq left-type :aclitem) (eq right-type :aclitem))
       (sql-strict-let ((a left) (b right))
         (sql-aclitem-equal-p a b)))
      ((mixed-datetime-comparison-p left-type right-type)
       (sql-strict-let ((a left) (b right))
         (sql-compare operator (sql-mixed-datetime-compare a b left-type right-type) 0)))
      (t (sql-compare operator left right)))))

(defun eval-binop-expression (expr env)
  (let ((op (second expr))
        (l (eval-expr (third expr) env))
        (r (eval-expr (fourth expr) env)))
    (when (and (eq (first expr) :indeterminate-comparison)
               (not (or (eq l +null+) (eq r +null+))))
      (cond ((and (sql-array-p l) (sql-array-p r))
             (cond ((member op '("=" "<>") :test #'string=)
                    (return-from eval-binop-expression (sql-array-equality l r op t)))
                   ((distinctness-operator-p op)
                    (let ((same (sql-array-equality l r "=" t)))
                      (return-from eval-binop-expression
                        (if (string= op "IS DISTINCT FROM") (not same) same))))
                   (t (check-indeterminate-array-ordering l r op))))
            (t (report-indeterminate-comparison-collation op))))
    (let ((type (scalar-arithmetic-type expr)))
      (case type
        ((:int2 :int4 :int8)
         (return-from eval-binop-expression
           (sql-cast-value (sql-arith op l r) type type -1)))
        (:numeric
         (return-from eval-binop-expression
           (sql-strict-let ((a l) (b r)) (sql-numeric-arithmetic op a b))))
        ((:float4 :float8)
         (return-from eval-binop-expression
           (sql-strict-let ((a l) (b r)) (sql-float-arithmetic op a b))))))
    (when (distinctness-operator-p op)
      (let ((same (if (or (eq l +null+) (eq r +null+))
                      (eq l r)
                      (eval-typed-sql-comparison "=" l r (third expr) (fourth expr)))))
        (return-from eval-binop-expression
          (if (string= op "IS DISTINCT FROM") (not same) same))))
    (if (or (pattern-comparison-operator-p op) (member op '("=" "<>" "<" "<=" ">" ">=") :test #'string=))
        (eval-typed-sql-comparison op l r (third expr) (fourth expr))
        (let ((value (cond ((or (eq l +null+) (eq r +null+)) +null+)
                           ((and (eq (expr-type (third expr)) :inet)
                                 (member op '("<<" "<<=" ">>" ">>=" "&&") :test #'string=))
                            (sql-inet-predicate op l r))
                           ((and (eq (expr-type (third expr)) :pg-lsn)
                                 (eq (expr-type (fourth expr)) :pg-lsn))
                            (sql-wal-lsn-diff l r))
                           ((eq (expr-type expr) :pg-lsn)
                            (if (eq (expr-type (third expr)) :pg-lsn)
                                (sql-pg-lsn-offset op l r)
                                (sql-pg-lsn-offset op r l)))
                           ((and (string= op "-") (eq (expr-type (third expr)) :inet))
                            (if (eq (expr-type expr) :inet)
                                (sql-inet-subtract-offset l r)
                                (sql-inet-distance l r)))
                           ((and (string= op "+") (eq (expr-type expr) :inet))
                            (if (eq (expr-type (third expr)) :inet)
                                (sql-inet-offset l r)
                                (sql-inet-offset r l)))
                           ((and (eq (expr-type expr) :inet) (member op '("&" "|") :test #'string=))
                            (sql-inet-bitwise op l r))
                           ((and (eq (expr-type (third expr)) :aclitem-array)
                                 (eq (expr-type (fourth expr)) :aclitem)
                                 (member op '("+" "-" "@>") :test #'string=))
                            (cond ((string= op "+") (sql-acl-insert l r))
                                  ((string= op "-") (sql-acl-remove l r))
                                  (t (sql-acl-contains-p l r))))
                           ((and (sql-array-p l) (member op '("@>" "<@" "&&") :test #'string=))
                            (sql-array-predicate op l r
                                                 (getf (cddddr expr) :indeterminate-collation-p)))
                           ((member op '("@>" "<@" "?" "?|" "?&") :test #'string=)
                            (sql-jsonb-predicate op l r))
                           ((string= op "#-") (sql-jsonb-delete-path l r))
                           ((and (string= op "-") (eq (expr-type (third expr)) :jsonb))
                            (sql-jsonb-delete l r (case (expr-type (fourth expr))
                                                    (:int4 :index) (:text-array :keys) (otherwise :key))))
                           ((member op '("#>" "#>>") :test #'string=)
                            (sql-json-path-extract
                             l (if (sql-array-p r) (sql-array-elements r) r)
                             (eq (expr-type (third expr)) :jsonb)
                             (string= op "#>>")))
                           ((member op '("->" "->>") :test #'string=)
                            (if (eq (expr-type (third expr)) :json)
                                (sql-json-extract l r (string= op "->>"))
                                (sql-jsonb-extract l r (string= op "->>"))))
                           ((or (member (expr-type (third expr)) '(:time :timetz :timestamp :timestamptz :interval))
                                (member (expr-type (fourth expr)) '(:time :timetz :timestamp :timestamptz :interval)))
                            (sql-temporal-arithmetic op l r (expr-type (third expr)) (expr-type (fourth expr))
                                                     #'sql-session-timezone))
                           ((or (eq (expr-type (third expr)) :date) (eq (expr-type (fourth expr)) :date))
                            (sql-date-arithmetic op l r (expr-type (third expr)) (expr-type (fourth expr))))
                           ((member op '("&" "|" "#" "<<" ">>") :test #'string=)
                            (if (eq (expr-type expr) :bit)
                                (if (member op '("<<" ">>") :test #'string=)
                                    (sql-bit-shift l r (string= op "<<"))
                                    (sql-bitwise-logical op l r))
                                (sql-integer-bitwise op l r (expr-type expr))))
                           ((string= op "^")
                            (if (eq (expr-type expr) :numeric)
                                (sql-numeric-power l r) (sql-float-power l r)))
                           ((eq (expr-type expr) :numeric) (sql-numeric-arithmetic op l r))
                           ((member (expr-type expr) '(:float4 :float8)) (sql-float-arithmetic op l r))
                           (t (sql-arith op l r)))))
          (if (member (expr-type expr) '(:int2 :int4 :int8))
              (sql-cast-value value (expr-type expr) (expr-type expr) -1) value)))))

(defun eval-whole-row-expression (expression environment)
  ;; A missing outer-join source is SQL NULL, even when a present source could
  ;; produce an all-NULL or zero-field record.  Unknown presence is an error.
  (unless (simple-vector-p *query-row-presence*)
    (ereport "XX000" "whole-row evaluation requires source presence metadata"))
  (if (find (second expression) *query-row-presence* :test #'eql)
      (make-sql-record
       :fields (getf (cdddr expression) :fields)
       :values (map 'vector (lambda (field) (eval-expr field environment))
                    (third expression)))
      +null+))

(defun eval-null-test (expression environment)
  ;; Row NULL tests inspect immediate fields only, not fields of nested rows.
  (let ((value (eval-expr (second expression) environment))
        (negated-p (third expression)))
    (cond
      ((eq value +null+) (not negated-p))
      ((sql-record-p value)
       (every (lambda (field)
                (if negated-p (not (eq field +null+)) (eq field +null+)))
              (sql-record-values value)))
      (t (not (null negated-p))))))

(defun eval-row-order (expression environment)
  "Stop at the first unequal or NULL pair, evaluating each reached operand once."
  (let ((operator (second expression)))
    (loop for left in (third expression) for right in (fourth expression)
          for flags = (getf (cddddr expression) :indeterminate-fields) then (cdr flags)
          for a = (eval-expr left environment)
          for b = (eval-expr right environment)
          do (when (or (eq a +null+) (eq b +null+))
               (return-from eval-row-order +null+))
             (when (car flags)
               (if (and (sql-array-p a) (sql-array-p b))
                   (check-indeterminate-array-ordering a b operator)
                   (report-indeterminate-comparison-collation operator)))
             (check-sql-array-ordering a b)
             (let* ((left-type (expr-type left))
                    (right-type (expr-type right))
                    (comparison (if (mixed-datetime-comparison-p left-type right-type)
                                    (sql-mixed-datetime-compare a b left-type right-type)
                                    (compare-3way a b))))
               (unless (zerop comparison)
                 (return-from eval-row-order (sql-compare operator comparison 0)))))
    (sql-compare operator 0 0)))

(defun json-predicate-text-kind (text)
  (let ((start (position-if-not (lambda (c) (find c '(#\Space #\Tab #\Newline #\Return)))
                                text)))
    (when start
      (case (char text start)
        (#\{ :object)
        (#\[ :array)
        (otherwise :scalar)))))

(defun json-predicate-bytea-text (bytes)
  (when (find 0 bytes)
    (ereport "22021" "invalid byte sequence for encoding UTF8"))
  (handler-case (bytes->string bytes)
    (sb-int:character-decoding-error ()
      (ereport "22021" "invalid byte sequence for encoding UTF8"))))

(defun eval-json-predicate (expression environment)
  (let* ((input (second expression))
         (value (eval-expr input environment))
         (kind (third expression))
         (unique-keys-p (fourth expression))
         (type (expr-type input)))
    (cond
      ((eq value +null+) +null+)
      ((eq type :jsonb)
       (let ((root (sql-jsonb-value value)))
         (or (eq kind :any)
             (eq kind (cond ((jsonb-object-value-p root) :object)
                            ((and (vectorp root) (not (stringp root))) :array)
                            (t :scalar))))))
      (t
       (let ((text (if (eq type :bytea) (json-predicate-bytea-text value) value)))
         (and (or (eq kind :any) (eq kind (json-predicate-text-kind text)))
              (or (and (eq type :json) (not unique-keys-p))
                  (handler-case (progn (sql-json-input text :unique-keys-p unique-keys-p) t)
                    (pg-error (condition)
                      (unless (member (pg-error-sqlstate condition) '("22P02" "22P05")
                                      :test #'string=)
                        (error condition))
                      nil)))))))))

(defun eval-tableoid (expr)
  "An absent source is a null-extended row. A negative OID immediately
after the positive source ID records the leaf that produced a parent row."
  (let ((presence *query-row-presence*))
    (unless (simple-vector-p presence)
      (ereport "XX000" "tableoid evaluation requires source presence metadata"))
    (let ((slot (position (second expr) presence)))
      (cond ((null slot) +null+)
            ((and (< (1+ slot) (length presence)) (minusp (svref presence (1+ slot))))
             (- (svref presence (1+ slot))))
            (t (getf (cddr expr) :table-oid))))))

(defun eval-expr (expr env)
  (case (first expr)
    (:parameter (query-parameter-slot (second expr) *query-parameter-values*))
    (:subplan (eval-sublink-result expr env))
    (:assignment (eval-subquery-assignment expr env))
    (:subquery-output *subquery-output-value*)
    (:outer-ref (eval-outer-reference expr))
    ((:const :scalar-array-const) (second expr))
    (:coalesce (eval-coalesce-expression expr env))
    (:nullif (eval-nullif-expression expr env))
    (:case (eval-case-expression expr env))
    (:simple-case
     (let ((*simple-case-value* (eval-expr (second expr) env)))
       (eval-case-expression (third expr) env)))
    (:case-test *simple-case-value*)
    ((:any :all) (eval-any-expression expr env))
    (:array-length (eval-array-length expr env))
    (:cast (sql-cast-value (eval-expr (second expr) env)
                           (expr-type (second expr)) (expr-type expr) (expr-typmod expr)))
    (:bool (second expr))
    (:row-order (eval-row-order expr env))
    (:row-constructor
     (make-sql-record
      :fields (getf (cddr expr) :fields)
      :values (map 'vector (lambda (field) (eval-expr field env)) (second expr))))
    (:whole-row (eval-whole-row-expression expr env))
    (:tableoid (eval-tableoid expr))
    (:array (eval-array-constructor expr env))
    (:array-subscript (eval-array-subscript expr env))
    (:array-slice (eval-array-slice expr env))
    (:array-assign
     (if (eq (expr-type expr) :jsonb)
         (eval-jsonb-subscript-assignment expr env)
         (eval-array-assignment expr env)))
    (:array-slice-assign (eval-array-slice-assignment expr env))
    (:record-field
     (let ((record (eval-expr (second expr) env)))
       (if (eq record +null+) +null+ (aref (sql-record-values record) (third expr)))))
    (:col
     (unless env
       (ereport "42703" "column does not exist in this context"))
     (aref env (1- (second expr))))
    (:join-coalesce
     (let ((left (eval-expr (second expr) env)))
       (if (eq left +null+)
           (eval-expr (third expr) env)
           left)))
    (:join-relabel
     (eval-expr (second expr) env))
    (:concat
     (let ((type (expr-type expr)))
       (if (sql-array-element-type type)
           (sql-concatenate-arrays (eval-expr (second expr) env) (eval-expr (third expr) env))
           (sql-strict-let ((left (eval-expr (second expr) env))
                            (right (eval-expr (third expr) env)))
             (case type
               (:bytea (sql-bytea-concat left right))
               (:varbit (sql-bit-concat left right))
               (:jsonb (sql-jsonb-concat left right))
               (otherwise (sql-text-concat left right)))))))
    ((:binop :indeterminate-comparison) (eval-binop-expression expr env))
    (:unary
     (sql-strict-let ((value (eval-expr (third expr) env)))
       (cond
         ((string= (second expr) "+") value)
         ((string= (second expr) "~")
          (case (expr-type expr)
            (:bit (sql-bit-complement value))
            (:inet (sql-inet-complement value))
            (otherwise (lognot value))))
         ((member (second expr) '("@" "|/" "||/") :test #'string=)
          (eval-func (cond ((string= (second expr) "@") "abs")
                           ((string= (second expr) "|/") "sqrt")
                           (t "cbrt"))
                     (list value) (third expr)))
         ((string= (second expr) "-")
          (sql-negate-value (expr-type expr) value))
         (t (ereport "42883" "unsupported unary operator ~a"
                     (second expr))))))
    (:and
     (let ((left (eval-expr (second expr) env)))
       (if (null left) nil
           (sql-3val-and left (eval-expr (third expr) env)))))
    (:or
     (let ((left (eval-expr (second expr) env)))
       (if (eq left t) t
           (sql-3val-or left (eval-expr (third expr) env)))))
    (:not (sql-3val-not (eval-expr (second expr) env)))
    (:in (eval-in-expression expr env))
    (:is-null (eval-null-test expr env))
    (:is-json (eval-json-predicate expr env))
    (:is-bool
     (let ((v (eval-expr (second expr) env))
           (want (fourth expr))
           (neg (third expr)))
       (let ((result (cond ((eq want :unknown) (eq v +null+))
                           ((eq v +null+) nil)
                           ((eq v t) (eq want t))
                           (t (eq want nil)))))
         (if neg (not result) result))))
    (:func (eval-function-expression expr env))
    (t
     (ereport "XX000" "cannot evaluate expression ~a" expr))))
