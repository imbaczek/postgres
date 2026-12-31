;;;; Find mutation targets by point probe, page filter or joined scan.
(in-package #:pg)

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
    (unless (with-dml-expression-evaluation
              (true-p (eval-expr qualification #())))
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
                                    (with-dml-expression-evaluation
                                      (true-p (eval-expr where environment))))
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
