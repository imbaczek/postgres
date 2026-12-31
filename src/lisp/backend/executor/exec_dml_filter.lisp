;;;; Prepare row and heap filters for target scans and cascading actions.

(in-package #:pg)

(defun fixed-heap-equality-filter (column type literal)
  "Match fixed-width payloads whose encoded equality implies SQL equality."
  (let* ((width (sql-expression-type-length type))
         (alignment (column-align column))
         (comparison
           (case type
             (:interval
              (let ((key (sql-interval-comparison-value literal)))
                (lambda (page offset)
                  (= key (sql-interval-comparison-span
                          (heap-read-int4 page (+ offset 12))
                          (heap-read-int4 page (+ offset 8))
                          (heap-read-int8 page offset))))))
             (:timetz
              ;; Equal UTC times require equal zones to compare equal.
              (let ((time (sql-timetz-microseconds literal))
                    (zone (sql-timetz-zone-west literal)))
                (lambda (page offset)
                  (and (= zone (heap-read-int4 page (+ offset 8)))
                       (= time (heap-read-int8 page offset))))))
             (:uuid
              (let ((key (sql-uuid-bytes literal)))
                (lambda (page offset)
                  (zerop (compare-octet-vector-to-span key page offset width)))))
             ((:int2 :int4 :int8 :date :time :timestamp :timestamptz :float4 :float8)
              (let* ((float-p (floatp literal))
                     ;; NaN and zero each have multiple storage encodings.
                     (bits (if float-p
                               (unless (or (sb-ext:float-nan-p literal) (zerop literal))
                                 (sql-float-bits literal type))
                               (ldb (byte (* 8 width) 0) literal)))
                     (reader (ecase width (2 #'page-u16) (4 #'page-u32) (8 #'page-u64))))
                (when bits
                  (lambda (page offset) (= bits (funcall reader page offset)))))))))
    (when comparison
      (lambda (page start limit infomask)
        (let ((offset (single-fixed-heap-tuple-offset page start limit infomask width alignment)))
          (and offset (funcall comparison page offset)))))))

(defun prepared-single-column-heap-filter (table expression)
  "Reject nonmatching single-column equality rows before deforming their values."
  (let ((columns (pg-class-columns table)))
    (when (and (direct-single-column-layout-p columns) (eq (first expression) :binop)
               (or (eq (first (third expression)) :const)
                   (eq (first (fourth expression)) :const)))
      (multiple-value-bind (attnum literal found-p) (equality-column-constant expression)
        (let* ((column (aref columns 0))
               (type (pg-column-type column)))
          (when (and found-p (= attnum 1)
                     (indexable-equality-value-p literal type))
            (let ((test
                    (case type
                      ((:text :varchar)
                       (let* ((key (string->bytes literal))
                              (matches (lambda (page start end)
                                         (and (= (length key) (- end start))
                                              (zerop (compare-octet-vector-to-span
                                                      key page start (- end start)))))))
                         (lambda (page start limit infomask)
                           (heap-single-inline-varlena-matches-p matches page start limit infomask))))
                      (:numeric
                       (when (and (or (integerp literal) (sql-decimal-p literal))
                                  (<= 0 (sql-numeric-scale literal) 63)
                                  (typep (sql-numeric-coefficient literal) 'fixnum)
                                  (not (zerop (sql-numeric-coefficient literal))))
                         (let* ((key (sql-numeric-to-varlena-payload literal))
                                (matches (lambda (page start end)
                                           (short-numeric-payload-may-match-p key page start end))))
                           (lambda (page start limit infomask)
                             (heap-single-inline-varlena-matches-p matches page start limit infomask)))))
                      (otherwise (fixed-heap-equality-filter column type literal)))))
              (when test
                (lambda (page start limit infomask)
                  (check-for-interrupts)
                  (or (/= 1 (page-u16 page (+ start +heap-tuple-natts-off+)))
                      (funcall test page start limit infomask)))))))))))

(defun prepared-row-comparison (expression)
  "Prepare a direct column-to-literal comparison for a scan qualification."
  (when (and (eq (first expression) :binop)
             (or (eq (first (third expression)) :const)
                 (eq (first (fourth expression)) :const)))
    (multiple-value-bind (attnum operator literal)
        (index-comparison-constant expression)
      (when attnum
        (let* ((slot (1- attnum))
               (column (if (eq (first (third expression)) :col)
                           (third expression) (fourth expression)))
               (type (expr-type column))
               (test (cdr (assoc operator '(("=" . =) ("<" . <) ("<=" . <=)
                                            (">" . >) (">=" . >=))
                                 :test #'string=)))
               (comparison
                 (when (indexable-equality-value-p literal type)
                   (case type
                     ((:float4 :float8) #'sql-float-compare)
                     (:uuid #'sql-uuid-compare)
                     (:timetz #'sql-timetz-compare)
                     (:numeric #'sql-numeric-compare)))))
          (flet ((strict (function)
                   (lambda (values)
                     (let ((value (aref values slot)))
                       (if (eq value +null+) +null+ (funcall function value))))))
            (cond
              ((and (integerp literal)
                    (member type '(:int2 :int4 :int8 :oid :date :time :timestamp :timestamptz)))
               (strict (lambda (value) (funcall test value literal))))
              ((and (member type '(:text :varchar)) (stringp literal) (string= operator "="))
               (strict (lambda (value) (string= value literal))))
              ((and (eq type :bool) (typep literal 'boolean) (string= operator "="))
               (strict (lambda (value) (eq value literal))))
              ((and (eq type :interval) (sql-interval-p literal))
               (let ((constant (sql-interval-comparison-value literal)))
                 (strict (lambda (value)
                           (funcall test (sql-interval-comparison-value value) constant)))))
              (comparison
               (strict (lambda (value) (funcall test (funcall comparison value literal) 0))))
              (t (lambda (values) (sql-compare operator (aref values slot) literal))))))))))

(defun prepared-temporal-row-comparison (expression)
  "Evaluate literal date or timestamp arithmetic once, at the first comparison.
Deferring evaluation preserves errors and their short-circuit behavior."
  (let* ((operator (second expression))
         (left (third expression))
         (right (fourth expression))
         (column-first-p (eq (first left) :col))
         (column (if column-first-p left right))
         (constant (if column-first-p right left)))
    (when (and (eq (first column) :col)
               (member operator '("=" "<" "<=" ">" ">=") :test #'string=)
               (eq (first constant) :binop)
               (member (second constant) '("+" "-") :test #'string=)
               (member (expr-type constant) '(:date :timestamp))
               (every (lambda (operand)
                        (and (eq (first operand) :const)
                             (member (expr-type operand)
                                     '(:date :timestamp :interval :int2 :int4 :int8))))
                      (list (third constant) (fourth constant))))
      (let ((comparison nil))
        (lambda (values)
          (unless comparison
            (let ((literal (list :const (eval-expr constant #()) :type (expr-type constant))))
              (setf comparison
                    (prepared-row-comparison
                     (if column-first-p
                         (list :binop operator column literal)
                         (list :binop operator literal column))))))
          (funcall comparison values))))))

(defun hashed-row-membership-type-p (type)
  (member type '(:int2 :int4 :int8 :date :time :timestamp :timestamptz
                 :bool :text :varchar)))

(defun prepared-row-membership (expression)
  "Build a lookup for constant IN lists where hash equality is SQL equality."
  (let* ((properties (nthcdr 4 expression))
         (left (getf properties :array-left))
         (items (getf properties :array-items))
         (type (expr-type left)))
    (when (and (eq (first left) :col) items (null (getf properties :comparisons))
               (hashed-row-membership-type-p type)
               (every (lambda (item)
                        (and (eq (first item) :const)
                             (or (eq (second item) +null+)
                                 (indexable-equality-value-p (second item) type))))
                      items))
      (let ((seen (make-hash-table :test (if (member type '(:text :varchar)) 'equal 'eql)))
            (slot (1- (second left)))
            (negated-p (fourth expression))
            (null-p nil))
        (dolist (item items)
          (if (eq (second item) +null+)
              (setf null-p t)
              (setf (gethash (second item) seen) t)))
        (lambda (values)
          (let* ((value (aref values slot))
                 (result (cond ((eq value +null+) +null+)
                               ((gethash value seen) t)
                               (null-p +null+))))
            (if negated-p (sql-3val-not result) result)))))))

(defun prepared-row-qualification (expression &optional integer-only-p)
  "Prepare pure comparisons once while keeping SQL's three-valued evaluation.
INTEGER-ONLY-P requires the batch integer qualification proof for EXPRESSION."
  (case (first expression)
    (:binop (or (prepared-row-comparison expression)
                (prepared-temporal-row-comparison expression)
                (when integer-only-p (bind-simple-scalar-expression expression :row))))
    ((:bool :const)
     (when integer-only-p
       (let ((value (second expression)))
         (lambda (values) (declare (ignore values)) value))))
    (:not
     (when integer-only-p
       (let ((evaluate (prepared-row-qualification (second expression) t)))
         (lambda (values) (sql-3val-not (funcall evaluate values))))))
    (:in (prepared-row-membership expression))
    ((:and :or)
     (bind-row-boolean-operation (first expression)
                                 (prepared-row-qualification (second expression) integer-only-p)
                                 (prepared-row-qualification (third expression) integer-only-p)))))
