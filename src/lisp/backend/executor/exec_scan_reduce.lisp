;;;; Reduce aggregate inputs on heap pages and covering or bitmap scans.

(in-package #:pg)

(defun reduce-scalar-heap (table snapshot read-value fallback descriptors &optional metadata slots column block-path)
  "Apply scalar transitions in physical tuple order. Timed scans
include page acquisition, skipped tuples and EOF, excluding each transition."
  (let ((states (when descriptors (make-aggregate-transition-states descriptors)))
        (kinds (map 'simple-vector (lambda (descriptor) (getf descriptor :kind)) descriptors))
        ;; Unlike a filter literal, both extrema operands come from the
        ;; same physical decoder. Bind its exact representation here.
        (compare (case (and column (expr-type column))
                   ((:float4 :float8) #'sql-float-compare)
                   (:numeric #'sql-numeric-compare)
                   ((:text :varchar) #'sql-string-compare)
                   (otherwise #'compare-3way)))
        (timed (and metadata (eq *query-plan-instrumentation-p* t)))
        (started nil)
        (first-p t))
    (labels ((visit (page my-xid cache measure-p)
               (let ((accepted 0))
                 (declare (type fixnum accepted))
                 (do-visible-scalar-values (value page snapshot my-xid cache read-value fallback)
                   (incf accepted)
                   (when measure-p
                     (incf (plan-node-metadata-actual-row-count metadata))
                     (record-plan-pull-time metadata (shiftf started nil) first-p)
                     (setf first-p nil))
                   (when states
                     (step-scan-aggregate-states states kinds value slots compare))
                   (when measure-p (setf started (funcall *statement-observation-clock*))))
                 accepted))
             (reduce-page (page my-xid cache)
               ;; Keep clock and metadata checks out of the untimed tuple loop.
               (declare (inline visit))
               (if timed (visit page my-xid cache t) (visit page my-xid cache nil))))
      (declare (dynamic-extent #'reduce-page))
      (unwind-protect
           (let ((usage (and metadata *statement-resource-usage*)))
             (when metadata (incf (plan-node-metadata-actual-loops metadata)))
             (when timed (setf started (funcall *statement-observation-clock*)))
             (let ((count (unwind-protect
                               (if usage
                                   (with-plan-resource-target (metadata usage)
                                     (map-heap-scan-pages table #'reduce-page block-path))
                                   (map-heap-scan-pages table #'reduce-page block-path))
                            (when started (record-plan-pull-time metadata started first-p)))))
               (when (and metadata (not timed))
                 (incf (plan-node-metadata-actual-row-count metadata) count))
               (if descriptors (aggregate-transition-results states descriptors) count)))
        (close-aggregate-transition-states states)))))

(defun fixed-aggregate-layout (columns descriptors &optional multiple-p)
  "Check every direct argument against the physical prefix before using
its offsets. Shared-column readers need no prefix for a single argument."
  (multiple-value-bind (slots width) (plain-aggregate-slots nil descriptors)
    (when (and slots (<= width (length columns))
               (or (not multiple-p)
                   (some (lambda (slot) (and slot (< slot (1- width)))) slots))
               (loop for slot across slots for descriptor in descriptors
                     always (or (not slot)
                                (eq (expr-type (getf descriptor :input))
                                    (pg-column-type (aref columns slot))))))
      (values (make-fixed-heap-row-layout (subseq columns 0 width)) slots))))

(defun aggregate-prefix-fallback (columns row layout)
  (let ((last-slot (1- (length (cdr layout)))))
    (lambda (page start limit)
      (deform-heap-tuple page columns :start start :limit limit
        :metadata :none :destination row :decode-through last-slot))))

(defun bind-float-sum (type slot offset)
  "Keep each running total at the input precision, like float4pl and
float8pl. Generic SUM boxes both the fetched double and every addition.
The page loop masks traps. A NIL page requests the result."
  (macrolet ((bind (precision reader slot offset)
               `(let ((total (make-array 1 :element-type ',precision))
                      (seen nil))
                  (lambda (page input)
                    (cond ((null page) (if seen (aref total 0) +null+))
                          ((and (vectorp input) (eq (svref input ,slot) +null+)) nil)
                          (t
                           (let ((value (the ,precision
                                             (if (vectorp input) (svref input ,slot)
                                                 (,reader page (+ input ,offset))))))
                             (if seen
                                 (let* ((old (aref total 0)) (sum (+ old value)))
                                   (when (and (sb-ext:float-infinity-p sum)
                                              (not (sb-ext:float-infinity-p old))
                                              (not (sb-ext:float-infinity-p value)))
                                     (ereport "22003" "value out of range: overflow"))
                                   (setf (aref total 0) sum))
                                 (setf (aref total 0) value seen t)))
                           nil))))))
    (ecase type
      (:float4 (bind single-float heap-read-float4 slot offset))
      (:float8 (bind double-float heap-read-float8 slot offset)))))

(defun bind-integer-sum (slot field)
  "Use the same checked int2_sum/int4_sum transition on both tuple layouts."
  (let ((total +null+) (reader (cdr field)) (offset (car field)))
    (lambda (page input)
      (if page
          (setf total (sum-small-integer-transition
                       total (if (vectorp input) (svref input slot)
                                 (funcall reader page (+ input offset)))))
          total))))

(defun bind-integer-extreme (kind type slot field)
  "Keep extrema in a signed word. Calling the generic field reader for
each MIN and MAX would box the same wide bigint twice per tuple."
  (let ((best (make-array 1 :element-type '(signed-byte 64)))
        (seen nil)
        (offset (car field))
        (reader (cdr field)))
    (lambda (page input)
      (cond ((null page) (if seen (aref best 0) +null+))
            ((and (vectorp input) (eq (svref input slot) +null+)) nil)
            (t
             (let ((value (the (signed-byte 64)
                               (cond ((vectorp input) (svref input slot))
                                     ((eq type :int8) (heap-read-int8 page (+ input offset)))
                                     (t (funcall reader page (+ input offset)))))))
               (when (or (not seen)
                         (if (eq kind :min) (< value (aref best 0)) (> value (aref best 0))))
                 (setf (aref best 0) value seen t)))
             nil)))))

(defun bind-uuid-extreme (kind slot offset)
  "Compare in place like uuid_internal_cmp. The winner must outlive
both pinned pages and deformed rows, so each transition owns one UUID."
  (let ((best nil))
    (lambda (page input)
      (cond ((null page) (or best +null+))
            ((and (vectorp input) (eq (svref input slot) +null+)) nil)
            (t
             (let ((bytes (if (vectorp input) (sql-uuid-bytes (svref input slot)) page))
                   (start (if (vectorp input) 0 (+ input offset))))
               (when (or (not best)
                         (let ((cmp (compare-octet-vector-to-span (sql-uuid-bytes best)
                                                                  bytes start +sql-uuid-size+)))
                           (if (eq kind :min) (plusp cmp) (minusp cmp))))
                 (setf best (sql-uuid-from-octets bytes start best))))
             nil)))))

(defun bind-fixed-scan-step (descriptor slot layout)
  "Bind one transition to a canonical tuple offset or a borrowed fallback row."
  (case (getf descriptor :kind)
    ((:sum :min :max)
     (let ((type (getf descriptor :type))
           (kind (getf descriptor :kind))
           (input (expr-type (getf descriptor :input)))
           (field (svref (cdr layout) slot)))
       (cond ((and (eq kind :sum) (member type '(:float4 :float8)) (eq type input))
              (bind-float-sum type slot (car field)))
             ((and (eq kind :sum) (eq type :int8) (member input '(:int2 :int4)))
              (bind-integer-sum slot field))
             ((and (member kind '(:min :max)) (eq type input))
              (case type
                ((:int2 :int4 :int8) (bind-integer-extreme kind type slot field))
                (:uuid (bind-uuid-extreme kind slot (car field))))))))
    ((:count :count-expr)
     (let ((count 0))
       (lambda (page input)
         (if page
             (unless (and slot (vectorp input) (eq (svref input slot) +null+))
               (incf count))
             count))))))

(defun reduce-fixed-scan-steps (table snapshot columns layout steps)
  "Read canonical fields directly into typed totals. Mask traps once per
page, restoring modes before unpinning the page even on SQL overflow."
  (let* ((natts (length columns))
         (fallback (aggregate-prefix-fallback columns (make-array natts) layout))
         (reader (lambda (page start limit infomask)
                   (when (and (canonical-inline-heap-row-p page start limit infomask natts)
                              (<= (+ start (car layout)) limit))
                     (values start t)))))
    (flet ((visit (page my-xid cache)
             (let ((accepted 0))
               (declare (type fixnum accepted))
               (sb-int:with-float-traps-masked (:overflow :underflow :invalid :divide-by-zero :inexact)
                 (do-visible-scalar-values (input page snapshot my-xid cache reader fallback)
                   (incf accepted)
                   (dotimes (i (length steps))
                     (funcall (svref steps i) page input))))
               accepted)))
      (declare (dynamic-extent #'visit))
      (map-heap-scan-pages table #'visit))
    (map 'vector (lambda (step) (funcall step nil nil)) steps)))

(defun make-bound-aggregate-reduction (table snapshot columns descriptors layout slots)
  "Bind direct fixed-width transitions in descriptor order. Unless all
can consume a field directly, use the shared prefix for the entire row."
  (let ((steps (map 'simple-vector
                    (lambda (descriptor slot)
                      (bind-fixed-scan-step descriptor slot layout))
                    descriptors slots)))
    (when (every #'identity steps)
      (make-sql-iterator
       (lambda ()
         (when steps
           (values (reduce-fixed-scan-steps table snapshot columns layout (shiftf steps nil)) t)))))))

(defun make-fixed-aggregate-reader (columns layout slots)
  "Bind arguments from multiple columns once, as in ExecBuildAggTrans.
Borrow one fixed prefix until the transitions finish. NULL-bearing and older
tuples use the ordinary decoder through the same last required column."
  (let* ((row (make-array (length columns)))
         (read-prefix (make-scan-slot-reader columns row nil nil layout)))
    (values
     (lambda (page start limit infomask)
       (when (funcall read-prefix page start limit infomask)
         (values row t)))
     (aggregate-prefix-fallback columns row layout)
     slots)))

(defun make-computed-aggregate-reader (columns descriptors)
  "Project bound scalar arguments while visiting a fixed-width tuple.
Only context-free readers may run under the page lease. Return a vector
even for one argument, since a bare SQL false would reject the row."
  (when (every #'plain-scalar-aggregate-p descriptors)
    (let ((layout (make-fixed-heap-row-layout columns)))
      (when layout
        (let* ((size (length descriptors))
               (scratch (make-array size :initial-element +null+)))
          (multiple-value-bind (evaluate needs-context)
              (bind-ungrouped-scalar-inputs descriptors scratch)
            (unless needs-context
              (multiple-value-bind (reader fallback) (make-fixed-aggregate-reader columns layout nil)
                (values
                 (lambda (page start limit infomask)
                   (let ((row (funcall reader page start limit infomask)))
                     (when row
                       (funcall evaluate row)
                       (values scratch t))))
                 (lambda (page start limit)
                   (funcall evaluate (funcall fallback page start limit))
                   scratch)
                 (coerce (loop for i below size collect i) 'simple-vector))))))))))

(defun make-bitmap-count-iterator (table path snapshot reader fallback)
  "Apply the full scalar predicate to each visible candidate. As with
the heap reduction, return one count to the plain COUNT(*) consumer."
  (let ((environment (copy-query-datum *lateral-outer-environment*)))
    (make-sql-iterator
     (lambda ()
       (when reader
         (let ((count 0))
           (do-visible-bitmap-tuples (page start length infomask block offnum) (table path snapshot environment)
             (when (read-visible-scalar-value reader fallback page start (+ start length) infomask)
               (incf count)))
           (setf reader nil fallback nil environment nil)
           (values count t)))))))

(defun aggregate-index-return-layout (index table descriptors slots)
  "Use the typed image alone if it covers every transition input.
On rows without NULLs, a trailing COUNT argument needs only the header.
The private transition row goes straight to STEP-SCAN-AGGREGATE-STATES.
Neither a filter nor any other consumer may see its non-NULL markers."
  (let* ((image (when (index-stores-tuple-p index) (index-tuple-columns index table)))
         (positions (map 'simple-vector (lambda (column) (1- (pg-column-attnum column))) image))
         (width 0))
    (loop for slot across slots for descriptor in descriptors
          ;; Scatter writes each occurrence. A trailing copy of a value
          ;; argument must never overwrite that value with a COUNT marker.
          when slot do (let ((pos (position slot positions :from-end t)))
                         (when (or (null pos) (index-scale-column-p (aref image pos) table))
                           (return-from aggregate-index-return-layout nil))
                         (unless (eq (getf descriptor :kind) :count-expr)
                           (setf width (max width (1+ pos))))))
    (let* ((layout (index-return-layout index table :image-only-p t))
           (reader (btree-return-layout-image layout))
           (fixed (and (< width (length image)) (make-fixed-heap-row-layout (subseq image 0 width))))
           (prefix (and fixed (make-scan-slot-reader image (btree-return-layout-buffer layout) nil nil fixed))))
      (when prefix
        (setf (btree-return-layout-image layout)
              (lambda (page start limit row buffer)
                (declare (type (simple-array (unsigned-byte 8) (*)) page)
                         (type (unsigned-byte 16) start limit) (inline page-u16))
                (if (funcall prefix page start limit (page-u16 page (+ start +heap-tuple-infomask-off+)))
                    (loop for slot across positions for i from 0
                          do (setf (svref row slot) (if (< i width) (svref buffer i) t)))
                    (funcall reader page start limit row buffer)))))
      layout)))

(defun make-scalar-index-only-reduction (scan qual relations descriptors)
  "Compile a private projection for a terminal, ungrouped aggregate.
Require the same post-admission filter proof as the ordinary iterator.
The index scan still owns its snapshot, checks the VM and fetches each miss."
  (let* ((slots (plain-aggregate-slots nil descriptors))
         (input (and slots
                     (make-terminal-index-only-input
                      scan qual relations
                      (lambda (index table)
                        (aggregate-index-return-layout index table descriptors slots))))))
    (when input (make-ungrouped-scalar-iterator input descriptors nil nil slots))))

(defun make-scalar-heap-reduction (child relations &optional descriptors)
  "Consume an admitted scan directly. Block-range candidates use the
same visible row tests as a full scan. With no descriptors the caller
accepts COUNT(*) markers."
  (let* ((filtered (eq (first child) :filter))
         (scan (if filtered (third child) child))
         (indexed (and filtered (eq (first scan) :index-scan)))
         (bitmap-count (and filtered (null descriptors) (eq (first scan) :bitmap-heap-scan)))
         (relation (when (or bitmap-count indexed (eq (first scan) :seq-scan)) (physical-scan-relation scan relations)))
         (block-path (when indexed
                       (let ((path (physical-scan-path scan relation)))
                         (when (block-range-index-p (select-scan-path-index path)) path))))
         (index-count (and indexed (not block-path) (not descriptors)
                           (or (jsonb-column-literal (second child))
                               (btree-index-p (select-scan-path-index (physical-scan-path scan relation))))))
         ;; Instrumented filters need the row count before rejection.
         (metadata (unless filtered (active-node-metadata scan))))
    (when (and descriptors (eq (first scan) :index-only-scan))
      (return-from make-scalar-heap-reduction
        (make-scalar-index-only-reduction scan (when filtered (second child)) relations descriptors)))
    (when (and (or filtered descriptors) (or block-path bitmap-count index-count (eq (first scan) :seq-scan))
               (or metadata (not *query-plan-instrumentation-p*)) (not *datum-origin-capture*)
               (not *select-toast-slice-plan*) (not *statement-statistics-store*))
      (let* ((column (if filtered (shared-aggregate-column descriptors)
                         (shared-aggregate-column descriptors '(:int2 :int4 :int8 :uuid :float4 :float8 :numeric :text :varchar))))
             (slot (and column (1- (second column))))
             (table (direct-aggregate-scan-table relation))
             (columns (and table (pg-class-columns table)))
             (snapshot *current-snapshot*))
        (when table
          ;; Even a shared column benefits from typed transitions when
          ;; a scalar read would allocate a UUID or box a wide number.
          (let ((typed (and (not metadata)
                            (some (lambda (d)
                                    (case (getf d :kind)
                                      (:sum (member (getf d :type) '(:float4 :float8)))
                                      ((:min :max) (member (getf d :type) '(:uuid :int8)))))
                                  descriptors))))
            (multiple-value-bind (layout arguments)
                (when (and (not filtered) (or (not slot) typed))
                  (fixed-aggregate-layout columns descriptors (not typed)))
              (when (and layout (not metadata))
                (let ((iterator (make-bound-aggregate-reduction table snapshot columns descriptors layout arguments)))
                  (when iterator (return-from make-scalar-heap-reduction iterator))))
              (multiple-value-bind (reader fallback slots)
                  (cond ((or (null descriptors)
                             (and slot (< -1 slot (length columns))
                                  (eq (expr-type column) (pg-column-type (aref columns slot)))))
                         (make-aggregate-value-reader table slot (and filtered (second child)) snapshot))
                        (layout (make-fixed-aggregate-reader columns layout arguments))
                        ((and (not filtered) (not metadata))
                         (make-computed-aggregate-reader columns descriptors)))
                (when reader
                  (when bitmap-count
                    (return-from make-scalar-heap-reduction
                      (make-bitmap-count-iterator table (physical-scan-path scan relation) snapshot reader fallback)))
                  (when index-count
                    (return-from make-scalar-heap-reduction
                      (make-physical-index-iterator
                       scan relations relation
                       :project-visible
                       (lambda (page start limit infomask)
                         (when (read-visible-scalar-value reader fallback page start limit infomask)
                           1)))))
                  (make-sql-iterator
                   (lambda ()
                     (when reader
                       ;; A suspended portal need not retain the last deformed row.
                       (values (reduce-scalar-heap table snapshot (shiftf reader nil)
                                                   (shiftf fallback nil) descriptors metadata slots column block-path) t)))))))))))))
