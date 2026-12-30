;;;; exec_joined_dml.lisp -- source namespaces and bounded replay for mutations.
(in-package #:pg)

(defun prepare-dml-source (ast target-scope)
  ;; Record the source query's lexical level so its LATERAL entries can report
  ;; forbidden target references without exposing that target as a usable input.
  (when ast
    (let ((*dml-source-target-scope* (cons (1+ *select-cte-level*) target-scope)))
      (prepare-select-internal ast nil))))

(defun shift-dml-source-expression (expression offset)
  (cond ((atom expression) expression)
        ((eq (first expression) :col)
         (let ((copy (copy-tree expression))) (incf (second copy) offset) copy))
        (t (map-local-expression-operands
            (lambda (part) (shift-dml-source-expression part offset)) expression))))

(defun extend-dml-source-scope (base source offset)
  (if (null source) base
      (let* ((source-scope (getf source :scope))
             (columns (mapcar (lambda (column)
                                (let ((copy (copy-select-column column)))
                                  (setf (select-column-expr copy)
                                        (shift-dml-source-expression (select-column-expr column) offset))
                                  copy))
                              (select-scope-columns source-scope)))
             (result base))
        (dolist (relation (select-scope-relations source-scope))
          (let ((copy (copy-select-relation relation)))
            (incf (select-relation-offset copy) offset)
            (setf result (extend-select-scope result copy))))
        (setf (select-scope-columns result) (append (select-scope-columns base) columns)
              (select-scope-width result) (+ offset (select-scope-width source-scope)))
        result)))

(defun make-dml-source-replay (plan)
  ;; The synthetic SELECT * projection is not the DML source environment:
  ;; JOIN USING can project fewer columns than the raw source slot layout.
  (let* ((relations (subquery-registered-relations plan))
         (frames *subquery-outer-frames*)
         (context *cte-execution-context*)
         (tree (query-plan-physical plan))
         (capture-p (and *datum-origin-capture* (eq (first tree) :project)
                         (simple-datum-origin-plan-p (third tree) relations t)))
         (input (let ((*cte-active-plan* plan) (*datum-origin-capture* capture-p))
                  (reconcile-query-plan-access-paths plan relations)
                  (make-physical-plan-iterator (if capture-p (third tree) tree) relations))))
    (let ((*datum-origin-capture* capture-p))
      (make-query-replay-store
       (make-sql-iterator
        (lambda ()
          (let ((*cte-active-plan* plan) (*subquery-outer-frames* frames)
                                         (*cte-execution-context* context) (*datum-origin-capture* capture-p))
            (multiple-value-bind (row present origins toast presence) (sql-iterator-next input)
              (declare (ignore toast))
              (values (when present (if capture-p row (cdr row))) present origins nil presence))))
        (lambda () (close-sql-iterator input)))))))

(defun dml-one-time-qualification-p (expression)
  "Recognize row-independent gates using C's is_pseudo_constant_clause rule."
  (not
   (some-local-plan-expression
    (lambda (node walk)
      (declare (ignore walk))
      (case (first node)
        ((:col :outer-ref :subquery-output :whole-row :tableoid) t)
        (:subplan
         (let ((descriptor (second node)))
           (values (or (not (member (sql-subplan-kind descriptor) '(:scalar :exists :array)))
                       (sql-subplan-depths descriptor))
                   t)))
        (:func (analyzed-function-volatile-p node))))
    expression)))

(defun prepare-joined-dml-qualifications (prepared)
  ;; Run after subplan planning, when correlation depths distinguish one-time
  ;; gates from qualifications that must be evaluated for each candidate.
  (when (getf prepared :dml-source)
    (let ((once nil) (rows nil))
      (dolist (clause (where-conjuncts (getf prepared :where)))
        (if (dml-one-time-qualification-p clause) (push clause once) (push clause rows)))
      (setf (getf prepared :dml-one-time-quals) (nreverse once)
            (getf prepared :dml-row-where)
            (reduce (lambda (left right) (list :and left right :type :bool :typmod -1))
                    (nreverse rows) :initial-value '(:bool t)))))
  prepared)

(defun dml-row-origins (tuple source-origins environment &optional slots)
  "Combine target and source metadata in the same slots as ENVIRONMENT."
  (unless (or (htup-origins tuple) source-origins)
    (return-from dml-row-origins nil))
  (let* ((target-origins (partition-parent-row slots (htup-origins tuple) nil))
         (target-width (length (or slots (htup-values tuple))))
         (result (make-array (length environment) :initial-element nil)))
    (when target-origins
      (replace result target-origins :end1 (min target-width (length target-origins))))
    (when source-origins
      (replace result source-origins :start1 target-width
                                     :end1 (min (length result) (+ target-width (length source-origins)))))
    result))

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
                (when integer-only-p (make-simple-routine-expression-evaluator expression :row))))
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

(defun validate-merge-when-clauses (arms)
  "Reject arms after an unconditional arm of the same match kind."
  (let ((terminal-kinds nil))
    (dolist (arm arms)
      (let ((kind (getf arm :match)))
        (when (member kind terminal-kinds)
          (ereport "42601" "unreachable WHEN clause specified after unconditional WHEN clause"))
        (unless (getf arm :condition)
          (push kind terminal-kinds))))))

(defun select-merge-when-clause (arms kind environment)
  "Return the first eligible analyzed arm, including an explicit DO NOTHING."
  (find-if (lambda (arm)
             (and (eq (getf arm :match) kind)
                  (let ((condition (getf arm :condition)))
                    (or (null condition)
                        (call-with-dml-expression-evaluation
                         (lambda () (true-p (eval-expr condition environment))))))))
           arms))

(defun merge-hash-join-keys (prepared target-width source-width)
  "Use the SELECT hash-join key rules when equality covers MERGE's entire ON clause."
  (multiple-value-bind (keys residual)
      (hash-join-key-slots (list :left-width target-width :right-width source-width
                                 :qual (getf prepared :on)))
    (unless residual keys)))

(defun stream-merge-nested-candidates (prepared table source-width function)
  "Offer ON matches and needed unmatched rows from the statement snapshot.
FUNCTION receives the match kind, target tuple, source row and combined values."
  (let* ((arms (getf prepared :arms))
         (target (first (select-scope-relations (getf prepared :scope))))
         (target-presence (vector (select-relation-identity target)))
         (target-width (length (pg-class-columns table)))
         (empty-target (make-array target-width :initial-element +null+))
         (empty-source (make-array source-width :initial-element +null+))
         (on (getf prepared :on))
         (emit-target-only-p (find :not-matched-by-source arms :key (lambda (arm) (getf arm :match))))
         (emit-source-only-p (find :not-matched-by-target arms :key (lambda (arm) (getf arm :match))))
         (source-matches (when emit-source-only-p
                           (make-array 0 :element-type 'bit :adjustable t :fill-pointer 0)))
         (store (make-dml-source-replay (getf prepared :dml-source-plan))))
    (labels ((visit-source (callback)
               (let ((reader (make-query-replay-reader store))
                     (index 0))
                 (unwind-protect
                      (map-sql-iterator reader
                                        (lambda (source)
                                          (check-for-interrupts)
                                          (funcall callback source index)
                                          (incf index)))
                   (close-sql-iterator reader)))))
      (unwind-protect
           (progn
             (do-table-tuples (tuple table)
               (materialize-select-tuple table tuple *current-snapshot*)
               (let ((matched-p nil))
                 (visit-source
                  (lambda (source index)
                    (let* ((environment (concatenate 'vector (htup-values tuple) source))
                           (*query-row-presence*
                             (combine-query-row-presence target-presence *query-row-presence*))
                           (*query-row-origins*
                             (and *datum-origin-capture*
                                  (dml-row-origins tuple *query-row-origins* environment))))
                      (when (and source-matches (= index (length source-matches)))
                        (vector-push-extend 0 source-matches))
                      (when (call-with-dml-expression-evaluation
                             (lambda () (true-p (eval-expr on environment))))
                        (setf matched-p t)
                        (when source-matches (setf (bit source-matches index) 1))
                        (funcall function :matched tuple source environment)))))
                 (when (and emit-target-only-p (not matched-p))
                   (let* ((environment (concatenate 'vector (htup-values tuple) empty-source))
                          (*query-row-presence* target-presence)
                          (*query-row-origins*
                            (and *datum-origin-capture* (dml-row-origins tuple nil environment))))
                     (funcall function :not-matched-by-source tuple empty-source environment)))))
             (when emit-source-only-p
               (visit-source
                (lambda (source index)
                  (when (or (>= index (length source-matches)) (zerop (bit source-matches index)))
                    (let* ((environment (concatenate 'vector empty-target source))
                           (*query-row-origins*
                             (when (and *datum-origin-capture* *query-row-origins*)
                               (let ((origins (make-array (length environment) :initial-element nil)))
                                 (replace origins *query-row-origins* :start1 target-width)
                                 origins))))
                      (funcall function :not-matched-by-target nil source environment)))))))
        (close-query-replay-store store)))))

(defun make-merge-target-iterator (table presence)
  "Scan target rows with a final slot carrying a spillable physical tuple ID."
  (let* ((rel (pg-class-relfilenode table))
         (columns (pg-class-columns table))
         (snapshot *current-snapshot*)
         (nblocks (buf-nblocks rel))
         (handle (make-buf-page-handle))
         (block 0)
         (pending nil))
    (make-sql-iterator
     (lambda ()
       (loop while (and (null pending) (< block nblocks))
             do (check-for-interrupts)
                (unwind-protect
                     (let ((page (buf-acquire-read-page handle rel block)))
                       (when page
                         (heapam-scan-page page block columns snapshot
                                           (lambda (tuple) (push tuple pending) nil))))
                  (sb-sys:without-interrupts (buf-release-page handle)))
                (incf block)
                (setf pending (nreverse pending)))
       (when pending
         (let* ((tuple (pop pending))
                (tid (btree-tid-key (htup-block tuple) (htup-offnum tuple))))
           (materialize-select-tuple table tuple snapshot)
           (values (concatenate 'vector (htup-values tuple) (vector tid)) t
                   (when *datum-origin-capture* (htup-origins tuple)) nil presence))))
     (lambda () (setf pending nil)))))

(defun make-merge-source-iterator (store)
  "Add a presence marker independently of the visible source values and origins."
  (let ((reader (make-query-replay-reader store)))
    (make-sql-iterator
     (lambda ()
       (multiple-value-bind (row present origins toast presence) (sql-iterator-next reader)
         (declare (ignore toast))
         (when present
           (values (concatenate 'vector row #(t)) t origins nil presence))))
     (lambda () (close-sql-iterator reader)))))

(defun stream-merge-hash-candidates (prepared table source-width keys function)
  "Use the shared spill-capable full join while keeping target TIDs outside SQL slots."
  (destructuring-bind (target-slots source-slots types) keys
    (let* ((arms (getf prepared :arms))
           (target (first (select-scope-relations (getf prepared :scope))))
           (presence (vector (select-relation-identity target)))
           (target-width (length (pg-class-columns table)))
           (source-start (1+ target-width))
           (store (make-dml-source-replay (getf prepared :dml-source-plan)))
           (join nil))
      (unwind-protect
           (progn
             (setf join
                   (make-hash-join-iterator
                    (make-merge-target-iterator table presence) (make-merge-source-iterator store)
                    target-slots source-slots types
                    :preserve-probe-width
                    (when (find :not-matched-by-source arms :key (lambda (arm) (getf arm :match)))
                      (1+ source-width))
                    :preserve-build-width
                    (when (find :not-matched-by-target arms :key (lambda (arm) (getf arm :match)))
                      source-start)))
             (map-sql-iterator
              join
              (lambda (row)
                (check-for-interrupts)
                (let* ((tid (aref row target-width))
                       (target-values (subseq row 0 target-width))
                       (source-end (+ source-start source-width))
                       (source (subseq row source-start source-end))
                       (kind (cond ((eq tid +null+) :not-matched-by-target)
                                   ((eq (aref row source-end) +null+)
                                    :not-matched-by-source)
                                   (t :matched)))
                       (tuple (unless (eq tid +null+)
                                (make-htup :block (packed-tid-block tid) :offnum (packed-tid-offset tid)
                                           :values target-values)))
                       (environment (concatenate 'vector target-values source))
                       (*query-row-origins*
                         (when *query-row-origins*
                           (concatenate 'vector (subseq *query-row-origins* 0 target-width)
                                        (subseq *query-row-origins* source-start source-end)))))
                  (funcall function kind tuple source environment)))))
        (when join (close-sql-iterator join))
        (close-query-replay-store store)))))

(defun stream-merge-candidates (prepared table source-width function)
  (let ((keys (merge-hash-join-keys prepared (length (pg-class-columns table)) source-width)))
    (if keys
        (stream-merge-hash-candidates prepared table source-width keys function)
        (stream-merge-nested-candidates prepared table source-width function))))

(defun dml-unique-equality-index (table attnum)
  "Capture a complete single-column key after target write admission."
  (with-write-lock
    (let ((key (list attnum)))
      (find-if (lambda (index)
                 (and (equal (pg-index-columns index) key)
                      (usable-plain-unique-index-p index)))
               (table-indexes table)))))

(defun probe-dml-target (table where)
  "Return the visible candidate and whether the probe replaces a heap scan.
Do not mutate under the index lease. Unlike a streaming SELECT, an UPDATE
can insert into the same index. Fall back before any effects if an older
snapshot sees more than one candidate."
  (multiple-value-bind (attnum op literal type parameter) (index-comparison-constant where)
    (let ((columns (pg-class-columns table)))
      (when (and attnum (equal op "=") (<= 1 attnum (length columns))
                 (or (null parameter) (eq (first parameter) :parameter))
                 (notany #'btree-read-lease-active-p *btree-read-leases*))
        (let* ((column-type (pg-column-type (aref columns (1- attnum))))
               (value (if parameter (query-parameter-slot (second parameter) *query-parameter-values*) literal))
               (index (and (index-key-value-fits-p value type column-type)
                           (dml-unique-equality-index table attnum))))
          (when index
            (let ((rel (pg-class-relfilenode table))
                  (candidate nil))
              (flet ((second-visible-p (block offnum)
                       (check-for-interrupts)
                       (when (heapam-tid-visible-p rel block offnum *current-snapshot*)
                         (or candidate (progn (setf candidate (cons block offnum)) nil)))))
                (unless (btree-some-equal-tid (pg-index-relfilenode index)
                                              (encode-index-key (list value) (list column-type))
                                              #'second-visible-p)
                  (if candidate
                      (let ((tuple (heapam-get-tuple rel (car candidate) (cdr candidate) columns)))
                        (when (and tuple (htup-visible-p tuple *current-snapshot*))
                          (values tuple t)))
                      (values nil t)))))))))))

(defun dml-integer-page-binding (where)
  "Bind one signed comparison after BATCH-INTEGER-QUALIFICATION-P has
proved casts preserve the input and any remainder divisor is positive.
The scalar column filter expects a bare column. Here the page reader can
feed either the column or its signed remainder straight to the operator.
Only a direct comparison can also supply a bound for the column."
  (when (eq (first where) :binop)
    (flet ((uncast (form)
             (loop while (eq (first form) :cast) do (setf form (second form)))
             form))
      (let* ((left (uncast (third where)))
             (right (uncast (fourth where)))
             (reverse-p (eq (first left) :const))
             (term (if reverse-p right left))
             (literal (if reverse-p left right))
             (remainder-p (and (eq (first term) :binop) (equal (second term) "%")))
             (column (if remainder-p (uncast (third term)) term))
             (divisor (when remainder-p (second (uncast (fourth term))))))
        (when (and (eq (first column) :col) (eq (first literal) :const))
          (multiple-value-bind (test order) (signed-integer-filter-operator (second where) reverse-p)
            (let ((constant (second literal)))
              (values (cons (1- (second column))
                            (if divisor
                                (lambda (value) (funcall test (rem value divisor) constant))
                                (lambda (value) (funcall test value constant))))
                      (unless divisor order) constant))))))))

(defun dml-integer-page-tests (where)
  "Bind each conjunct once. Also return a combined test for comparisons on
the same column. BATCH-INTEGER-QUALIFICATION-P has excluded errors and
side effects, so checking the range before the residuals is safe."
  (let ((bindings nil) (other nil) (lo +int8-min+) (hi +int8-max+))
    (dolist (term (where-conjuncts where))
      (multiple-value-bind (binding order n) (dml-integer-page-binding term)
        (unless binding (return-from dml-integer-page-tests nil))
        (push binding bindings)
        (case order
          (<  (setf hi (min hi (1- n))))
          (<= (setf hi (min hi n)))
          (>  (setf lo (max lo (1+ n))))
          (>= (setf lo (max lo n)))
          (t (push (cdr binding) other)))))
    (setf bindings (nreverse bindings))
    (values bindings
            (when (and (cdr bindings) (loop for (slot) in bindings always (= slot (caar bindings))))
              (cond ((> lo hi) (constantly nil))
                    ((or (> lo +int8-min+) (< hi +int8-max+))
                     (lambda (value)
                       (declare (type (signed-byte 64) value) (optimize (speed 3)))
                       (and (<= (the (signed-byte 64) lo) value (the (signed-byte 64) hi))
                            (loop for check in other always (funcall check value))))))))))

(defun bind-dml-integer-page-test (columns where)
  "Read each fixed column once, even with multiple bounds on one slot."
  (multiple-value-bind (bindings range-test) (dml-integer-page-tests where)
    (when bindings
      (if (and (cdr bindings) (null range-test))
          (bind-integer-scalar-page-reader columns (caar bindings) bindings)
          (make-integer-column-page-predicate columns (caar bindings) (or range-test (cdar bindings)))))))

(defun prepare-dml-prefix-filter (columns where accept)
  "Evaluate a proven integer condition before allocating candidate rows.
Read bound conjunctions directly from a canonical tuple.
Other expressions and unhandled layouts call ACCEPT on a private row,
using ordinary deformation for NULLs and missing attributes."
  (multiple-value-bind (safe-p last-slot) (batch-integer-qualification-p where)
    (when (and safe-p (<= 0 last-slot) (< last-slot (length columns)))
      (let* ((end (1+ last-slot))
             (layout (make-fixed-heap-row-layout (subseq columns 0 end))))
        (when layout
          (let* ((row (make-array (length columns)))
                 (direct (bind-dml-integer-page-test columns where))
                 (read-prefix (unless direct (make-scan-slot-reader columns row nil nil layout))))
            (lambda (page start limit infomask)
              (multiple-value-bind (match handled)
                  (when direct (funcall direct page start limit infomask))
                (if handled
                    (not (null match))
                    (funcall accept
                             (or (and read-prefix (funcall read-prefix page start limit infomask))
                                 (deform-heap-tuple page columns :start start :limit limit :metadata :none
                                                                 :destination row :decode-through last-slot))))))))))))

(defun bounded-delete-index-blocks (node lower upper)
  "Return candidate heap blocks in heap order, or :ALL for a broad scan.
Limit the candidate list to one batch of TIDs including duplicates and
dead versions. A sparse tree can still lead us through many empty leaves.
An empty list proves no candidate blocks. :ALL requests the full heap scan.
Release the lease before qualifying rows or changing any page."
  (call-with-btree-relation-read-lock
   node
   (lambda ()
     ;; This scan cannot be detached. Reserve the session's spare cell
     ;; until the last index frame is discarded, including on early exit.
     (let* ((scratch (or *session-index-leaf-scratch* (list nil)))
            (*session-index-leaf-scratch* nil)
            (cursor (open-btree-scan-cursor-unlocked node lower upper :leaf-scratch scratch))
            (tid (cons 0 0))
            (blocks nil))
       (declare (dynamic-extent tid))
       (loop for i from 0
             while (btree-scan-next-tid cursor scratch tid)
             do (when (= i +dml-page-batch-size+) (return :all))
                (pushnew (car tid) blocks)
             finally (return (sort blocks #'<)))))))

(defun delete-candidate-blocks (table where)
  "Use an index only to narrow a qualified TID scan. The admission held by
the caller protects the target and its indexes. Retain the full heap filter
for every tuple, including extra conditions and other keys on the page."
  (when (and (pg-class-indexes table)
             (notany #'btree-read-lease-active-p *btree-read-leases*))
    (let ((terms (index-range-comparisons (where-conjuncts where) 0)))
      (when terms
        (loop for index in (with-catalog-read-lock (table-indexes table nil #'usable-plain-index-p))
              do (let* ((path (index-path-for-range table index terms t))
                        (range (and path (select-scan-path-range path))))
                   (when (and range (not (select-index-range-runtime-terms range))
                              (select-index-range-lower range) (select-index-range-upper range))
                     (return-from delete-candidate-blocks
                       (bounded-delete-index-blocks (pg-index-relfilenode index)
                                                    (select-index-range-lower range)
                                                    (select-index-range-upper range)))))))))
  :all)

(defun map-dml-targets (prepared function table rel xid)
  "Use one set of one-time qualifications and one source replay for
all physical targets. Only the target heap changes between scans."
  (let ((gate (having-input-gate
               (mapcar #'having-gate-skeleton (where-conjuncts (getf prepared :where))))))
    (when (and gate (not (true-p (eval-expr gate #()))))
      (return-from map-dml-targets 0)))
  (dolist (qualification (getf prepared :dml-one-time-quals))
    (unless (call-with-dml-expression-evaluation
             (lambda () (true-p (eval-expr qualification #()))))
      (return-from map-dml-targets 0)))
  (let* ((plan (getf prepared :dml-source-plan))
         (store (when plan (make-dml-source-replay plan)))
         (prepared (if store (list* :dml-source-replay store prepared) prepared)))
    (unwind-protect
         (if *partition-routing*
             (loop for target in (partition-routing-sources *partition-routing*)
                   for leaf = (partition-target-table target)
                   for node = (pg-class-relfilenode leaf)
                   for slots = (partition-target-slots target)
                   sum (let ((*partition-target-toast* (partition-target-toast target))
                             (*smgr-visibility-probe* (make-smgr-visibility-probe node)))
                         (check-for-interrupts)
                         (funcall function
                                  (if slots
                                      (list* :partition-slots slots
                                             :sets (partition-leaf-assignments slots (getf prepared :sets))
                                             prepared)
                                      prepared)
                                  leaf node xid target)))
             (funcall function prepared table rel xid nil))
      (when store (close-query-replay-store store)))))

(defun stream-joined-dml-candidates (prepared table function &optional toast-demand decode-through page-batch-p delete-tid-function)
  ;; Target tuples carry physical identity; replayed source values are independent
  ;; of that identity and remain from the original statement snapshot. The success
  ;; bit belongs to one target tuple and is set only after an actual mutation, so
  ;; a failed concurrent recheck leaves later source matches eligible.
  ;; MAP-DML-PAGE-BATCHES admits only nonthrowing integer predicates.
  ;; Its writer can also reuse the scan's current read-ahead for claims.
  (let* ((plan (getf prepared :dml-source-plan))
         (store (getf prepared :dml-source-replay))
         (slots (getf prepared :partition-slots))
         (target (first (select-scope-relations (getf prepared :scope))))
         (target-presence (table-row-presence (select-relation-identity target) table *partition-routing*))
         (where (or (getf prepared :dml-row-where) (getf prepared :where)))
         ;; A sole built-in integer equality needs no source row, datum origins
         ;; or TOAST. Reject nonmatches before deforming unrelated attributes.
         (columns (pg-class-columns table))
         (equality (when (and (null slots) (null store)
                              (some (lambda (column)
                                      (heap-varlena-type-p (pg-column-type column)))
                                    columns))
                     (multiple-value-list (equality-column-constant where))))
         (slot (destructuring-bind (&optional attnum literal matched-p) equality
                 (when (and matched-p (integerp literal)
                            (<= 1 attnum (length columns))
                            (member (pg-column-type (aref columns (1- attnum)))
                                    '(:int2 :int4 :int8)))
                   (1- attnum))))
         ;; Proven integer predicates can run before TOAST materialization.
         (qualification (when (and (null slots)
                                   (or page-batch-p
                                       (and (null plan) (null (pg-class-toast table)))))
                          (prepared-row-qualification where page-batch-p)))
         (accept (when qualification
                   (lambda (values)
                     (check-for-interrupts)
                     (true-p (funcall qualification values)))))
         (prefilter (when (and slot (null qualification))
                      (let ((literal (second equality)))
                        (lambda (values)
                          (check-for-interrupts)
                          (eql (aref values slot) literal))))))
    (flet ((visit (tuple qualified-p)
             (materialize-select-tuple table tuple *current-snapshot*
                                       :demand toast-demand :retain-external-p (not (null toast-demand)))
             (let ((modified-p nil)
                   (row (partition-parent-row slots (htup-values tuple))))
               (flet ((offer (source)
                        (let* ((environment (if store (concatenate 'vector row source) row))
                               (*query-row-presence*
                                 (if store
                                     (combine-query-row-presence target-presence *query-row-presence*)
                                     target-presence))
                               (*query-row-origins*
                                 (and *datum-origin-capture*
                                      (dml-row-origins tuple *query-row-origins* environment slots))))
                          (when (or qualified-p (null where)
                                    (call-with-dml-expression-evaluation
                                     (lambda () (true-p (eval-expr where environment)))))
                            (when (funcall function tuple source environment modified-p)
                              (setf modified-p t))))))
                 (if store
                     (let ((reader (make-query-replay-reader store)))
                       (unwind-protect (map-sql-iterator reader #'offer)
                         (close-sql-iterator reader)))
                     (offer #()))))))
      (multiple-value-bind (candidate handled)
          (unless (or slots plan decode-through) (probe-dml-target table where))
        (if handled
            (when candidate (visit candidate nil))
            ;; Bind a page predicate only for a heap scan. The prefix
            ;; proof excludes expressions that could raise a SQL error
            ;; ahead of a row conflict.
            (let* ((equality-filter (when qualification (prepared-single-column-heap-filter table where)))
                   (prefix-filter (when (and (null plan) (not equality-filter) (or accept prefilter))
                                    (prepare-dml-prefix-filter columns where (or accept prefilter)))))
              (if (and delete-tid-function (null plan) (or (null where) prefix-filter))
                  ;; No row data is needed when there is no predicate or
                  ;; the prefix filter checked it all. Keep the snapshot
                  ;; through each claim, including the scalar retry path.
                  (let ((*query-row-presence* target-presence)
                        (*query-row-origins* nil))
                    (heapam-scan (pg-class-relfilenode table) columns *current-snapshot*
                                 delete-tid-function :raw-filter prefix-filter :tid-only-p t :claim-pages-p t
                                 :blocks (delete-candidate-blocks table where)))
                  (do-table-tuples (tuple table :prefilter (unless prefix-filter prefilter) :demand slot
                                                :values-filter (unless prefix-filter accept)
                                                :raw-filter (or equality-filter prefix-filter)
                                                :claim-pages-p page-batch-p
                                                :decode-through decode-through)
                    (visit tuple qualification)))))))))
