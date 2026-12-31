;;;; Admit and publish bounded INSERT batches, replaying rejected rows in order.

(in-package #:pg)

(defun complete-insert-target-p (attnums columns)
  (and (= (length attnums) (length columns))
       (loop for attnum in attnums for expected from 1 always (= attnum expected))))

(defun inline-source-target-p (prepared attnums columns)
  "INSERT SELECT may omit plain columns which become SQL NULL. Leave
defaults, including sequence calls, on the ordinary row path. Explicitly
reordered targets also need PROJECT-INSERT-ROW's attribute mapping."
  (and (getf prepared :insert-source-plan)
       (= (length (getf prepared :source-assignments)) (length attnums))
       (loop for column across columns
             always (and (not (pg-column-dropped-p column))
                         (or (member (pg-column-attnum column) attnums)
                             (not (or (pg-column-default-expression column)
                                      (pg-column-default-sequence-name column))))))))

(defun inline-heap-insert-target-p (prepared table xid &optional allow-indexes-p)
  "Check batch eligibility before evaluating any inputs. The second value
is a heap's index set. For a parent, the third value maps each admitted
destination to its own ready indexes. Publication checks readiness again."
  (let ((attnums (getf prepared :attnums)))
    (when (and (not (or (getf prepared :conflict) (getf prepared :returning)
                        (getf prepared :ctes) (pg-class-checks table)
                        (pg-class-partition-bound table)
                        (logical-capture-xid-needed-p xid)))
               (or (complete-insert-target-p attnums (pg-class-columns table))
                   (inline-source-target-p prepared attnums (pg-class-columns table))))
      (flet ((ready (heap)
               (ensure-current-table heap)
               (let ((indexes (table-indexes heap nil #'pg-index-ready-p)))
                 (unless (or (null indexes)
                             (and allow-indexes-p (every #'literal-insert-batch-index-p indexes)))
                   (return-from inline-heap-insert-target-p nil))
                 indexes)))
        (with-catalog-read-lock
          (if (pg-class-partitioning table)
              (let ((by-target (make-hash-table :test #'eq)))
                (unless (and *partition-routing* (eq table (partition-routing-parent *partition-routing*)))
                  (return-from inline-heap-insert-target-p nil))
                (dolist (target (partition-routing-targets *partition-routing*))
                  (let ((heap (partition-target-table target)))
                    (when (or (partition-leaf-slots heap) (pg-class-checks heap) (pg-class-foreign-keys heap))
                      (return-from inline-heap-insert-target-p nil))
                    (setf (gethash target by-target) (ready heap))))
                (values t nil by-target))
              (values t (ready table))))))))

(defun literal-heap-insert-p (prepared table xid &optional allow-indexes-p)
  "Batch only literal assignments whose row preparation has no SQL side effects."
  (let ((rows (getf prepared :rows))
        (width (length (pg-class-columns table))))
    (and (rest rows)
         (null (getf prepared :insert-source-plan))
         (null (getf prepared :indirect-input-rows))
         (every (lambda (row)
                  (and (= (length row) width)
                       (every (lambda (expression)
                                (and (consp expression)
                                     (case (first expression)
                                       (:const t)
                                       (:assignment (immutable-literal-expression-p (second expression))))))
                              row)))
                rows)
         (inline-heap-insert-target-p prepared table xid allow-indexes-p))))

(defun inline-insert-values-p (values &optional inline-writer-p)
  "The bounded writer checks the packed size of JSONB and numeric values."
  (every (lambda (value)
           (typecase value
             (sql-array
              ;; Bound speculative encoding by the largest physical element.
              ;; INET fits in 24 bytes including the varlena header and alignment.
              (let* ((type (sql-array-element-type-id value))
                     (width (if (eq type :inet) 24 (sql-array-fixed-element-width type))))
                (and width (<= (* width (length (sql-array-elements value)))
                               +toast-tuple-target+))))
             (sql-jsonb inline-writer-p)
             (vector (<= (length value) +toast-tuple-target+))
             (t (not (or (heap-external-varlena-p value)
                         (heap-compressed-varlena-p value))))))
         values))

(defun make-bounded-inline-writer (columns xid cid layout scratch slots)
  "Bound encoding before tuple formation, even for nested JSONB and
large numeric coefficients. Reuse an immutable value's bytes until the
input changes. A declined row takes the ordinary TOAST path."
  (let* ((width (length columns))
         (previous (make-array width :initial-element nil))
         (payloads (make-array width :initial-element nil)))
    (lambda (values destination)
      (block encode
        (dolist (i slots)
          (let ((value (aref values i)))
            (unless (eq value (svref previous i))
              (let ((bytes (unless (eq value +null+)
                             (or (ecase (pg-column-type (aref columns i))
                                   (:jsonb (sql-jsonb-to-octets value +toast-tuple-target+))
                                   (:numeric (sql-numeric-to-varlena-payload value +toast-tuple-target+)))
                                 (return-from encode nil)))))
                (setf (svref payloads i) bytes
                      (svref previous i) value)))))
        (form-heap-tuple values columns xid 0 cid 0 0 (null layout) layout destination scratch payloads)))))

(defun make-inline-insert-writer (columns xid cid layout)
  "Share the heap batch writer across VALUES, INSERT SELECT and UPDATE.
With no layout scratch, foreign key probes need private varlena payloads
after publication. The batch writer only returns tuple bytes."
  (let ((bounded (loop for column across columns for i from 0
                       when (member (pg-column-type column) '(:jsonb :numeric)) collect i))
        (scratch (when (and layout (some (lambda (column)
                                           (member (pg-column-type column) '(:text :varchar)))
                                         columns))
                   (make-array (length columns) :initial-element nil))))
    (cond (bounded (make-bounded-inline-writer columns xid cid layout scratch bounded))
          (layout (make-heap-batch-writer columns xid cid layout scratch))
          (t (lambda (values destination)
               (form-heap-tuple values columns xid 0 cid 0 0 t nil destination))))))

(defun prepare-literal-heap-insert (expressions columns write-row &optional values-buffer destination)
  "Prepare one inline row without publishing it.
With VALUES-BUFFER, return only the owned tuple octets and reuse the buffer
on the next call. Otherwise return the values, tuple, and varlena as a list.
Return NIL for a scalar retry if coercion, row checks, or the size limit fail."
  (handler-case
      (let* ((evaluate (lambda (expression)
                         (if (eq (first expression) :const)
                             (second expression)
                             (eval-subquery-assignment expression nil))))
             (values (if values-buffer
                         (map-into values-buffer evaluate expressions)
                         (map 'vector evaluate expressions))))
        (check-not-null values columns)
        (when (inline-insert-values-p values t)
          (multiple-value-bind (tuple varlena)
              (funcall write-row values destination)
            (when (and tuple (<= (length tuple) +toast-tuple-target+))
              (if values-buffer tuple (list values tuple varlena))))))
    (pg-error (condition)
      ;; Interrupt delivery may already have consumed the pending request.
      (unless (literal-insert-replayable-error-p condition)
        (error condition))
      nil)))

(defun publish-inline-heap-insert-batch (table relfilenode xid tuples &key (return-tids-p t) compaction-scratch-cell)
  "Publish TUPLES while the target remains current and has no ready indexes."
  (when (insert-indexes-current-p table nil)
    (heapam-insert-formed-tuples relfilenode tuples xid :return-tids-p return-tids-p
                                                        :compaction-scratch-cell compaction-scratch-cell)))

(defun insert-literal-heap-batches (table relfilenode xid columns rows scalar record-reference indexes)
  "Write bounded literal batches, using SCALAR for any chunk that cannot batch.
Return only the count published here. SCALAR counts its own insertions.
Only foreign key checks need TIDs and encoded payloads after publication.
After an indexed chunk falls back, leave the rest of the statement to SCALAR."
  (let* ((cid (backend-command-id *backend*))
         (width (length columns))
         (*btree-posting-scratch-cell*
           (when indexes (list nil)))
         (keep-values-p (or record-reference indexes))
         (values-buffer (unless keep-values-p (make-array width)))
         (branch-scratches (loop repeat (length indexes) collect (make-buf-spill-read-cache :spill-only-p t)))
         (layout-scratch (unless record-reference
                           (make-heap-layout-scratch width)))
         (write-row (make-inline-insert-writer columns xid cid layout-scratch))
         (ordinary-size 64)
         (buffers (make-array ordinary-size :initial-element nil))
         (compaction (unless indexes (list nil)))
         (published 0))
    (loop while rows
          for chunk = rows
          for prepared = (progn
                           (check-for-interrupts)
                           (loop for i below (length buffers) while rows
                                 for row = (prepare-literal-heap-insert
                                            (pop rows) columns write-row values-buffer (svref buffers i))
                                 unless row do (return nil)
                                   do (setf (svref buffers i) (if keep-values-p (second row) row))
                                 collect row))
          for result = (when prepared
                         (if indexes
                             (multiple-value-bind (tids groupable)
                                 (publish-indexed-insert-batch
                                  table relfilenode xid indexes prepared
                                  :branch-scratches branch-scratches :inline-toast-p t
                                  :group-leaves-p (> (length buffers) ordinary-size))
                               ;; Widen only after individual probes. Increasing
                               ;; keys already share the rightmost append path.
                               (when (and groupable (= (length buffers) ordinary-size)
                                          (nthcdr ordinary-size rows))
                                 (setf buffers (adjust-array buffers (loop for tail on rows repeat 1024 count tail)
                                                             :initial-element nil)))
                               tids)
                             (publish-inline-heap-insert-batch
                              table relfilenode xid
                              (if record-reference (mapcar #'second prepared) prepared)
                              :return-tids-p (not (null record-reference))
                              :compaction-scratch-cell compaction)))
          do (if result
                 (progn
                   (when record-reference
                     (loop for row in prepared for (block . offnum) in result
                           do (funcall record-reference (first row) (third row) block offnum cid)))
                   (incf published (length prepared)))
                 (progn
                   (when layout-scratch (fill (cdr layout-scratch) nil))
                   ;; An unsuccessful preparation consumed the failing row too.
                   (when indexes (setf rows nil))
                   (loop until (eq chunk rows) do (funcall scalar (pop chunk) nil)))))
    published))

(defun inline-insert-scalar-type-p (type)
  (member type '(:int2 :int4 :int8 :float4 :float8 :date :time :timestamp :timestamptz :interval)))

(defun inline-insert-scalar-p (expr)
  "Recognize built-in arithmetic over fixed-width inputs. None of these
expressions can observe delayed writes. Indexed batches replay pending
rows before reporting a later arithmetic error."
  (and (inline-insert-scalar-type-p (expr-type expr))
       (case (first expr)
         ((:col :const :parameter) t)
         (:cast (inline-insert-scalar-p (second expr)))
         (:binop (and (member (second expr) '("+" "-" "*" "/" "%") :test #'equal)
                      (inline-insert-scalar-p (third expr))
                      (inline-insert-scalar-p (fourth expr)))))))

(defun inline-text-concat-p (expression operand-p)
  "Recognize native text concatenation with operands that may run before
earlier writes. The INSERT and UPDATE paths have different input proofs."
  (and (eq (first expression) :concat)
       (eq (expr-type expression) :text)
       (eq (expr-type (second expression)) :text)
       (eq (expr-type (third expression)) :text)
       (funcall operand-p (second expression))
       (funcall operand-p (third expression))))

(defun inline-insert-select-plan-p (node)
  "Recognize generated input whose evaluation cannot observe delayed heap writes.
Text concatenation and integer-to-text conversion use built-in evaluation and
can batch with generated rows without invoking a routine or reading a table."
  (labels ((value-p (expression)
             (case (first expression)
               ((:col :const :parameter) t)
               (:binop (inline-insert-scalar-p expression))
               (:func (bind-jsonb-constructor expression))
               (:case
                   (and (every (lambda (clause)
                                 (and (batch-integer-qualification-p (first clause))
                                      (value-p (second clause))))
                               (second expression))
                        (or (null (third expression)) (value-p (third expression)))))
               (:concat (inline-text-concat-p expression #'value-p))
               (:cast
                (and (member (expr-type expression) '(:int2 :int4 :int8 :text))
                     (member (expr-type (second expression)) '(:int2 :int4 :int8))
                     (value-p (second expression))))))
           (series-p (call)
             (and (eq (first call) :set-func)
                  (equal (second call) "generate_series")
                  (let ((types (getf (cdddr call) :builtin-argument-types)))
                    (and types (every (lambda (type) (member type '(:int4 :int8))) types)))
                  (every #'value-p (third call)))))
    (case (first node)
      (:result (null (rest node)))
      (:project (and (every (lambda (target) (value-p (getf target :expr))) (second node))
                     (inline-insert-select-plan-p (third node))))
      (:project-set (and (every #'series-p (second node))
                         (inline-insert-select-plan-p (third node))))
      (:subquery-scan (and (eql (third node) 0)
                           (inline-insert-select-plan-p (fourth node)))))))

(defun inline-batch-column-p (column)
  "Admit only values whose speculative encoding is bounded by the inline writer."
  (let ((type (pg-column-type column)))
    (or (not (heap-varlena-type-p type))
        (member type '(:bytea :text :varchar :bpchar :jsonb :numeric)))))

(defun inline-heap-insert-select-source-p (source table)
  "Permit delayed heap publication for a distinct, read-only scan.
Only simple projections and built-in arithmetic over fixed-width scalars
can run between writes. Capture varlena origins for scalar fallback."
  (let* ((plan (query-plan-physical source))
         (scan (and (eq (first plan) :project) (third plan))))
    (and (eq (first scan) :seq-scan) (not (fourth plan))
         (every (lambda (column)
                  (let ((type (pg-column-type column)))
                    (or (inline-insert-scalar-type-p type) (member type '(:bytea :text :varchar :bpchar)))))
                (pg-class-columns table))
         (every (lambda (target)
                  (let ((expr (getf target :expr)))
                    (or (inline-insert-scalar-p expr)
                        (and (member (first expr) '(:col :const :parameter))
                             (member (expr-type expr) '(:bytea :text :varchar :bpchar))))))
                (second plan))
         (let ((relation (physical-scan-relation scan (subquery-registered-relations source))))
           (and (not (or (getf relation :virtual-p) (getf relation :row-source)))
                (let* ((from (getf relation :table))
                       (bound (pg-class-partition-bound from)))
                  (and (/= (pg-class-oid from) (pg-class-oid table))
                       (not (and bound (eql (partition-bound-parent-oid bound) (pg-class-oid table)))))))))))

(defun inline-insert-select-p (source prepared table xid)
  "Batch independent sources with a known assignment for each supplied column."
  (let ((columns (pg-class-columns table))
        (assignments (getf prepared :source-assignments)))
    (and (= (length (getf prepared :attnums)) (length assignments))
         (every #'inline-batch-column-p columns)
         (every (lambda (target)
                  (let ((assignment (getf target :expr)))
                    (and (consp assignment) (eq (first assignment) :assignment)
                         (consp (second assignment))
                         (member (first (second assignment)) '(:col :const :parameter)))))
                assignments)
         (let ((generated (inline-insert-select-plan-p (query-plan-physical source))))
           (and (or generated (inline-heap-insert-select-source-p source table))
                (inline-heap-insert-target-p prepared table xid (or generated (pg-class-partitioning table))))))))

(defun batch-replayable-row-error-p (condition)
  "Recognize the data and NOT NULL errors a speculative row can raise.
The admitted projection has no SQL side effects. Cancellation
and internal failures propagate immediately."
  (and (literal-insert-replayable-error-p condition)
       (let ((state (pg-error-sqlstate condition)))
         (or (string= state "23502") (string= state "23514")
             (and (>= (length state) 2)
                  (string= state "22" :end1 2))))))

(defun call-with-inline-insert-batches (table relfilenode xid indexes by-target produce &key bulk-p)
  "Publish bounded batches of input rows already coerced to target types.
PRODUCE calls its argument with each row and optional compressed values.
Flush before changing the target so errors and index probes follow input order.
Replay rejected batches in input order. A later source error must allow the
pending prefix to report an earlier scalar error. The publisher copies tuple
bytes before releasing the batch, so tuple buffers can be reused. Pending
indexed rows are (values tuple) publisher entries. Unindexed batches retain
value vectors for replay and tuples in a separate list. BULK-P admits larger
page groups for unindexed COPY, which has no delayed index errors."
  (let* ((columns (pg-class-columns table))
         (target nil)
         (branch-scratch (and (or indexes by-target) (make-buf-spill-read-cache)))
         (cid (backend-command-id *backend*))
         (width (length columns))
         (layout (make-heap-layout-scratch width))
         (write-row (make-inline-insert-writer columns xid cid layout))
         ;; Narrow unindexed rows can pack several hundred to a page.
         ;; Bound retained values and tuple bytes as well as row count.
         (batch-size (if bulk-p 512 64))
         (batch-bytes 0)
         (compaction-scratch-cell (unless indexes (list nil)))
         (tuple-buffers (make-array batch-size :initial-element nil))
         (unindexed-tuples nil)
         (pending-rows nil)
         (pending 0)
         (batching-p t)
         (count 0))
    (labels ((record (n)
               (incf count n)
               (when target (incf (partition-target-inserted target) n)))
             (insert-scalar (values &optional compressed)
               (insert-tuple-with-unique table values :compressed-reuse compressed)
               (record 1))
             (replay-rows (batch-rows)
               (dolist (entry batch-rows)
                 (insert-scalar (if indexes (first entry) entry))))
             (flush ()
               (when pending-rows
                 (check-for-interrupts)
                 (let ((publish-tuples (nreverse unindexed-tuples))
                       (publish-rows (nreverse pending-rows))
                       (size pending))
                   ;; A publisher error may follow writes. Only unpublished input can replay.
                   (setf unindexed-tuples nil pending-rows nil pending 0 batch-bytes 0)
                   (if (if indexes
                           (publish-indexed-insert-batch
                            table relfilenode xid indexes publish-rows
                            :branch-scratch branch-scratch :inline-toast-p t)
                           (progn
                             (detach-select-index-scans)
                             (publish-inline-heap-insert-batch
                              table relfilenode xid publish-tuples :return-tids-p nil
                              :compaction-scratch-cell compaction-scratch-cell)))
                       (record size)
                       (progn
                         (setf batching-p nil)
                         (replay-rows publish-rows))))))
             (append-row (values &optional compressed)
               (when by-target
                 (let ((next (route-partition-row *partition-routing* values)))
                   (unless (eq target next)
                     (flush)
                     (setf target next table (partition-target-table next)
                           relfilenode (pg-class-relfilenode table)
                           indexes (gethash target by-target)))))
               (check-not-null values (pg-class-columns table))
               (let ((tuple
                       (when (and batching-p (null compressed)
                                  (inline-insert-values-p values t))
                         (flet ((form-tuple ()
                                  (funcall write-row values (svref tuple-buffers pending))))
                           (if indexes
                               (handler-case (form-tuple)
                                 (pg-error (condition)
                                   (unless (batch-replayable-row-error-p condition)
                                     (error condition))
                                   (fill (cdr layout) nil)
                                   nil))
                               (form-tuple))))))
                 (if (and tuple (<= (length tuple) +toast-tuple-target+))
                     (progn
                       (setf (svref tuple-buffers pending) tuple)
                       (if indexes
                           (push (list values tuple) pending-rows)
                           (progn
                             (push values pending-rows)
                             (push tuple unindexed-tuples)))
                       (when (or (= (incf pending) batch-size)
                                 (and bulk-p
                                      (>= (incf batch-bytes (+ (length tuple) (* width 8))) 65536)))
                         (flush)))
                     (progn
                       (when tuple (fill (cdr layout) nil))
                       (flush)
                       (insert-scalar values compressed))))))
      (declare (dynamic-extent #'append-row))
      (if (or indexes by-target)
          (handler-case (funcall produce #'append-row)
            (pg-error (condition)
              (when (and pending-rows (batch-replayable-row-error-p condition))
                (replay-rows (nreverse pending-rows)))
              (error condition)))
          (funcall produce #'append-row))
      (flush))
    count))
