;;;; Specialize comparisons and array, JSONB and text predicates at scan open.

(in-package #:pg)

(defun scalar-scan-comparator (type)
  "Select a comparator for values whose SQL type is established by the scan."
  (case type
    ((:int2 :int4 :int8 :oid :oid8 :date :time :timestamp :timestamptz)
     (lambda (left right)
       (declare (type integer left right))
       (cond ((< left right) -1) ((> left right) 1) (t 0))))
    ((:text :varchar :name) #'sql-string-compare)
    ((:float4 :float8 :numeric :uuid :timetz :interval) #'compare-3way)))

(defun make-octet-span-comparison (literal accept &optional utf8-p)
  "Compare a page span to LITERAL. For text, LITERAL is valid UTF-8.
Validate the unmatched suffix before reporting a handled comparison."
  (declare (type (simple-array (unsigned-byte 8) (*)) literal))
  (let ((length (length literal)))
    (declare (type fixnum length))
    (lambda (page start end)
      (declare (type (simple-array (unsigned-byte 8) (*)) page)
               (type fixnum start end)
               (optimize (speed 3)))
      (let* ((span (the fixnum (- end start)))
             (prefix #+(or x86-64 arm64)
                     (let ((common (min span length)))
                       (if (>= common 32) (equal-packed-word-prefix literal page start common) 0))
                     #-(or x86-64 arm64) 0))
        (declare (type fixnum prefix))
        (when (or (not utf8-p)
                  ;; A matching word can end inside a scalar. Revalidate
                  ;; that scalar from its lead byte, even on a short page.
                  (%utf8-span-valid-p page (+ start (utf8-prefix-boundary literal prefix)) end))
          (values
           (funcall accept
                    (loop for index fixnum from (+ start prefix) below end
                          for position fixnum from prefix below length
                          for difference fixnum = (- (aref page index) (aref literal position))
                          unless (zerop difference) return difference
                            finally (return (- span length))))
           t))))))

(defun make-uuid-span-comparison (literal accept)
  "Compare a validated sixteen-byte heap span with a UUID's owned octets.
Check the first byte before loading words, which skip shared UUID prefixes."
  (declare (type (simple-array (unsigned-byte 8) (16)) literal))
  #+x86-64
  (let ((head (aref literal 0)))
    (sb-sys:with-pinned-objects (literal)
      (let* ((sap (sb-sys:vector-sap literal))
             (key-first (sb-sys:sap-ref-64 sap 0))
             (key-last (sb-sys:sap-ref-64 sap 8)))
        (declare (type (unsigned-byte 64) key-first key-last)
                 (type (unsigned-byte 8) head)
                 (optimize (speed 3) (safety 1)))
        (flet ((compare-word (a b)
                 (declare (type (unsigned-byte 64) a b))
                 (let ((difference (logxor a b)))
                   (if (zerop difference)
                       0
                       ;; XOR with the predecessor marks the first differing bit
                       ;; and every lower bit. Round its position down to a byte.
                       (let* ((bits (logxor difference (1- difference)))
                              (offset (logand (1- (logcount bits)) -8)))
                         (- (ldb (byte 8 offset) a) (ldb (byte 8 offset) b)))))))
          (declare (inline compare-word))
          (lambda (page start end)
            (declare (ignore end)
                     (type (simple-array (unsigned-byte 8) (*)) page)
                     (type fixnum start))
            (let ((lead (- (aref page start) head)))
              (funcall accept
                       (if (zerop lead)
                           (sb-sys:with-pinned-objects (page)
                             (let* ((sap (sb-sys:vector-sap page))
                                    (first (compare-word (sb-sys:sap-ref-64 sap start) key-first)))
                               (if (zerop first)
                                   (compare-word (sb-sys:sap-ref-64 sap (the fixnum (+ start 8))) key-last)
                                   first)))
                           lead))))))))
  #-x86-64
  (make-octet-span-comparison literal accept))

(defun make-text-filter-comparison (constant accept)
  "UTF-8 byte order agrees with SQL-STRING-COMPARE on valid scalar sequences."
  (when (stringp constant)
    (make-text-span-comparison (make-octet-span-comparison (string->bytes constant) accept t))))

(defun array-span-member-p (probe type page data end)
  "Search a validated span of packed non-NULL array elements.
SQL-ARRAY-READ-FIXED-ELEMENT boxes large int8s and copies UUIDs. Compare
integer words directly, splitting int8 so neither half needs a bignum."
  (declare (type fixnum data end)
           (inline page-u16 page-u32)
           (optimize (speed 3) (safety 1)))
  (ecase type
    (:int2
     (let ((key (ldb (byte 16 0) probe)))
       (loop for i fixnum from data below end by 2 thereis (= key (page-u16 page i)))))
    (:int4
     (let ((key (ldb (byte 32 0) probe)))
       (loop for i fixnum from data below end by 4 thereis (= key (page-u32 page i)))))
    (:int8
     (let ((lo (ldb (byte 32 0) probe))
           (hi (ldb (byte 32 32) probe)))
       (loop for i fixnum from data below end by 8
               thereis (and (= lo (page-u32 page i))
                            (= hi (page-u32 page (+ i 4)))))))
    (:uuid
     (let ((key (sql-uuid-bytes probe)))
       (loop for i fixnum from data below end by +sql-uuid-size+
               thereis (zerop (compare-octet-vector-to-span key page i +sql-uuid-size+)))))))

(defun make-array-span-test (array overlap-p)
  "Apply array_contain_compare's strict NULL semantics to packed elements."
  (let ((type (sql-array-element-type-id array))
        (probes (sql-array-elements array)))
    (lambda (page start end)
      (let ((data (sql-array-payload-layout page start end type nil)))
        (loop for probe across probes for i from 1
              when (zerop (logand i 4095)) do (check-for-interrupts)
                when (eq overlap-p (and (not (eq probe +null+))
                                        (array-span-member-p probe type page data end)))
                  return overlap-p
              finally (return (not overlap-p)))))))

(defun make-array-column-filter (qual heap-filter-p)
  "Use the stored array as the superset and retain ordinary decoding for TOAST."
  (let* ((operator (second qual))
         (reversed (eq (first (fourth qual)) :col))
         (column (if reversed (fourth qual) (third qual)))
         (literal (if reversed (third qual) (fourth qual)))
         (overlap-p (string= operator "&&"))
         (array (and (eq (first literal) :const) (second literal))))
    (when (and (or overlap-p (string= operator (if reversed "<@" "@>")))
               (eq (first column) :col) (sql-array-p array)
               (member (sql-array-element-type-id array) '(:int2 :int4 :int8 :uuid))
               (eq (expr-type column) (expr-type literal)))
      (let ((slot (1- (second column))))
        (flet ((accept (value)
                 (and (not (eq value +null+))
                      (sql-array-predicate (if overlap-p "&&" "@>") value array))))
          (values (lambda (row) (accept (aref row slot))) slot #'accept
                  (when heap-filter-p (make-array-span-test array overlap-p))))))))

(defun bound-outer-scan-column-p (expression)
  "Recognize a plain reference into the frame owned by this subquery scan."
  (let ((column (immediate-outer-column expression)))
    (and column (vectorp (caar *subquery-outer-frames*))
         (<= 1 (second column) (length (caar *subquery-outer-frames*))))))

(defun scan-invariant-integer-p (expression)
  "Admit only checked integer operations on literals and the enclosing row.
A simple scalar expression can read this scan's own columns. A scan bound
must be independent of those columns, calls and mutable session state."
  (and (member (expr-type expression) '(:int2 :int4 :int8))
       (case (first expression)
         (:const t)
         (:outer-ref (bound-outer-scan-column-p expression))
         (:cast (scan-invariant-integer-p (second expression)))
         (:unary (scan-invariant-integer-p (third expression)))
         (:binop (and (scalar-arithmetic-type expression)
                      (scan-invariant-integer-p (third expression))
                      (scan-invariant-integer-p (fourth expression)))))))

(defun bind-integer-scan-test (operator constant deferred)
  "Evaluate a checked bound only on the first visible row, even when its
column is NULL. An empty scan must never evaluate deferred arithmetic."
  (flet ((match (value bound)
           (and (not (eq value +null+)) (not (eq bound +null+))
                (funcall operator value bound))))
    (declare (inline match))
    (if deferred
        ;; A checked integer and SQL NULL are both non-NIL.
        (let ((frames *subquery-outer-frames*) (bound nil))
          (lambda (value)
            (match value
              (or bound
                  (let ((*subquery-outer-frames* frames))
                    (setf bound (eval-expr deferred #())))))))
        (lambda (value) (match value constant)))))

(defun make-scalar-column-comparison-filter (expression &optional heap-filter-p)
  "Resolve slots and operators for comparisons against columns, literals and bound values."
  (when (eq (first expression) :binop)
    (when (and (eq (first (third expression)) :col)
               (eq (first (fourth expression)) :col))
      (return-from make-scalar-column-comparison-filter
        (bind-integer-row-comparison expression)))
    (let* ((operator (second expression))
           (left (third expression))
           (right (fourth expression))
           (reversed-p (eq (first right) :col))
           (column (if reversed-p right left))
           (literal (if reversed-p left right))
           (outer (and heap-filter-p (bound-outer-scan-column-p literal)
                       (member (expr-type literal) '(:int2 :int4 :int8 :uuid :varchar :text))))
           (deferred (and heap-filter-p *subquery-outer-frames*
                          (member (first literal) '(:binop :unary :cast))
                          (scan-invariant-integer-p literal) literal))
           (parameter (and (bound-scan-parameter-p literal)
                           (signed-scan-datum-type-p (expr-type column))
                           (signed-scan-datum-type-p (expr-type literal))))
           (compare (scalar-scan-comparator (expr-type column)))
           (accept
             (cond ((string= operator "=") #'zerop)
                   ((string= operator "<>") (complement #'zerop))
                   ((string= operator "<") (if reversed-p #'plusp #'minusp))
                   ((string= operator ">") (if reversed-p #'minusp #'plusp))
                   ((string= operator "<=") (complement (if reversed-p #'minusp #'plusp)))
                   ((string= operator ">=") (complement (if reversed-p #'plusp #'minusp))))))
      (when (and compare accept (eq (first column) :col)
                 (or parameter outer deferred (eq (first literal) :const))
                 (or (eq (expr-type column) (expr-type literal))
                     (and (member (expr-type column) '(:int2 :int4 :int8))
                          (member (expr-type literal) '(:int2 :int4 :int8)))))
        (let* ((slot (1- (second column)))
               (constant (cond (deferred nil)
                               (outer (eval-outer-reference literal))
                               (parameter (query-parameter-slot (second literal) *query-parameter-values*))
                               (t (second literal))))
               (integer-operator (when (signed-scan-datum-type-p (expr-type column))
                                   (signed-integer-filter-operator operator reversed-p)))
               (accept-value
                 (if integer-operator
                     (bind-integer-scan-test integer-operator constant deferred)
                     (lambda (value)
                       (and (not (eq value +null+)) (not (eq constant +null+))
                            (funcall accept (funcall compare value constant)))))))
          (values (lambda (row) (funcall accept-value (aref row slot)))
                  slot accept-value
                  (when heap-filter-p
                    (case (expr-type column)
                      ((:text :varchar) (make-text-filter-comparison constant accept))
                      (:uuid (when (sql-uuid-p constant)
                               (make-uuid-span-comparison
                                (sql-uuid-bytes constant) accept)))))))))))

(defun make-jsonb-column-filter (qual value heap-p)
  "Match inline spans when possible. Keep the tree predicate for
unsupported patterns, older rows, NULLs and compressed or external data."
  (let ((slot (1- (second (third qual))))
        (operator (second qual)))
    (flet ((accept (left)
             (and (not (eq left +null+)) (sql-jsonb-predicate operator left value))))
      (values (lambda (row) (accept (aref row slot))) slot #'accept
              (when heap-p (make-jsonb-span-test operator value))))))

(defun make-like-infix-span-test (literal fold-p)
  "On validated UTF-8 a literal cannot begin in a continuation byte.
ILIKE under C folds only ASCII, leaving multibyte sequences unchanged."
  (let ((key (string->bytes literal)))
    (declare (type (simple-array (unsigned-byte 8) (*)) key))
    (make-text-span-comparison
     (lambda (page start limit)
       (declare (type (simple-array (unsigned-byte 8) (*)) page) (type fixnum start limit)
                (optimize (speed 3)))
       (when (%utf8-span-valid-p page start limit)
         (values
          (not (null (if fold-p
                         (search key page :start2 start :end2 limit
                                          :test (lambda (a b) (= a (ascii-lower-code b))))
                         (search key page :start2 start :end2 limit))))
          t))))))

(defun make-trigram-column-filter (slot pattern operator similarity-p heap-p)
  "Reuse the constant key within this scan. Read the threshold on each
exact recheck since a volatile expression or a later Execute can change it."
  (let* ((fold-p (string= operator "~~*"))
         (key (if similarity-p (trigram-set pattern) (like-infix-literal pattern fold-p))))
    (flet ((accept (value)
             (unless (eq value +null+)
               (if similarity-p
                   (sql-similarity-op value pattern key)
                   (sql-like-operator operator value pattern key)))))
      (values (lambda (row) (accept (aref row slot))) slot #'accept
              (when (and heap-p key (not similarity-p))
                (make-like-infix-span-test key fold-p))))))

(defun bind-scan-column-filter (qual heap-p)
  "Share the operator dispatch for row scans and reductions."
  (let ((jsonb (jsonb-column-literal qual)))
    (multiple-value-bind (column expression similarity-p) (trigram-qual-operands qual)
      (cond (jsonb (make-jsonb-column-filter qual jsonb heap-p))
            ((and column (eq (first expression) :const) (stringp (second expression)))
             (make-trigram-column-filter (1- (second column)) (second expression)
                                         (second qual) similarity-p heap-p))
            ((and (eq (first qual) :binop) (member (second qual) '("@>" "<@" "&&") :test #'equal))
             (make-array-column-filter qual heap-p))
            (t (make-scalar-column-comparison-filter qual heap-p))))))

(defun bind-unary-integer-prefilter (term)
  "TERM compares a :FUNC with a non-NULL integer constant, in either order.
Reject only definite mismatches of the native call and the constant.
The page reader calls the resolved evaluator on visible rows. Survivors
still run the original expression, so the call must be immutable. Even a
strict function could return NULL and require the right side of AND."
  (let* ((reversed-p (eq (first (third term)) :const))
         (call (if reversed-p (fourth term) (third term)))
         (constant (second (if reversed-p (third term) (fourth term))))
         (operator (signed-integer-filter-operator (second term) reversed-p)))
    (multiple-value-bind (evaluate slot) (native-unary-integer-column call)
      (when (and operator evaluate)
        (values slot
                (lambda (value)
                  (let ((result (funcall evaluate value)))
                    (or (eq result +null+) (funcall operator result constant)))))))))

(defun bind-leading-integer-comparison (qual)
  "Bind the leftmost comparison for rejecting heap tuples before decoding.
Only false short-circuits SQL AND. A NULL constant must still allow the
right operand to run, including any errors. The page reader declines
tuples with NULL attributes."
  (let ((term (loop for expression = qual then (second expression)
                    while (eq (first expression) :and)
                    finally (return expression))))
    (when (eq (first term) :binop)
      (let ((left (third term)) (right (fourth term)))
        (when (and (member (expr-type left) '(:int2 :int4 :int8))
                   (member (expr-type right) '(:int2 :int4 :int8))
                   (or (and (eq (first left) :const) (integerp (second left)))
                       (and (eq (first right) :const) (integerp (second right)))))
          (when (or (eq (first left) :func) (eq (first right) :func))
            (return-from bind-leading-integer-comparison (bind-unary-integer-prefilter term)))
          (multiple-value-bind (test slot accept) (make-scalar-column-comparison-filter term)
            (when test
              (values slot accept
                      (when (eq (first qual) :and)
                        (let ((rest (reduce (lambda (a b) (list :and a b :type :bool))
                                            (cdr (where-conjuncts qual)))))
                          (lambda (row)
                            (if (eq +null+ (aref row slot))
                                (true-p (eval-expr qual row))
                                (and (funcall test row) (true-p (eval-expr rest row)))))))))))))))

(defun bind-integer-scan-conjunction (qual &optional page-tests-p)
  "Prepare a WHERE test for a conjunction of simple integer comparisons.
A NULL can reject the row immediately only when later terms cannot
raise errors or have side effects. Leave mixed expressions to EVAL-EXPR.
Return column/literal tests for early rejection and a third value indicating
whether those bindings cover the whole conjunction."
  (flet ((integer-operand-p (operand)
           (and (or (member (first operand) '(:col :const)) (bound-scan-parameter-p operand))
                (signed-scan-datum-type-p (expr-type operand)))))
    (let ((tests nil) (bindings nil) (complete page-tests-p))
      (dolist (term (where-conjuncts qual))
        (multiple-value-bind (test slot accept)
            (when (and (eq (first term) :binop)
                       (integer-operand-p (third term))
                       (integer-operand-p (fourth term)))
              (make-scalar-column-comparison-filter term))
          (unless test (return-from bind-integer-scan-conjunction nil))
          (push test tests)
          (if (and page-tests-p accept) (push (cons slot accept) bindings) (setf complete nil))))
      (setf tests (nreverse tests))
      (values (lambda (row) (loop for test in tests always (funcall test row)))
              (nreverse bindings) complete))))
