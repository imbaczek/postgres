;;;; exec_aggregate.lisp -- Hash aggregation, spill partitions, and aggregate transitions.

(in-package #:pg)

(defparameter +hash-aggregate-max-partition-depth+ 8)

(defun hash-aggregate-group (group-keys environment)
  (let ((values nil) (origins nil))
    (dolist (expr group-keys)
      (multiple-value-bind (value origin)
          (if *datum-origin-capture*
              (eval-expr-with-origin expr environment *query-row-origins*)
              (values (eval-expr expr environment) nil))
        (push value values)
        (push origin origins)))
    (setf values (nreverse values) origins (nreverse origins))
    (values values
            (loop for expr in group-keys for value in values
                  collect (sql-group-value-key value (expr-type expr)))
            (and *datum-origin-capture* (coerce origins 'vector)))))

(defun hash-aggregate-state-row (state)
  (concatenate 'vector (car state) (cdr state)))

(defun hash-aggregate-spill-file (pathname callback)
  "Read spill rows through an owned input stream until EOF or CALLBACK stops."
  (with-query-temp-input (stream pathname)
    (loop for record = (query-spill-read-record stream)
          until (eq record +query-spill-eof+)
          do (check-for-interrupts)
             (let ((*query-row-origins* (and *datum-origin-capture*
                                             (datum-origins-from-spill (second record)))))
               (when (eq (funcall callback (if *datum-origin-capture* (first record) record)) :stop)
                 (return-from hash-aggregate-spill-file :stop)))))
  (values))

(defun hash-aggregate-spill-record (row)
  (if *datum-origin-capture*
      (list row (datum-origins-for-spill *query-row-origins*))
      row))

(defun hash-aggregate-partition-index (key depth)
  (mod (sxhash (cons depth key)) +hash-aggregate-partition-count+))

(defun hash-aggregate-partition-spill (pathname group-keys depth)
  "Partition spill rows into owned files and close outputs before returning paths."
  (let ((paths (make-array +hash-aggregate-partition-count+ :initial-element nil))
        (streams (make-array +hash-aggregate-partition-count+ :initial-element nil))
        (counts (make-array +hash-aggregate-partition-count+ :initial-element 0)))
    (declare (type simple-vector paths streams counts))
    (call-with-query-temp-stream-cleanup
     (lambda ()
       (hash-aggregate-spill-file
        pathname
        (lambda (environment)
          (multiple-value-bind (values key) (hash-aggregate-group group-keys environment)
            (declare (ignore values))
            (let* ((partition (hash-aggregate-partition-index key depth))
                   (stream (or (aref streams partition)
                               (multiple-value-bind (path output) (open-query-temp-output)
                                 (setf (aref paths partition) path
                                       (aref streams partition) output)
                                 output))))
              (query-spill-write-record stream (hash-aggregate-spill-record environment))
              (incf (aref counts partition)))))))
     (lambda (normal-p)
       (dotimes (index (length streams))
         (finish-query-temp-stream (aref streams index) normal-p))))
    (loop for index below (length paths)
          for path = (aref paths index)
          when path collect (cons (aref counts index) path))))

(defun hash-aggregate-delete-partitions (partitions)
  (dolist (partition partitions)
    (delete-query-temp-file (cdr partition)))
  (values))

(defun prepare-hash-aggregate-batch (source group-keys aggregate-count memory-limit)
  "Consume one batch and return its in-memory groups, origins and overflow file.
SOURCE is exhausted before the first group can be returned. The caller owns any
returned overflow file and processes it after the in-memory groups."
  (let ((groups (make-hash-table :test #'equal))
        (group-order nil)
        (state-origins (make-hash-table :test #'eq))
        (memory-used 0)
        (spill-path nil)
        (spill-stream nil)
        (spill-count 0))
    (labels ((make-state (values origins)
               (let ((state (cons (coerce values 'vector)
                                  (make-array aggregate-count :initial-element 0))))
                 (push state group-order)
                 (when origins (setf (gethash state state-origins) origins))
                 state))
             (start-spill ()
               (multiple-value-setq (spill-path spill-stream)
                 (open-query-temp-output)))
             (consume (environment)
               (check-for-interrupts)
               (multiple-value-bind (values key origins)
                   (hash-aggregate-group group-keys environment)
                 (let ((state (gethash key groups)))
                   (cond
                     (state
                      (dotimes (index aggregate-count)
                        (incf (aref (cdr state) index))))
                     ((and spill-stream group-keys)
                      (query-spill-write-record spill-stream (hash-aggregate-spill-record environment))
                      (incf spill-count))
                     (t
                      (let ((entry-size
                              (hash-aggregate-entry-size key values origins)))
                        (when (and group-keys group-order
                                   (> (+ memory-used entry-size) memory-limit))
                          (start-spill))
                        (if spill-stream
                            (progn
                              (query-spill-write-record spill-stream (hash-aggregate-spill-record environment))
                              (incf spill-count))
                            (let ((new-state (make-state values origins)))
                              (setf (gethash key groups) new-state)
                              (incf memory-used entry-size)
                              (dotimes (index aggregate-count)
                                (incf (aref (cdr new-state) index))))))))))))
      ;; COUNT(*) without GROUP BY has one state even when the child is empty.
      (unless group-keys
        (setf (gethash nil groups) (make-state nil nil)))
      (call-with-query-temp-stream-cleanup
       (lambda () (funcall source #'consume))
       (lambda (normal-p) (finish-query-temp-stream spill-stream normal-p)))
      (values (nreverse group-order) state-origins spill-path spill-count))))

(defun partition-hash-aggregate-overflow (path row-count group-keys depth)
  "Return shrinking partitions or indicate that this file needs a sort fallback."
  (when (>= depth +hash-aggregate-max-partition-depth+)
    (return-from partition-hash-aggregate-overflow (values nil t)))
  (let ((partitions (hash-aggregate-partition-spill path group-keys (1+ depth))))
    (if (some (lambda (partition) (>= (car partition) row-count)) partitions)
        (progn
          (hash-aggregate-delete-partitions partitions)
          (values nil t))
        (values partitions nil))))

(defstruct average-transition (sum 0) (count 0))

(defstruct interval-aggregate-transition
  (sum (make-sql-interval 0 0 0))
  (count 0)
  (positive-infinities 0)
  (negative-infinities 0)
  kind)

(defun interval-aggregate-accumulate (state value)
  "Accumulate finite intervals with checked storage arithmetic and count infinities."
  (let ((sign (sql-interval-infinity-sign value)))
    (cond ((eql sign 1) (incf (interval-aggregate-transition-positive-infinities state)))
          ((eql sign -1) (incf (interval-aggregate-transition-negative-infinities state)))
          (t (setf (interval-aggregate-transition-sum state)
                   (sql-interval-add (interval-aggregate-transition-sum state) value nil))
             (incf (interval-aggregate-transition-count state))))))

(defun interval-aggregate-result (state)
  (let ((positive (interval-aggregate-transition-positive-infinities state))
        (negative (interval-aggregate-transition-negative-infinities state))
        (count (interval-aggregate-transition-count state)))
    (cond ((and (plusp positive) (plusp negative)) (ereport "22008" "interval out of range"))
          ((plusp positive) (sql-interval-infinity 1))
          ((plusp negative) (sql-interval-infinity -1))
          ((zerop count) +null+)
          ((eq (interval-aggregate-transition-kind state) :avg)
           (sql-interval-scale (interval-aggregate-transition-sum state) (float count 1d0) t))
          (t (interval-aggregate-transition-sum state)))))

(defstruct float-average-transition
  (count 0.0d0) (sum 0.0d0) (squares 0.0d0))

(defun float-average-accumulate (state input)
  "Update the Youngs-Cramer transition used by PostgreSQL float averages."
  (let* ((value (float input 1.0d0))
         (old-count (float-average-transition-count state))
         (old-sum (float-average-transition-sum state))
         (count (+ old-count 1.0d0))
         (sum nil)
         (squares nil))
    (sb-int:with-float-traps-masked (:overflow :underflow :invalid :divide-by-zero :inexact)
      (setf sum (+ old-sum value))
      (if (plusp old-count)
          (let ((delta (- (* value count) sum)))
            (setf squares (+ (float-average-transition-squares state)
                             (/ (* delta delta) (* count old-count))))
            (when (or (sb-ext:float-infinity-p sum) (sb-ext:float-infinity-p squares))
              (unless (or (sb-ext:float-infinity-p old-sum) (sb-ext:float-infinity-p value))
                (ereport "22003" "value out of range: overflow"))
              (setf squares (sb-kernel:make-double-float #x7ff80000 0))))
          (setf squares (if (or (sb-ext:float-nan-p value) (sb-ext:float-infinity-p value))
                            (sb-kernel:make-double-float #x7ff80000 0) 0.0d0))))
    (setf (float-average-transition-count state) count
          (float-average-transition-sum state) sum
          (float-average-transition-squares state) squares)))

(defstruct sum-transition (value +null+) type)

(defun scalar-aggregate-transition-result (state)
  ;; Grouped and window aggregates share finalization: empty SUM/AVG is NULL,
  ;; exact totals are bounded at output, and AVG uses numeric division scale.
  (cond ((interval-aggregate-transition-p state) (interval-aggregate-result state))
        ((float-average-transition-p state)
         (if (zerop (float-average-transition-count state)) +null+
             (sb-int:with-float-traps-masked (:invalid :divide-by-zero :overflow :underflow :inexact)
               (/ (float-average-transition-sum state) (float-average-transition-count state)))))
        ((average-transition-p state)
         (if (zerop (average-transition-count state)) +null+
             (let ((sum (average-transition-sum state)))
               (if (sql-numeric-special-p sum) sum
                   (sql-numeric-division
                    (sql-numeric-result (sql-numeric-coefficient sum) (sql-numeric-scale sum))
                    (average-transition-count state))))))
        ((sum-transition-p state)
         (let ((value (sum-transition-value state)))
           (if (and (eq (sum-transition-type state) :numeric) (not (eq value +null+))
                    (not (sql-numeric-special-p value)))
               (let ((result (sql-numeric-result (sql-numeric-coefficient value) (sql-numeric-scale value))))
                 (if (integerp value) (sql-decimal-coefficient result) result))
               value)))
        (t state)))

(defstruct json-aggregate-transition
  ;; The spool and pending buffer hold encoded UTF-8, not input datums.  ROWS
  ;; counts inputs, not spool records; BYTES includes the opening delimiter.
  type spool (bytes 0) (rows 0) pending)

(defvar *json-aggregate-output-max-bytes* (- #x3fffffff 4))

(defun check-json-aggregate-output-size (bytes)
  (when (> bytes *json-aggregate-output-max-bytes*)
    (ereport "54000" "JSON aggregate exceeds the maximum size"))
  bytes)

(defun spool-json-aggregate-chunk (state octets)
  ;; Coalesce whole UTF-8 fragments without splitting codepoints.  Copy pending
  ;; before resetting it; an oversized chunk follows any pending data directly.
  (let ((pending (json-aggregate-transition-pending state))
        (spool (json-aggregate-transition-spool state)))
    (if (null pending)
        (query-row-spool-append spool octets)
        (progn
          (when (> (+ (length pending) (length octets)) (array-total-size pending))
            (when (plusp (length pending))
              (query-row-spool-append spool (copy-seq pending))
              (setf (fill-pointer pending) 0)))
          (if (> (length octets) (array-total-size pending))
              (query-row-spool-append spool octets)
              (let ((offset (length pending)))
                (incf (fill-pointer pending) (length octets))
                (replace pending octets :start1 offset)))))))

(defun append-json-aggregate-value (state value)
  ;; Render now to freeze session-dependent formatting and enforce the byte cap
  ;; before later inputs.  A failed transition must be closed, not resumed.
  ;; NULL inputs render as JSON null; structured types use C's newline separator.
  (let* ((spool (json-aggregate-transition-spool state))
         (type (json-aggregate-transition-type state))
         (out
           (make-instance
            'logical-utf8-output-stream
            :buffer
            (lambda (octets)
              (check-for-interrupts)
              (let ((bytes (check-json-aggregate-output-size
                            (+ (json-aggregate-transition-bytes state) (length octets)))))
                (spool-json-aggregate-chunk state octets)
                (setf (json-aggregate-transition-bytes state) bytes))))))
    (when (query-row-spool-sealed-p spool)
      (error "Cannot append to a sealed JSON aggregate"))
    (if (zerop (json-aggregate-transition-rows state))
        (write-char #\[ out)
        (progn
          (write-string ", " out)
          (when (and (not (eq value +null+))
                     (or (eq type :record) (eq type :int2vector) (sql-array-element-type type)))
            (terpri out)
            (write-char #\Space out))))
    (sql-write-json value type out)
    (logical-flush-utf8-output out)
    (incf (json-aggregate-transition-rows state))))

(defun json-aggregate-result (state &optional (seal-p t))
  ;; No inputs yield SQL NULL.  Include the closing bracket in the size check.
  ;; Group finalization seals the spool; window snapshots leave it writable and
  ;; read its prefix followed by the live pending buffer without changing either.
  (when (zerop (json-aggregate-transition-rows state))
    (return-from json-aggregate-result +null+))
  (check-json-aggregate-output-size (1+ (json-aggregate-transition-bytes state)))
  (let ((spool (json-aggregate-transition-spool state)))
    (when seal-p (query-row-spool-seal spool))
    (with-output-to-string (out)
      (map-query-row-spool-prefix
       spool
       (lambda (octets index)
         (declare (ignore index))
         (write-string (sb-ext:octets-to-string octets :external-format :utf-8) out)
         nil))
      (let ((pending (json-aggregate-transition-pending state)))
        (when (plusp (length pending))
          (write-string (sb-ext:octets-to-string pending :end (length pending)
                                                         :external-format :utf-8) out)))
      (write-char #\] out))))

(defun make-aggregate-transition-states (descriptors)
  (let ((budget (max 1 (floor (effective-query-work-memory-bytes) (max 1 (length descriptors))))))
    (map 'vector (lambda (descriptor)
                   (ecase (getf descriptor :kind)
                     ((:count :count-expr) 0)
                     ((:min :max) +null+)
                     (:sum (if (eq (getf descriptor :type) :interval)
                               (make-interval-aggregate-transition :kind :sum)
                               (make-sum-transition :type (getf descriptor :type))))
                     (:avg (case (getf descriptor :type)
                             (:interval (make-interval-aggregate-transition :kind :avg))
                             (:float8 (make-float-average-transition))
                             (otherwise (make-average-transition))))
                     (:array-agg (make-query-row-spool budget))
                     (:json-agg
                      ;; Share the budget between pending fragments and spool.
                      (let ((capacity (min 4096 (floor budget 2))))
                        (make-json-aggregate-transition
                         :type (expr-type (getf descriptor :input))
                         :spool (make-query-row-spool (- budget capacity))
                         :pending (make-array capacity :element-type '(unsigned-byte 8)
                                                       :fill-pointer 0))))))
         descriptors)))

(defun close-aggregate-transition-states (states)
  (when states
    (loop for state across states
          for spool = (cond ((query-row-spool-p state) state)
                            ((json-aggregate-transition-p state)
                             (json-aggregate-transition-spool state)))
          when spool
            do (close-query-row-spool spool)
               (when (query-row-spool-pathname spool)
                 (delete-query-temp-file (query-row-spool-pathname spool))))))

(defun sum-aggregate-transition (state value result-type)
  "Match C's NULL start, int64 int2/int4 accumulator, and exact numeric totals."
  (if (eq value +null+) state
      (let ((total (cond ((eq state +null+) value)
                         ((member result-type '(:float4 :float8)) (sql-float-arithmetic "+" state value))
                         (t (sql-numeric-accumulate state value)))))
        (if (eq result-type :int8)
            ;; numeric.c:int2_sum/int4_sum use plain int64 addition, which the
            ;; pinned C build wraps; SUM(int8/numeric) retains a wider total.
            (let ((bits (logand total #xffffffffffffffff)))
              (if (logbitp 63 bits) (- bits (ash 1 64)) bits))
            total))))

(defun step-aggregate-transition-origins (states descriptors inputs input-origins result-origins offset)
  "Keep the first MIN/MAX datum origin until another non-NULL transition."
  (when result-origins
    (loop for descriptor in descriptors for i from 0
          for value = (aref inputs (+ offset i))
          when (and (member (getf descriptor :kind) '(:min :max))
                    (not (eq value +null+)))
            do (setf (aref result-origins i)
                     (if (eq (aref states i) +null+)
                         (and input-origins (aref input-origins (+ offset i)))
                         nil)))))

(defun step-aggregate-transition-states (states descriptors inputs offset)
  (loop for descriptor in descriptors for index from 0
        for state = (aref states index)
        for value = (aref inputs (+ offset index))
        do (ecase (getf descriptor :kind)
             (:count (incf (aref states index)))
             (:count-expr (unless (eq value +null+) (incf (aref states index))))
             (:sum (if (interval-aggregate-transition-p state)
                       (unless (eq value +null+) (interval-aggregate-accumulate state value))
                       (setf (sum-transition-value state)
                             (sum-aggregate-transition (sum-transition-value state) value (getf descriptor :type)))))
             ((:min :max)
              (unless (eq value +null+)
                (when (or (eq state +null+)
                          (if (eq (getf descriptor :kind) :min)
                              (not (plusp (compare-3way value state)))
                              (not (minusp (compare-3way value state)))))
                  (setf (aref states index) value))))
             (:avg
              (unless (eq value +null+)
                (cond ((interval-aggregate-transition-p state) (interval-aggregate-accumulate state value))
                      ((float-average-transition-p state) (float-average-accumulate state value))
                      (t (setf (average-transition-sum state)
                               (sql-numeric-accumulate (average-transition-sum state) value))
                         (incf (average-transition-count state))))))
             (:array-agg (query-row-spool-append state value))
             (:json-agg (append-json-aggregate-value state value)))))

(defun aggregate-transition-results (states descriptors &optional (seal-p t))
  "Return typed group results, or snapshot appendable window transitions."
  (map 'vector
       (lambda (state descriptor)
         (cond ((json-aggregate-transition-p state) (json-aggregate-result state seal-p))
               ((query-row-spool-p state)
                (if (zerop (query-row-spool-count state)) +null+
                    (let ((result (make-array (query-row-spool-count state))))
                      (if seal-p
                          (progn
                            (query-row-spool-seal state)
                            (map-query-row-spool state (lambda (value index)
                                                         (check-for-interrupts)
                                                         (setf (aref result index) value))))
                          (map-query-row-spool-prefix
                           state (lambda (value index)
                                   (setf (aref result index) (copy-query-sort-value value)))))
                      (make-sql-array :element-type-id (sql-array-element-type (getf descriptor :type))
                                      :elements result :dimensions (list (length result))
                                      :lower-bounds (list 1)))))
               (t (scalar-aggregate-transition-result state))))
       states descriptors))

(defun aggregate-input-row (environment group-keys descriptors)
  "Evaluate inputs before spilling; replay never repeats scalar side effects."
  (let* ((expressions (append group-keys (mapcar (lambda (d) (getf d :input)) descriptors)))
         (values (make-array (length expressions) :initial-element +null+))
         (origins (and *datum-origin-capture*
                       (make-array (length expressions) :initial-element nil))))
    (loop for expression in expressions for i from 0
          when expression
            do (multiple-value-bind (value origin)
                   (if *datum-origin-capture*
                       (eval-expr-with-origin expression environment *query-row-origins*)
                       (values (eval-expr expression environment) nil))
                 (setf (aref values i) value)
                 (when origins (setf (aref origins i) origin))))
    (values values origins)))

(declaim (ftype function make-stored-routine-set-iterator))
