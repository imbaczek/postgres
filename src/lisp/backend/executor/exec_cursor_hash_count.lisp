;;;; Count fixed and projected hash keys in batches, preserving source row counts.

(in-package #:pg)

(defun fixed-hash-count-scan-table (node relations type width)
  (when (eq (first node) :seq-scan)
    (let* ((relation (physical-scan-relation node relations))
           (table (getf relation :table))
           (columns (and table (pg-class-columns table))))
      (when (and (direct-single-column-layout-p columns)
                 (eq (pg-column-type (aref columns 0)) type)
                 (= (column-fixed-size (aref columns 0)) width)
                 (= (column-align (aref columns 0)) (min width 8))
                 (not (getf relation :row-source))
                 (not (getf relation :virtual-p)))
        table))))

(defun execute-fixed-hash-count (node build-node probe-node build probe snapshot count-join)
  (let* ((observer (make-plan-node-cardinality-observer node))
         (metadata (when observer (gethash node (query-plan-metadata *cte-active-plan*))))
         (stats (when metadata
                  (or (plan-node-metadata-hash-join-stats metadata)
                      (setf (plan-node-metadata-hash-join-stats metadata) (make-hash-join-stats))))))
    (flet ((run ()
             (let ((count (funcall count-join
                                   build probe snapshot :stats stats
                                   :observe-build (make-plan-node-cardinality-observer build-node)
                                   :observe-probe (make-plan-node-cardinality-observer probe-node))))
               (values count count))))
      (declare (dynamic-extent #'run))
      (if observer (funcall observer #'run) (run)))))

(defun hash-build-row-capacity (blocks datum-bytes)
  "Upper bound by physical tuple capacity, independent of statistics.
A projected key supplied by ADD COLUMN need not occupy any tuple bytes."
  (* blocks (floor (- +blcksz+ +size-of-page-header+)
                   (+ +size-of-item-id+ +size-of-heap-tuple-header+ datum-bytes))))

(defun projected-hash-slot-count (blocks)
  "Keep at least one third of the power-of-two table empty for probing."
  (let ((rows (hash-build-row-capacity blocks 0)))
    (when (<= rows +int4-hash-load-limit+)
      (ash 1 (integer-length (floor (* 3 rows) 2))))))

(defun fixed-hash-counter (blocks width spill-p)
  "Bound visible build keys by physical capacity, even with stale statistics.
Every non-NULL key needs at least a header, its datum and a line pointer.
New rows appended by other transactions cannot enter this statement's snapshot."
  (cond ((<= (hash-build-row-capacity blocks width) +int4-hash-load-limit+)
         (ecase width
           (4 #'count-resident-int4-join)
           (8 #'count-resident-int8-join)
           (16 #'count-resident-interval-join)))
        (spill-p
         (ecase width
           (4 #'count-int4-heap-hash-join)
           (8 #'count-int8-heap-hash-join)
           (16 #'count-interval-heap-hash-join)))))

(defun make-counted-hash-result (node build-node probe-node build probe snapshot counter)
  "Run one cardinality reduction on first pull, observing both input scans."
  (let ((done nil))
    (make-sql-iterator
     (lambda ()
       (unless done
         (setf done t)
         (let ((count (execute-fixed-hash-count node build-node probe-node build probe snapshot counter)))
           (unless (typep count '(signed-byte 64))
             (ereport "22003" "bigint out of range"))
           (values (vector count) t)))))))

(defun map-filtered-hash-keys (node relations slot emit)
  "Consume borrowed rows before the next filter pull, counting even NULL keys."
  (declare (dynamic-extent emit))
  (let ((input (make-implied-equality-input node (hash-input-relations relations)))
        (rows 0))
    (unwind-protect
         (progn
           (map-sql-iterator input (lambda (row)
                                     (funcall emit (aref row slot))
                                     (incf rows)))
           rows)
      (close-sql-iterator input))))

(defun projected-integer-hash-reader (node relations slot wide-p)
  "Return a batch reader and the physical table bounding its input.
An implied equality needs its source columns until the filter runs. Let
the ordinary filter read them and instrument its child. The hash counter
observes the filter itself. Open either input only when the counter asks
for it, so an empty build still suppresses probe-side arithmetic."
  (let* ((filtered (implied-equality-filter-p node))
         (scan (if filtered (third node) node)))
    (when (and (eq (first scan) :seq-scan) (integerp slot))
      (let* ((relation (physical-scan-relation scan relations))
             (table (getf relation :table))
             (columns (pg-class-columns table))
             (snapshot *current-snapshot*))
        (when (and (not (getf relation :row-source)) (not (getf relation :virtual-p))
                   (notany #'pg-column-dropped-p columns)
                   (scan-integer-column-p columns slot)
                   (or wide-p (not (eq (pg-column-type (aref columns slot)) :int8))))
          (multiple-value-bind (reader fallback) (unless filtered (make-scalar-page-reader table slot snapshot))
            (when (or reader filtered)
              (values
               (lambda (batch consume)
                 (declare (type (simple-array (signed-byte 32) (*)) batch))
                 (let ((used 0))
                   (declare (type fixnum used))
                   (labels ((emit (key)
                              (unless (eq key +null+)
                                (if wide-p
                                    (setf (aref batch used) (signed-hash-low-word key)
                                          (aref batch (1+ used)) (ash key -32))
                                    (setf (aref batch used) key))
                                (when (= (incf used (if wide-p 2 1)) (length batch))
                                  (funcall consume batch used)
                                  (setf used 0))))
                            (scan-page (page my-xid cache)
                              (let ((rows 0))
                                (declare (type fixnum rows))
                                (do-visible-scalar-values (key page snapshot my-xid cache reader fallback)
                                  (incf rows)
                                  (emit key))
                                rows)))
                     (declare (dynamic-extent #'scan-page) (inline emit))
                     (prog1 (if filtered
                                (map-filtered-hash-keys node relations slot #'emit)
                                (map-heap-scan-pages table #'scan-page))
                       (when (plusp used) (funcall consume batch used))))))
               table))))))))

(defun make-projected-integer-hash-count (node relations)
  "Use the resident frequency table for a single integer equality.
Bound all physical build tuples, even when a missing column has a
non-NULL default. Keep planned spills on the ordinary path."
  (let* ((join (second node))
         (keys (getf join :hash-keys))
         (types (third keys)))
    (when (and (= (length types) 1) (member (aref types 0) '(:int2 :int4 :int8))
               (null (getf join :hash-residual t)) (not (getf join :hash-spill-pages))
               (not *select-toast-slice-plan*))
      (let ((build (fourth node)) (probe (third node))
                                  (build-slot (aref (second keys) 0)) (probe-slot (aref (first keys) 0))
                                  (wide-p (eq (aref types 0) :int8)))
        (when (getf join :build-left-p)
          (rotatef build probe)
          (rotatef build-slot probe-slot))
        (multiple-value-bind (build-reader table)
            (projected-integer-hash-reader build relations build-slot wide-p)
          (when build-reader
            (let* ((blocks (buf-nblocks (pg-class-relfilenode table)))
                   (slots (projected-hash-slot-count blocks))
                   (probe-reader (when slots
                                   (projected-integer-hash-reader probe relations probe-slot wide-p))))
              (when probe-reader
                (make-counted-hash-result
                 node build probe build-reader probe-reader *current-snapshot*
                 (lambda (build probe snapshot &rest options)
                   (apply (if wide-p #'count-resident-int8-join #'count-resident-int4-join)
                          build probe snapshot :slots slots options)))))))))))

(defun make-single-column-hash-count (node relations)
  (let ((join (second node)))
    (multiple-value-bind (left right equality-p) (equality-column-references (getf join :qual))
      (when (and equality-p (eq (expr-type left) (expr-type right))
                 (member (expr-type left) '(:int4 :oid :float4 :date :int8 :float8 :time :timestamp :timestamptz :interval))
                 (or (and (= (second left) 1) (= (second right) 2))
                     (and (= (second left) 2) (= (second right) 1))))
        (let* ((type (expr-type left))
               (width (case type
                        ((:int4 :oid :float4 :date) 4)
                        (:interval 16)
                        (otherwise 8)))
               (left-node (third node))
               (right-node (fourth node))
               (left-table (fixed-hash-count-scan-table left-node relations type width))
               (right-table (fixed-hash-count-scan-table right-node relations type width)))
          (when (and left-table right-table)
            (when (getf join :build-left-p)
              (rotatef left-table right-table)
              (rotatef left-node right-node))
            (let ((count-join (fixed-hash-counter (buf-nblocks (pg-class-relfilenode right-table))
                                                  width (getf join :hash-spill-pages))))
              (when count-join
                (make-counted-hash-result node right-node left-node right-table left-table
                                          *current-snapshot* count-join)))))))))

(defun make-fixed-hash-count-iterator (aggregate relations)
  "Reduce a pure fixed-width scalar equality join directly to COUNT(*)."
  (let* ((node (fourth aggregate))
         (join (second node)))
    (when (and (null (second aggregate))
               ;; The planner only uses HashAggregate for COUNT(*) transitions.
               (eql (third aggregate) 1)
               (eq (first node) :hash-join) (eq (getf join :type) :inner)
               (not *datum-origin-capture*)
               (>= (effective-query-work-memory-bytes) (* 64 1024))
               (not *query-temp-file-limit-bytes*)
               (not (and *query-temp-quota* (query-temp-quota-limit *query-temp-quota*))))
      (or (make-single-column-hash-count node relations)
          (make-projected-integer-hash-count node relations)))))
