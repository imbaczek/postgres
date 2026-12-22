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
                  collect (let ((type (expr-type expr)))
                            (when (and (not (eq value +null+))
                                       (plusp (sql-type-collation-oid type))
                                       (zerop (expr-collation expr)))
                              (ereport "42P22"
                                       "could not determine which collation to use for string hashing"
                                       :hint "Use the COLLATE clause to set the collation explicitly."))
                            (sql-group-value-key value type)))
            (and *datum-origin-capture* (coerce origins 'vector)))))

(defun hash-aggregate-state-row (state)
  (if (cdr state) (concatenate 'vector (car state) (cdr state)) (car state)))

(defun hash-aggregate-spill-file (pathname callback)
  "Read spill rows through an owned input stream until EOF or CALLBACK stops."
  (with-query-temp-input (stream pathname nil t)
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

(defun hash-aggregate-key-hash (key)
  "Hash every part of a canonical grouping key.
SBCL's SXHASH limits cons traversal and can miss the datum within a typed key."
  (let ((hash 2166136261))
    (labels ((mix (value)
               (setf hash (ldb (byte 32 0) (* (logxor hash value) 16777619))))
             (walk (part)
               (loop while (consp part)
                     do (mix 1)
                        (walk (car part))
                        (setf part (cdr part)))
               (mix (ldb (byte 32 0) (sxhash part)))))
      (walk key)
      (logxor hash (ash hash -8) (ash hash -16)))))

(defun hash-aggregate-partition-index (key depth)
  ;; Power-of-two fanout, with fresh hash bits at each spill level.
  (let ((bits (integer-length (1- +hash-aggregate-partition-count+))))
    (ldb (byte bits (* bits (max 0 (1- depth))))
         (hash-aggregate-key-hash key))))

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
                               (multiple-value-bind (path output) (open-query-temp-output nil t)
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

(declaim (inline increment-hash-aggregate-counts))

(defun increment-hash-aggregate-counts (counts count row count-slot)
  (if count-slot
      (incf (aref counts (aref row count-slot)))
      (dotimes (index count) (incf (aref counts index)))))

(defun prepare-hash-aggregate-batch (source group-keys aggregate-count memory-limit &optional count-slot)
  "Consume one batch and return its in-memory groups, origins and overflow file.
SOURCE is exhausted before the first group can be returned. The caller owns any
returned overflow file and processes it after the in-memory groups.
A NIL AGGREGATE-COUNT retains each group's first input vector, including
its payload after the keys. A zero count retains only the grouping values.
COUNT-SLOT selects the counter to increment from a tagged set-operation row."
  (let ((retain-row-p (null aggregate-count))
        (count (or aggregate-count 0))
        (groups (make-hash-table :test #'equal
                                 :hash-function #'hash-aggregate-key-hash))
        (group-order nil)
        (state-origins (make-hash-table :test #'eq))
        (memory-used 0)
        (spill-path nil)
        (spill-stream nil)
        (spill-count 0))
    (labels ((make-state (values origins environment)
               (let ((state (if retain-row-p
                                (cons (copy-query-sort-value environment) nil)
                                (cons (coerce values 'vector)
                                      (make-array count :initial-element 0)))))
                 (push state group-order)
                 (when origins
                   (setf (gethash state state-origins)
                         (if retain-row-p (copy-seq origins) origins)))
                 state))
             (start-spill ()
               (multiple-value-setq (spill-path spill-stream)
                 (open-query-temp-output nil t)))
             (consume (environment)
               (check-for-interrupts)
               (multiple-value-bind (values key origins)
                   (hash-aggregate-group group-keys environment)
                 (when retain-row-p
                   (setf origins (and *datum-origin-capture* *query-row-origins*)))
                 (let ((state (gethash key groups)))
                   (cond
                     (state
                      (increment-hash-aggregate-counts (cdr state) count environment count-slot))
                     ((and spill-stream group-keys)
                      (query-spill-write-record spill-stream (hash-aggregate-spill-record environment))
                      (incf spill-count))
                     (t
                      (let ((entry-size
                              (+ (hash-aggregate-entry-size key values origins)
                                 (if retain-row-p (query-spill-value-size environment) 0))))
                        (when (and group-keys group-order
                                   (> (+ memory-used entry-size) memory-limit))
                          (start-spill))
                        (if spill-stream
                            (progn
                              (query-spill-write-record spill-stream (hash-aggregate-spill-record environment))
                              (incf spill-count))
                            (let ((new-state (make-state values origins environment)))
                              (setf (gethash (if retain-row-p (copy-query-sort-value key) key) groups)
                                    new-state)
                              (incf memory-used entry-size)
                              (increment-hash-aggregate-counts (cdr new-state) count environment count-slot))))))))))
      ;; COUNT(*) without GROUP BY has one state even when the child is empty.
      (unless (or group-keys count-slot)
        (setf (gethash nil groups) (make-state nil nil #())))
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

(defstruct decimal-total
  "Private SUM or AVG state. SQL decimals are immutable and may still
be in use by another aggregate or a previous window result."
  (coefficient 0 :type integer)
  (scale 0 :type (integer 0 *)))

(defun accumulate-exact-total (total value)
  "Keep integer totals unboxed when possible and reuse one decimal
accumulator after the first scaled input. Only finalization checks bounds."
  (cond ((and (integerp total) (integerp value)) (+ total value))
        ((sql-numeric-special-p total) (sql-numeric-special-arithmetic "+" total value))
        ((sql-numeric-special-p value) value)
        (t
         (let ((state (if (decimal-total-p total) total
                          (make-decimal-total :coefficient (sql-numeric-coefficient total)
                                              :scale (sql-numeric-scale total)))))
           (multiple-value-bind (x y scale)
               (align-numeric-coefficients (decimal-total-coefficient state) (decimal-total-scale state)
                                           (sql-numeric-coefficient value) (sql-numeric-scale value))
             (setf (decimal-total-coefficient state) (+ x y)
                   (decimal-total-scale state) scale))
           state))))

(defun exact-total-result (total)
  "Publish a bounded SQL number without exposing mutable transition state."
  (cond ((decimal-total-p total)
         (sql-numeric-result (decimal-total-coefficient total) (decimal-total-scale total)))
        ((integerp total) (sql-decimal-coefficient (sql-numeric-result total 0)))
        (t total)))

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
             (let ((sum (exact-total-result (average-transition-sum state))))
               (if (sql-numeric-special-p sum) sum
                   (sql-numeric-division sum (average-transition-count state))))))
        ((sum-transition-p state)
         (let ((value (sum-transition-value state)))
           (if (eq (sum-transition-type state) :numeric) (exact-total-result value) value)))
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

(defconstant +string-aggregate-span-elements+ (* 512 1024))

(defstruct string-aggregate-transition
  buffer
  ;; Completed buffers are immutable and newest first. The current buffer
  ;; stays wide after any span has needed non-base characters.
  previous-spans
  seen-p)

(defun copy-string-aggregate-base-span (target source start)
  "Copy a span into a base string until a character requires widening.
Resolve backing arrays once so displacement and fill pointers stay out of the copy loop."
  (declare (type base-string target) (type string source) (type fixnum start))
  (let ((size (length source)))
    (sb-kernel:with-array-data ((output target) (output-start start)
                                                (output-end (the fixnum (+ start size))))
      (declare (type simple-base-string output))
      (sb-kernel:with-array-data ((input source) (input-start 0) (input-end size))
        (if (typep input 'simple-base-string)
            (progn
              (replace output input :start1 output-start :end1 output-end
                                    :start2 input-start :end2 input-end)
              t)
            (locally (declare (type (simple-array character (*)) input))
              (loop for read-index fixnum from input-start below input-end
                    for write-index fixnum from output-start
                    for character = (schar input read-index)
                    unless (typep character 'base-char) do (return nil)
                      do (setf (schar output write-index) character)
                    finally (return t))))))))

#+sbcl
(defun append-short-string-aggregate-span (buffer value delimiter delimiter-length added)
  "Copy short typed inputs into already reserved storage, then extend the fill pointer.
The transition owns BUFFER as a non-displaced adjustable vector."
  (declare (type fixnum delimiter-length added))
  (let* ((start (fill-pointer buffer))
         (middle (+ start delimiter-length))
         (end (+ start added))
         (data (sb-ext:array-storage-vector buffer)))
    (declare (type fixnum start middle end))
    (macrolet ((copy-inputs (target source delimiter-value input-value value-start)
                 `(progn
                    (loop for index of-type fixnum below delimiter-length
                          do (setf (aref (the ,target data) (+ start index))
                                   (aref (the ,source ,delimiter-value) index)))
                    (loop for index of-type fixnum below (- added delimiter-length)
                          do (setf (aref (the ,target data) (+ ,value-start index))
                                   (aref (the ,source ,input-value) index))))))
      (etypecase data
        ((simple-array (unsigned-byte 8) (*))
         (copy-inputs (simple-array (unsigned-byte 8) (*)) (simple-array (unsigned-byte 8) (*))
                      delimiter value middle))
        ((simple-array character (*))
         (copy-inputs (simple-array character (*)) simple-string delimiter value middle))))
    (setf (fill-pointer buffer) end)))

(defun append-string-aggregate-value (state pair)
  "Append a STRING_AGG input, widening an ASCII transition only when needed.
Keep completed spans so a large result does not repeatedly copy its prefix."
  (let* ((arguments (if (sql-array-p pair) (sql-array-elements pair) pair))
         (value (aref arguments 0)))
    (unless (eq value +null+)
      (let* ((delimiter (aref arguments 1))
             (use-delimiter-p (and (string-aggregate-transition-seen-p state)
                                   (not (eq delimiter +null+))))
             (buffer (string-aggregate-transition-buffer state))
             (compact-p (typep buffer 'base-string))
             (delimiter-length (if use-delimiter-p (length delimiter) 0))
             (added (+ delimiter-length (length value)))
             (start (fill-pointer buffer))
             (end (+ start added))
             (span-capacity +string-aggregate-span-elements+))
        #+sbcl
        (when (and (not compact-p) (<= added 16)
                   (<= end (array-total-size buffer))
                   (if (typep buffer 'string)
                       (and (typep value 'simple-string)
                            (or (not use-delimiter-p) (typep delimiter 'simple-string)))
                       (and (typep value '(simple-array (unsigned-byte 8) (*)))
                            (or (not use-delimiter-p)
                                (typep delimiter '(simple-array (unsigned-byte 8) (*)))))))
          (append-short-string-aggregate-span buffer value delimiter delimiter-length added)
          (return-from append-string-aggregate-value
            (setf (string-aggregate-transition-seen-p state) t)))
        (when (and (> end span-capacity) (> end (array-total-size buffer)) (plusp start))
          (let ((next (make-array (max span-capacity added)
                                  :element-type (array-element-type buffer)
                                  :adjustable t :fill-pointer 0)))
            (push buffer (string-aggregate-transition-previous-spans state))
            (setf (string-aggregate-transition-buffer state) next
                  buffer next
                  start 0
                  end added)))
        ;; Keep the existing growth path and support other vector layouts.
        (if (and (not compact-p) (<= added 16))
            (progn
              (when use-delimiter-p
                (loop for element across delimiter do (vector-push-extend element buffer)))
              (loop for element across value do (vector-push-extend element buffer)))
            (let ((value-start (+ start delimiter-length))
                  (capacity (array-total-size buffer)))
              (when (> end capacity)
                (adjust-array buffer (max end (min span-capacity (* 2 capacity)))))
              (setf (fill-pointer buffer) end)
              (unless (and compact-p
                           (or (not use-delimiter-p)
                               (copy-string-aggregate-base-span buffer delimiter start))
                           (copy-string-aggregate-base-span buffer value value-start))
                (when compact-p
                  ;; Discard the partial span while preserving the previous result.
                  (let ((wide (make-array (array-total-size buffer) :element-type 'character
                                                                    :adjustable t :fill-pointer end)))
                    (replace wide buffer :end2 start)
                    (setf (string-aggregate-transition-buffer state) wide
                          buffer wide)))
                (when use-delimiter-p
                  (replace buffer delimiter :start1 start))
                (replace buffer value :start1 value-start))))
        (setf (string-aggregate-transition-seen-p state) t)))))

(defun string-aggregate-result (state)
  "Snapshot the transition into a contiguous result that owns its storage.
Copy completed spans backwards so a later window row can reuse the same state."
  (unless (string-aggregate-transition-seen-p state)
    (return-from string-aggregate-result +null+))
  (let ((tail (string-aggregate-transition-buffer state))
        (previous (string-aggregate-transition-previous-spans state)))
    (if previous
        (let* ((spans (cons tail previous))
               (offset (reduce #'+ spans :key #'length))
               (result (make-array offset :element-type (array-element-type tail))))
          (dolist (span spans result)
            (decf offset (length span))
            (replace result span :start1 offset)))
        (subseq tail 0))))

(defstruct ordered-aggregate-transition
  spool buffer (sequence 0))

(defun ordered-aggregate-sort-order (sort)
  ;; Each key occupies a slot in the evaluated argument row.
  (loop for (position type direction collation) in (getf sort :keys)
        collect (cons (annotate-expression-collation
                       (let ((key (list :sort-output (1+ position) :type type :typmod -1)))
                         ;; Explicit USING can select array_lt without element ordering support.
                         (if (member type '(:xid-array :cstring-array))
                             (nconc key (list :check-array-ordering-p t))
                             key))
                       collation nil)
                      direction)))

(defun make-ordered-aggregate-state (sort budget)
  "Collect bounded runs directly for keys with a known comparison.
Spool record keys so a field comparison can fail during finalization, after
argument evaluation. The explicit arena path opens its arena in finalization
so arena-backed objects cannot outlive that call."
  (let ((order (ordered-aggregate-sort-order sort)))
    (check-query-sort-collations order)
    (if (or *query-sort-arena-limit-bytes*
            (some (lambda (key)
                    (let ((type (second key)))
                      (or (eq type :record)
                          (eq (sql-array-element-type type) :record))))
                  (getf sort :keys)))
        (make-ordered-aggregate-transition :spool (make-compact-query-row-spool budget))
        (multiple-value-bind (slots key-bytes)
            (when (and (>= budget (* 64 1024)) (not (getf sort :distinct-width)))
              (compact-sort-key-slots order))
          (make-ordered-aggregate-transition
           :buffer (make-query-sort-run-buffer :order order :memory-limit budget
                                               :compact-key-slots slots
                                               :compact-key-bytes (or key-bytes 4)))))))

(defun append-ordered-aggregate-row (state row &optional scalar-input-p)
  (let ((spool (ordered-aggregate-transition-spool state)))
    (if spool
        (query-row-spool-append spool (if scalar-input-p (vector row) row))
        (let* ((scalar-p (or scalar-input-p (= (length row) 1)))
               ;; A true key marker identifies a datum in the payload slot.
               (item (make-query-sort-item (ordered-aggregate-transition-sequence state)
                                           scalar-p (if (and scalar-p (not scalar-input-p)) (aref row 0) row))))
          (incf (ordered-aggregate-transition-sequence state))
          (offer-query-sort-run-item (ordered-aggregate-transition-buffer state)
                                     item (projected-sort-item-charge item))))))

(defstruct array-input-aggregate
  spool element-type dimensions lower-bounds (count 0))

(defun append-array-aggregate-input (state value)
  "Enforce matching shapes before staging another ARRAY_AGG(anyarray) input."
  (when (eq value +null+)
    (ereport "22004" "cannot accumulate null arrays"))
  ;; Text input can still supply an unwrapped catalog vector.
  (unless (sql-array-p value)
    (setf value (make-sql-array :element-type-id (array-input-aggregate-element-type state)
                                :elements value :dimensions (list (length value))
                                :lower-bounds '(0))))
  (let* ((dimensions (sql-array-dimensions value))
         (bounds (sql-array-lower-bounds value))
         (count (+ (array-input-aggregate-count state) (length (sql-array-elements value)))))
    (when (> count +max-varlena-array-elements+)
      (ereport "54000" "array size exceeds the maximum allowed (~d)" +max-varlena-array-elements+))
    (cond
      ((array-input-aggregate-dimensions state)
       (unless (and (equal dimensions (array-input-aggregate-dimensions state))
                    (equal bounds (array-input-aggregate-lower-bounds state)))
         (ereport "2202E" "cannot accumulate arrays of different dimensionality")))
      (t
       (unless dimensions (ereport "2202E" "cannot accumulate empty arrays"))
       (when (> (length dimensions) 5)
         (ereport "54000" "number of array dimensions (~d) exceeds the maximum allowed (6)"
                  (1+ (length dimensions))))
       (setf (array-input-aggregate-dimensions state) (copy-list dimensions)
             (array-input-aggregate-lower-bounds state) (copy-list bounds))))
    ;; The transition already owns the common shape and element type.
    (query-row-spool-append (array-input-aggregate-spool state) (sql-array-elements value))
    (setf (array-input-aggregate-count state) count)))

(defun array-input-aggregate-result (state seal-p)
  "Stack input arrays in row order, preserving each inner lower bound."
  (let ((spool (array-input-aggregate-spool state)))
    (when (zerop (query-row-spool-count spool))
      (return-from array-input-aggregate-result +null+))
    (let ((elements (make-array (array-input-aggregate-count state)))
          (offset 0))
      (flet ((append-input (input index)
               (declare (ignore index))
               (check-for-interrupts)
               (if seal-p
                   (replace elements input :start1 offset)
                   (loop for element across input for i from offset
                         do (setf (aref elements i) (copy-query-sort-value element))))
               (incf offset (length input))))
        (if seal-p
            (progn (query-row-spool-seal spool) (map-query-row-spool spool #'append-input))
            (map-query-row-spool-prefix spool #'append-input)))
      (make-sql-array :element-type-id (array-input-aggregate-element-type state)
                      :elements elements
                      :dimensions (cons (query-row-spool-count spool)
                                        (copy-list (array-input-aggregate-dimensions state)))
                      :lower-bounds (cons 1 (copy-list (array-input-aggregate-lower-bounds state)))))))

(defun make-aggregate-transition-state (descriptor budget)
  (ecase (if (getf descriptor :aggregate-sort) :ordered (getf descriptor :kind))
    (:ordered (make-ordered-aggregate-state (getf descriptor :aggregate-sort) budget))
    ((:count :count-expr) 0)
    ((:min :max) +null+)
    (:sum (if (eq (getf descriptor :type) :interval)
              (make-interval-aggregate-transition :kind :sum)
              (make-sum-transition :type (getf descriptor :type))))
    (:avg (case (getf descriptor :type)
            (:interval (make-interval-aggregate-transition :kind :avg))
            (:float8 (make-float-average-transition))
            (otherwise (make-average-transition))))
    (:array-agg
     (let ((element-type (array-aggregate-element-type (expr-type (getf descriptor :input)))))
       (if element-type
           (make-array-input-aggregate :spool (make-compact-query-row-spool budget)
                                       :element-type element-type)
           (make-query-row-spool budget))))
    (:string-agg
     (make-string-aggregate-transition
      :buffer (make-array 0 :adjustable t :fill-pointer 0
                            :element-type (if (eq (getf descriptor :type) :bytea)
                                              '(unsigned-byte 8)
                                              'base-char))))
    (:json-agg
     ;; Share the budget between pending fragments and spool.
     (let ((capacity (min 4096 (floor budget 2))))
       (make-json-aggregate-transition
        :type (expr-type (getf descriptor :input))
        :spool (make-query-row-spool (- budget capacity))
        :pending (make-array capacity :element-type '(unsigned-byte 8)
                                      :fill-pointer 0))))))

(defun make-aggregate-transition-states (descriptors)
  (let ((budget (max 1 (floor (effective-query-work-memory-bytes) (max 1 (length descriptors))))))
    (map 'vector (lambda (descriptor) (make-aggregate-transition-state descriptor budget))
         descriptors)))

(defun close-aggregate-transition-state (state)
  (let ((spool (cond ((query-row-spool-p state) state)
                     ((array-input-aggregate-p state) (array-input-aggregate-spool state))
                     ((ordered-aggregate-transition-p state)
                      (ordered-aggregate-transition-spool state))
                     ((json-aggregate-transition-p state)
                      (json-aggregate-transition-spool state)))))
    (unwind-protect
         (when spool
           (close-query-row-spool spool)
           (when (query-row-spool-pathname spool)
             (delete-query-temp-file (query-row-spool-pathname spool))))
      (when (ordered-aggregate-transition-p state)
        (let ((buffer (ordered-aggregate-transition-buffer state)))
          (when buffer
            (close-query-sort-run-buffer buffer)
            (setf (ordered-aggregate-transition-buffer state) nil)))))))

(defun close-aggregate-transition-states (states)
  (when states
    (loop for state across states do (close-aggregate-transition-state state))))

(defun sum-small-integer-transition (state value)
  "Implement the non-strict int2_sum and int4_sum transitions in numeric.c."
  (cond ((eq value +null+) state)
        ((eq state +null+) value)
        (t
         (let ((total (+ state value)))
           (unless (typep total '(signed-byte 64))
             (ereport "22003" "bigint out of range"))
           total))))

(defun sum-aggregate-transition (state value result-type)
  "Match PostgreSQL's NULL start and result-specific SUM accumulator."
  (cond ((eq result-type :int8) (sum-small-integer-transition state value))
        ((eq value +null+) state)
        ((eq state +null+) value)
        ((member result-type '(:float4 :float8)) (sql-float-arithmetic "+" state value))
        (t (accumulate-exact-total state value))))

(declaim (inline aggregate-transition-retains-origin-p))

(defun aggregate-transition-retains-origin-p (descriptor)
  "Whether an ordinary MIN or MAX can preserve its input datum origin."
  (and (not (getf descriptor :aggregate-sort))
       (member (getf descriptor :kind) '(:min :max))))

(defun step-aggregate-transition-origins (states descriptors inputs input-origins result-origins offset)
  "Keep the first MIN/MAX datum origin until another non-NULL transition."
  (when result-origins
    (loop for descriptor in descriptors for i from 0
          for value = (aref inputs (+ offset i))
          when (and (aggregate-transition-retains-origin-p descriptor)
                    (not (eq value +null+))
                    (not (eq value :aggregate-filter-rejected)))
            do (setf (aref result-origins i)
                     (if (eq (aref states i) +null+)
                         (and input-origins (aref input-origins (+ offset i)))
                         nil)))))

(defun aggregate-transition-strict-input-p (descriptor)
  "Match the transition function's strictness in pg_aggregate.dat and pg_proc.dat.
For supported strict ordered transitions the aggregate has one input."
  (case (getf descriptor :kind)
    ((:count-expr :min :max :percentile-disc :percentile-cont) t)
    (:sum (member (expr-type (getf descriptor :input)) '(:float4 :float8)))
    (:avg (member (expr-type (getf descriptor :input)) '(:int2 :int4 :float4 :float8)))))

(declaim (inline advance-scalar-aggregate))

(defun advance-scalar-aggregate (states index state value kind &optional (compare #'compare-3way))
  "Share transition semantics between the bound and general aggregate loops."
  (ecase kind
    (:count (incf (aref states index)))
    (:count-expr (unless (eq value +null+) (incf (aref states index))))
    (:sum (if (interval-aggregate-transition-p state)
              (unless (eq value +null+) (interval-aggregate-accumulate state value))
              (setf (sum-transition-value state)
                    (sum-aggregate-transition (sum-transition-value state) value (sum-transition-type state)))))
    ((:min :max)
     (unless (eq value +null+)
       (when (or (eq state +null+)
                 (let ((order (funcall compare value state)))
                   (if (eq kind :min) (not (plusp order)) (not (minusp order)))))
         (setf (aref states index) value))))
    (:avg
     (unless (eq value +null+)
       (cond ((interval-aggregate-transition-p state) (interval-aggregate-accumulate state value))
             ((float-average-transition-p state) (float-average-accumulate state value))
             (t (setf (average-transition-sum state)
                      (accumulate-exact-total (average-transition-sum state) value))
                (incf (average-transition-count state))))))))

(defun step-scalar-aggregate-states (states kinds inputs)
  "Advance plain, unfiltered scalar states using prebound kinds and the scratch row."
  (declare (type simple-vector states kinds inputs))
  (dotimes (index (length kinds))
    (advance-scalar-aggregate states index (svref states index)
                              (svref inputs index) (svref kinds index))))

(defun step-aggregate-transition-states (states descriptors inputs offset)
  (loop for descriptor in descriptors for index from 0
        for state = (aref states index)
        for value = (aref inputs (+ offset index))
        unless (eq value :aggregate-filter-rejected)
          do (let ((kind (if (ordered-aggregate-transition-p state) :ordered (getf descriptor :kind))))
               (case kind
                 (:ordered
                  (let ((scalar-input-p (getf (getf descriptor :aggregate-sort) :scalar-input-p)))
                    (unless (and (eq (if scalar-input-p value (aref value 0)) +null+)
                                 (aggregate-transition-strict-input-p descriptor))
                      (append-ordered-aggregate-row state value scalar-input-p))))
                 (:array-agg
                  (if (array-input-aggregate-p state)
                      (append-array-aggregate-input state value)
                      (query-row-spool-append state value)))
                 (:string-agg (append-string-aggregate-value state value))
                 (:json-agg (append-json-aggregate-value state value))
                 (t (advance-scalar-aggregate states index state value kind))))))

(declaim (ftype function make-select-sort-iterator aggregate-transition-results))

(defun call-with-ordered-aggregate-input (state sort function &key reuse-consumed-items-p)
  "Open the completed sort and keep its replay resources alive for FUNCTION."
  (let* ((buffer (ordered-aggregate-transition-buffer state))
         (spool (ordered-aggregate-transition-spool state))
         (order (if buffer (query-sort-run-buffer-order buffer) (ordered-aggregate-sort-order sort)))
         (budget (if buffer (query-sort-run-buffer-memory-limit buffer)
                     (query-row-spool-memory-limit spool)))
         (store nil) (reader nil) (ordered nil))
    (unwind-protect
         (progn
           (setf ordered
                 (if buffer
                     (finish-query-sort-run-buffer buffer nil nil
                                                   (lambda (iterator) (setf ordered iterator))
                                                   reuse-consumed-items-p)
                     (progn
                       (query-row-spool-seal spool)
                       (setf store (adopt-sealed-query-row-spool spool)
                             (ordered-aggregate-transition-spool state) nil
                             reader (make-query-replay-reader store))
                       (make-select-sort-iterator reader order :raw-projection-p t
                                                               :memory-limit budget))))
           (funcall function ordered order budget buffer))
      (unwind-protect
           (close-sql-iterator ordered)
        (unwind-protect
             (close-sql-iterator reader)
          (when store (close-query-replay-store store)))))))

(declaim (inline next-ordered-aggregate-row next-ordered-aggregate-value))

(defun next-ordered-aggregate-row (ordered buffer)
  "Read a sort item or fallback replay row, identifying unwrapped single datums."
  (multiple-value-bind (row present) (sql-iterator-next ordered)
    (if (and present buffer)
        (values (query-sort-item-row row) t (eq (query-sort-item-keys row) t))
        (values row present nil))))

(defun next-ordered-aggregate-value (ordered buffer)
  (multiple-value-bind (row present scalar-p) (next-ordered-aggregate-row ordered buffer)
    (values (when present (if scalar-p row (aref row 0))) present)))

(defun ordered-aggregate-mode (state sort)
  "Return the first most frequent non-NULL value in the aggregate's sort order."
  (call-with-ordered-aggregate-input
   state sort
   (lambda (ordered order budget buffer)
     (declare (ignore order budget))
     (let ((last +null+) (frequency 0) (mode +null+) (mode-frequency 0))
       (loop
         (multiple-value-bind (value present) (next-ordered-aggregate-value ordered buffer)
           (unless present (return))
           (unless (eq value +null+)
             (if (sql-grouping-value-equal-p value last)
                 (incf frequency)
                 (setf last value frequency 1))
             (when (> frequency mode-frequency)
               (setf mode last mode-frequency frequency)))))
       ;; The sort can own arena-backed values that expire when the iterator closes.
       (copy-query-sort-value mode)))))

(defun percentile-rank (fraction count continuous-p)
  "Return the one-based lower rank and interpolation weight for a non-NULL fraction."
  (when (or (sb-ext:float-nan-p fraction) (< fraction 0d0) (> fraction 1d0))
    (ereport "22003" "percentile value ~a is not between 0 and 1"
             (sql-float-output fraction :float8 -9)))
  (if continuous-p
      (let ((position (* fraction (1- count))))
        (multiple-value-bind (row proportion) (floor position)
          (values (1+ row) proportion)))
      (values (max 1 (ceiling (* fraction count))) 0d0)))

(defun ordered-aggregate-input-count (state)
  (let ((spool (ordered-aggregate-transition-spool state)))
    (if spool (query-row-spool-count spool)
        (ordered-aggregate-transition-sequence state))))

(defun read-ordered-percentile-value (ordered buffer)
  (multiple-value-bind (value present) (next-ordered-aggregate-value ordered buffer)
    (unless present (ereport "XX000" "missing row in ordered percentile"))
    value))

(defun interpolate-ordered-percentile (lower upper proportion)
  (if (sql-interval-p lower)
      (sql-interval-add (sql-interval-scale (sql-interval-add upper lower t) proportion nil)
                        lower nil)
      (sb-int:with-float-traps-masked (:invalid :overflow :underflow)
        (+ lower (* proportion (- upper lower))))))

(defun ordered-aggregate-percentile (state sort fraction continuous-p)
  "Select or interpolate the rank for a scalar percentile from sorted non-NULL input."
  (when (eq fraction +null+) (return-from ordered-aggregate-percentile +null+))
  (let ((count (ordered-aggregate-input-count state)))
    (multiple-value-bind (rank proportion) (percentile-rank fraction count continuous-p)
      (if (zerop count) +null+
          (call-with-ordered-aggregate-input
           state sort
           (lambda (ordered order budget buffer)
             (declare (ignore order budget))
             (loop repeat (1- rank) do (check-for-interrupts)
                                       (read-ordered-percentile-value ordered buffer))
             (let ((lower (read-ordered-percentile-value ordered buffer)))
               (if (zerop proportion)
                   (copy-query-sort-value lower)
                   (interpolate-ordered-percentile
                    lower (read-ordered-percentile-value ordered buffer) proportion)))))))))

(defun ordered-aggregate-percentile-array (state sort fractions continuous-p element-type)
  "Fill the fraction array's result slots while reading sorted values at increasing ranks."
  (let ((count (ordered-aggregate-input-count state)))
    (when (or (zerop count) (eq fractions +null+))
      (return-from ordered-aggregate-percentile-array +null+))
    (let* ((values (sql-array-elements fractions))
           (results (make-array (length values) :initial-element +null+))
           (requests
             (loop for fraction across values for index from 0
                   unless (eq fraction +null+)
                     collect (multiple-value-bind (rank proportion)
                                 (percentile-rank fraction count continuous-p)
                               (list rank proportion index)))))
      (when requests
        (call-with-ordered-aggregate-input
         state sort
         (lambda (ordered order budget buffer)
           (declare (ignore order budget))
           (let ((row 0) (previous nil) (current nil))
             (loop for (rank proportion index) in (sort requests #'< :key #'first)
                   for exact-p = (zerop proportion)
                   for target = (if exact-p rank (1+ rank))
                   do (loop while (< row target)
                            do (check-for-interrupts)
                               (setf previous current
                                     current (read-ordered-percentile-value ordered buffer))
                               (incf row))
                      (setf (aref results index)
                            (if exact-p
                                (copy-query-sort-value (if (= row rank) current previous))
                                (interpolate-ordered-percentile previous current proportion))))))))
      (make-sql-array :element-type-id element-type :elements results
                      :dimensions (sql-array-dimensions fractions)
                      :lower-bounds (sql-array-lower-bounds fractions)))))

(defun ordered-aggregate-peer-slots (order)
  "Prepare zero-based slots in the order used by ExecBuildGroupingEqual."
  (let ((slots nil))
    (dolist (entry order slots)
      (push (1- (second (car entry))) slots))))

(defun ordered-aggregate-peer-rows-equal-p (slots left right scalar-p)
  "Compare already evaluated sort keys with SQL NULLs-not-distinct equality."
  (if scalar-p (sql-grouping-value-equal-p left right)
      (loop for slot in slots
            always (sql-grouping-value-equal-p (aref left slot) (aref right slot)))))

(defun hypothetical-input-row-compare (row hypothetical order scalar-p)
  "Compare a sorted transition row to the hypothetical row using the same sort keys."
  (loop for (key . direction) in order
        for slot = (1- (second key))
        for comparison = (order-key-compare (if scalar-p row (aref row slot)) (aref hypothetical slot) direction key)
        unless (zerop comparison) return comparison
          finally (return 0)))

(defun ordered-aggregate-hypothetical (state sort hypothetical kind)
  "Rank the hypothetical row without inserting it into the sort."
  (let* ((count (ordered-aggregate-input-count state))
         (dense-p (eq kind :hypothetical-dense-rank))
         (include-peers-p (eq kind :hypothetical-cume-dist))
         (before
           (if (zerop count) 0
               (call-with-ordered-aggregate-input
                state sort
                (lambda (ordered order budget buffer)
                  (declare (ignore budget))
                  (let ((peer-slots (when dense-p (ordered-aggregate-peer-slots order)))
                        (previous +query-spill-eof+)
                        (before 0))
                    (loop
                      (check-for-interrupts)
                      (multiple-value-bind (row present scalar-p) (next-ordered-aggregate-row ordered buffer)
                        (unless present (return before))
                        (let ((comparison (hypothetical-input-row-compare row hypothetical order scalar-p)))
                          (when (if include-peers-p (plusp comparison) (not (minusp comparison)))
                            (return before)))
                        (unless (and peer-slots (not (eq previous +query-spill-eof+))
                                     (ordered-aggregate-peer-rows-equal-p peer-slots previous row scalar-p))
                          (incf before)
                          (when dense-p (setf previous row)))))))))))
    (ecase kind
      ((:hypothetical-rank :hypothetical-dense-rank) (1+ before))
      (:hypothetical-percent-rank (if (zerop count) 0d0 (/ (float before 1d0) count)))
      (:hypothetical-cume-dist (/ (float (1+ before) 1d0) (1+ count))))))

(defun finish-ordered-aggregate (states index descriptor &optional group)
  "Finish a sorted aggregate and replace its transition in STATES."
  (when (member (getf descriptor :kind)
                '(:hypothetical-rank :hypothetical-dense-rank :hypothetical-percent-rank :hypothetical-cume-dist))
    (return-from finish-ordered-aggregate
      (setf (aref states index)
            (ordered-aggregate-hypothetical
             (aref states index) (getf descriptor :aggregate-sort)
             (map 'vector (lambda (expression) (eval-expr expression group)) (getf descriptor :direct-args))
             (getf descriptor :kind)))))
  (when (eq (getf descriptor :kind) :mode)
    (return-from finish-ordered-aggregate
      (setf (aref states index)
            (ordered-aggregate-mode (aref states index) (getf descriptor :aggregate-sort)))))
  (when (member (getf descriptor :kind) '(:percentile-disc :percentile-cont))
    (let* ((state (aref states index))
           (direct (first (getf descriptor :direct-args)))
           (fraction (eval-expr direct group))
           (sort (getf descriptor :aggregate-sort))
           (continuous-p (eq (getf descriptor :kind) :percentile-cont))
           (value (if (eq (expr-type direct) :float8-array)
                      (ordered-aggregate-percentile-array
                       state sort fraction continuous-p (sql-array-element-type (getf descriptor :type)))
                      (ordered-aggregate-percentile state sort fraction continuous-p))))
      (close-aggregate-transition-state state)
      (return-from finish-ordered-aggregate (setf (aref states index) value))))
  (let* ((state (aref states index))
         (sort (getf descriptor :aggregate-sort))
         (string-agg-p (eq (getf descriptor :kind) :string-agg))
         (plain (list (list* :aggregate-sort nil descriptor)))
         (transition nil)
         (input (make-array 1))
         (previous +query-spill-eof+))
    (unwind-protect
         (call-with-ordered-aggregate-input
          state sort
          (lambda (ordered order budget buffer)
            (let ((distinct-slots (when (getf sort :distinct-width)
                                    (ordered-aggregate-peer-slots order))))
              (setf transition (vector (make-aggregate-transition-state (first plain) budget)))
              (loop
                (multiple-value-bind (row present scalar-p) (next-ordered-aggregate-row ordered buffer)
                  (unless present (return))
                  (unless (and distinct-slots (not (eq previous +query-spill-eof+))
                               (ordered-aggregate-peer-rows-equal-p distinct-slots previous row scalar-p))
                    (setf (aref input 0) (if (or scalar-p string-agg-p) row (aref row 0)))
                    (step-aggregate-transition-states transition plain input 0)
                    (when distinct-slots (setf previous row)))))
              (setf (aref states index) (aref transition 0)
                    transition nil)))
          :reuse-consumed-items-p (and string-agg-p (not (getf sort :distinct-width))))
      (close-aggregate-transition-states transition))))

(defun aggregate-transition-results (states descriptors &optional (seal-p t) group)
  "Complete ordered transitions before finalizing any group result.
Window snapshots keep their transitions open and have no aggregate-local sort."
  (when seal-p
    (loop for descriptor in descriptors for index from 0
          when (ordered-aggregate-transition-p (aref states index))
            do (finish-ordered-aggregate states index descriptor group)))
  (map 'vector
       (lambda (state descriptor)
         (cond ((json-aggregate-transition-p state) (json-aggregate-result state seal-p))
               ((string-aggregate-transition-p state) (string-aggregate-result state))
               ((array-input-aggregate-p state)
                (array-input-aggregate-result state seal-p))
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

(declaim (inline aggregate-filter-passes-p))

(defun aggregate-filter-passes-p (filter environment)
  "An absent FILTER admits the row. A predicate must return SQL TRUE."
  (or (null filter) (eq t (eval-expr filter environment))))

(defun bind-integer-minmax (expression bind-child)
  "Resolve syntax-only GREATEST and LEAST through their common-type descriptor.
As in EEOP_MINMAX, fill private argument slots before comparing."
  (let ((builtin (unless (getf (cdddr expression) :routine-signature)
                   (find-scalar-builtin-signature (second expression) '(:common-type)))))
    (when (and builtin (eq :syntax-only (scalar-builtin-implicit-arguments-p builtin)))
      (let* ((arguments (third expression))
             (readers (mapcar bind-child arguments))
             (values (make-list (length arguments))))
        (when (every #'identity readers)
          (lambda (row)
            (loop for reader in readers for slot on values
                  do (setf (car slot) (funcall reader row)))
            (eval-scalar-builtin builtin values (first arguments) expression)))))))

(defun bind-integer-aggregate-expression (expression &optional window-input-p)
  "Bind short-circuit conditions and checked integer operations for a row.
Ordered keys keep their restricted scalar operators. Window inputs can
also use native calls, simple CASE, COALESCE and integer extrema.
Decline the entire expression if a child needs the general evaluator."
  (when (member (expr-type expression) '(:int2 :int4 :int8 :bool))
    (flet ((bind-child (child) (bind-integer-aggregate-expression child window-input-p)))
      (cond
        ((simple-routine-expression-p expression t (if window-input-p :native-integer-calls t))
         (make-simple-routine-expression-evaluator expression :row))
        ((eq (first expression) :case)
         (let ((otherwise (bind-child (third expression)))
               (branches (loop for (condition then) in (second expression)
                               collect (cons (bind-child condition) (bind-child then)))))
           (when (and otherwise (every (lambda (branch) (and (car branch) (cdr branch))) branches))
             (lambda (row)
               (loop for (condition . value) in branches
                     when (eq (funcall condition row) t) return (funcall value row)
                       finally (return (funcall otherwise row)))))))
        (window-input-p
         (case (first expression)
           (:simple-case
            (let ((read-test (bind-child (second expression)))
                  (read-case (bind-child (third expression))))
              (when (and read-test read-case)
                (lambda (row)
                  (let ((*simple-case-value* (funcall read-test row)))
                    (funcall read-case row))))))
           (:coalesce
            (let ((readers (mapcar #'bind-child (second expression))))
              (when (every #'identity readers)
                (lambda (row)
                  (dolist (read readers +null+)
                    (let ((value (funcall read row)))
                      (unless (eq value +null+) (return value))))))))
           (:func (bind-integer-minmax expression #'bind-child))))))))
(defun bind-aggregate-order-readers (descriptors)
  "Align readers with descriptors and keys. NIL entries use ordinary evaluation."
  (let ((readers nil))
    (loop for descriptor in descriptors for descriptor-index from 0
          for sort = (getf descriptor :aggregate-sort)
          unless (getf sort :scalar-input-p)
            do (loop with keys = (getf sort :order-inputs)
                     with key-readers
                     for key in keys for key-index from 0
                     for reader = (bind-integer-aggregate-expression key)
                     when reader
                       do (unless key-readers
                            (unless readers
                              (setf readers (make-array (length descriptors) :initial-element nil)))
                            (setf key-readers (make-array (length keys) :initial-element nil)
                                  (svref readers descriptor-index) key-readers))
                          (setf (svref key-readers key-index) reader)))
    readers))

(declaim (inline fill-ordered-aggregate-slots))

(defun fill-ordered-aggregate-slots (row start expressions readers environment)
  (loop for expression in expressions for slot from start
        for index from 0
        for reader = (and readers (svref readers index))
        do (setf (svref row slot)
                 (if reader (funcall reader environment)
                     (eval-expr expression environment)))))

(declaim (inline direct-string-aggregate-arguments))

(defun direct-string-aggregate-arguments (input)
  "Return the transition arguments packaged in a synthetic array."
  (when (and (eq (first input) :array)
             (not (getf (cddr input) :multidims)))
    (second input)))

(defun bind-ungrouped-ordered-string-input (descriptors order-readers)
  "Bind the sole ordered STRING_AGG without walking its descriptor per row.
Return a reader that checks FILTER before projecting a fresh row for the sort."
  (when (and (consp descriptors) (null (rest descriptors)))
    (let* ((descriptor (first descriptors))
           (sort (getf descriptor :aggregate-sort))
           (filter (getf descriptor :aggregate-filter))
           (arguments (when (eq (getf descriptor :kind) :string-agg)
                        (direct-string-aggregate-arguments (getf descriptor :input)))))
      (when (and arguments sort (not (getf sort :scalar-input-p)))
        (let* ((argument-readers
                 (mapcar (lambda (expression)
                           (case (first expression)
                             ((:col :const)
                              (make-simple-routine-expression-evaluator expression :row))
                             (otherwise
                              (lambda (row) (eval-expr expression row)))))
                         arguments))
               (keys (getf sort :order-inputs))
               (key-readers (when order-readers (svref order-readers 0)))
               (argument-count (length arguments))
               (row-width (+ argument-count (length keys))))
          (lambda (environment)
            (if (aggregate-filter-passes-p filter environment)
                (let ((row (make-array row-width)))
                  (loop for reader in argument-readers for slot from 0
                        do (setf (svref row slot) (funcall reader environment)))
                  (fill-ordered-aggregate-slots row argument-count keys key-readers environment)
                  row)
                :aggregate-filter-rejected)))))))

(defun aggregate-input-row (environment group-keys descriptors &optional scratch order-readers)
  "Evaluate inputs once before transition or spill.
SCRATCH is an initialized value vector for immediate consumption without sorting.
ORDER-READERS aligns optional key callbacks with DESCRIPTORS.
A rejected FILTER uses an internal keyword that survives spill. SQL NULL
remains a real input to non-strict aggregates such as ARRAY_AGG."
  (let* ((group-width (length group-keys))
         (width (+ group-width (length descriptors)))
         (values (or scratch (make-array width :initial-element +null+)))
         (origins (and *datum-origin-capture* (make-array width :initial-element nil))))
    (flet ((evaluate-input (expression i)
             (when expression
               (if origins
                   (multiple-value-bind (value origin)
                       (eval-expr-with-origin expression environment *query-row-origins*)
                     (setf (aref values i) value (aref origins i) origin))
                   (setf (aref values i) (eval-expr expression environment))))))
      (loop for expression in group-keys for i from 0 do (evaluate-input expression i))
      ;; As in ExecBuildAggTrans, finish one transition's inputs before
      ;; evaluating the next transition's arguments.
      (loop for descriptor in descriptors for i from group-width
            for readers = (when order-readers (svref order-readers (- i group-width)))
            for sort = (getf descriptor :aggregate-sort)
            for input = (getf descriptor :input)
            for filter = (getf descriptor :aggregate-filter)
            if (not (aggregate-filter-passes-p filter environment))
              do (setf (aref values i) :aggregate-filter-rejected)
            else
              do (when (eq (aref values i) :aggregate-filter-rejected)
                   (setf (aref values i) +null+))
                 (cond
                   ((getf sort :scalar-input-p)
                    (evaluate-input input i))
                   (sort
                    (let* ((string-agg-p (eq (getf descriptor :kind) :string-agg))
                           (direct-arguments
                             (when (and (not origins) string-agg-p)
                               (direct-string-aggregate-arguments input))))
                      (unless direct-arguments (evaluate-input input i))
                      (let* ((value (aref values i))
                             (arguments (when (and string-agg-p (not direct-arguments))
                                          (sql-array-elements value)))
                             (argument-count (if string-agg-p
                                                 (length (or direct-arguments arguments))
                                                 1))
                             (keys (getf sort :order-inputs))
                             (row (make-array (+ argument-count (length keys)))))
                        ;; The synthetic array only packages transition arguments.
                        ;; Evaluate them directly into the sort row before its extra keys.
                        (cond (direct-arguments
                               (fill-ordered-aggregate-slots row 0 direct-arguments nil environment))
                              (arguments (replace row arguments))
                              (t (setf (aref row 0) value)))
                        (fill-ordered-aggregate-slots row argument-count keys readers environment)
                        (setf (aref values i) row))))
                   ((and scratch (not origins) (eq (getf descriptor :kind) :string-agg)
                         (eq (first input) :array))
                    ;; Reuse the argument pair until the next pull.
                    (let* ((arguments (second input))
                           (pair (if (simple-vector-p (aref values i))
                                     (aref values i)
                                     (setf (aref values i) (make-array 2)))))
                      (setf (svref pair 0) (eval-expr (first arguments) environment)
                            (svref pair 1) (eval-expr (second arguments) environment))))
                   (t (evaluate-input input i)))))
    (values values origins)))

(declaim (ftype function make-stored-routine-set-iterator))
