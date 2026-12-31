;;;; Join slots, compatible hash domains and build budgets shared with execution.

(in-package #:pg)

(defun join-input-slot-bounds (join)
  "Return the right input's half-open slot interval and combined row width."
  (let* ((left (getf join :left-width))
         (right (getf join :right-width))
         (start (if (getf join :reordered) (getf join :right-offset) left)))
    (values start (+ start right) (+ left right))))

(defun join-column-offsets (join a b)
  "Return outer and inner slots and whether A is the inner column."
  (multiple-value-bind (start end width) (join-input-slot-bounds join)
    (let ((a (1- (second a))) (b (1- (second b))))
      (when (and (<= 0 a) (< a width) (<= 0 b) (< b width))
        (cond
          ((and (not (<= start a (1- end))) (<= start b (1- end)))
           (cons a (- b start)))
          ((and (not (<= start b (1- end))) (<= start a (1- end)))
           (values (cons b (- a start)) t)))))))

(defun equality-join-key-offsets (join qual compatible-types-p)
  "Return the two input offsets for a bare column equality with compatible types."
  (declare (dynamic-extent compatible-types-p))
  (multiple-value-bind (a b equality-p) (equality-column-references qual)
    (when (and equality-p (not (getf join :qual-prefix-width))
               (funcall compatible-types-p (expr-type a) (expr-type b)))
      (values (join-column-offsets join a b)))))

(defun integer-join-key-offsets (join qual)
  "Recognize signed integer equality for executor paths that require integer keys."
  (equality-join-key-offsets join qual
                             (lambda (left right)
                               (and (member left '(:int2 :int4 :int8))
                                    (member right '(:int2 :int4 :int8))))))

(defun hash-join-key-type-p (type)
  "Whether SQL equality on TYPE has a corresponding value hash."
  (member type '(:int2 :int4 :int8 :oid :float4 :float8 :interval
                 :date :time :timestamp :timestamptz :text :varchar :numeric :inet :uuid)))

(defun common-hash-join-key-type (left right)
  "Select a hash and equality implementation without converting the input values.
Signed integers of every width use Lisp integers, and TEXT and VARCHAR both
use strings. Equal values within each family therefore share an SXHASH."
  (cond ((eq left right) (and (hash-join-key-type-p left) left))
        ((and (member left '(:int2 :int4 :int8))
              (member right '(:int2 :int4 :int8))) :int8)
        ((and (member left '(:text :varchar))
              (member right '(:text :varchar))) :text)))

(defun sql-group-value-payload (value)
  ;; Equal values must have equal grouping keys, including values nested in
  ;; records or arrays. In particular, numeric display scale is not significant.
  ;; Check record field support before building the key, even for NULL fields.
  (cond
    ((sql-jsonb-p value) (list :jsonb (sql-jsonb-equality-key value)))
    ((sql-decimal-p value) (sql-numeric-rational value))
    ((floatp value) (sql-float-group-key value))
    ((sql-uuid-p value) (list :uuid (coerce (sql-uuid-bytes value) 'list)))
    ((typep value 'sql-inet)
     (multiple-value-bind (address prefix) (sql-inet-parts value)
       (list :inet prefix (coerce address 'list))))
    ((sql-aclitem-p value)
     (list :aclitem (sql-aclitem-grantee value) (sql-aclitem-grantor value)
           (sql-aclitem-privileges value) (sql-aclitem-grant-options value)))
    ((sql-interval-p value) (sql-interval-comparison-value value))
    ((sql-timetz-p value) (multiple-value-list (sql-timetz-comparison-values value)))
    ((sql-array-p value)
     (list :array (sql-array-element-type-id value)
           (sql-array-dimensions value) (sql-array-lower-bounds value)
           (map 'list #'sql-group-value-payload (sql-array-elements value))))
    ((sql-record-p value)
     (list :record (mapcar #'second (sql-record-fields value))
           (loop for field in (sql-record-fields value)
                 for datum across (sql-record-values value)
                 do (check-record-field-comparison (second field) nil)
                 collect (sql-group-value-payload datum))))
    ((consp value) (cons (sql-group-value-payload (car value))
                         (sql-group-value-payload (cdr value))))
    ((and (vectorp value) (not (stringp value)))
     (map 'list #'sql-group-value-payload value))
    (t value)))

(defun sql-group-value-key (value type)
  "Build a SQL-value key; SQL NULLs compare equal for grouping."
  (if (eq value +null+)
      (list :null type)
      (list :value type
            (sql-group-value-payload value))))

(defconstant +hash-join-entry-overhead-bytes+ 112)

(defconstant +hash-join-batch-count+ 8)

(defconstant +hash-join-max-partition-bits+ 18
  "Bound depth-first repartitioning by the number of selected hash bits.")

(defun hash-join-row-charge (row origins presence)
  (+ +hash-join-entry-overhead-bytes+ (query-spill-record-size row) (* 8 (+ (length origins) (length presence)))))

(defconstant +hash-join-spill-filter-bits+ 8192)

(defconstant +hash-join-spill-filter-bytes+
  (+ (/ +hash-join-spill-filter-bits+ 8) 32)
  "Reserve the bit vector payload and space for its header and alignment.")

(defconstant +hash-join-writer-charge+ (+ +hash-spill-stream-charge+ 96)
  "Include the cached quota writer owned by each partition output.")

(defconstant +hash-join-max-initial-batches+ 32
  "Bound simultaneously open writers on the first partition pass.")

(defconstant +hash-join-writer-reserve+ (* +hash-join-batch-count+ +hash-join-writer-charge+))

(defun hash-join-charge-buffers-p (memory-limit)
  ;; Tiny internal test budgets still exercise the requested row cap.
  (>= memory-limit (* 2 +hash-join-writer-reserve+)))

(defun hash-join-spill-filter-p (memory-limit preserve-probe-p)
  (and (not preserve-probe-p) (>= memory-limit 16384)))

(defun hash-join-initial-build-memory (memory-limit preserve-probe-p)
  "Reserve space for writers that can coexist with the initial table."
  (- memory-limit
     (if (hash-join-spill-filter-p memory-limit preserve-probe-p) +hash-join-spill-filter-bytes+ 0)
     (if (hash-join-charge-buffers-p memory-limit) +hash-join-writer-reserve+ 0)))

(defun hash-join-replay-build-memory (memory-limit match-map-limit)
  (- memory-limit (or match-map-limit 0)
     (if (hash-join-charge-buffers-p memory-limit)
         (* (if match-map-limit 3 2) +hash-spill-stream-charge+)
         0)))

(defun hash-join-initial-batch-count (memory-limit estimated-build-bytes replay-limit filter-p)
  "Size the first spill pass from the build estimate and its replay capacity."
  (let ((max-writers (min +hash-join-max-initial-batches+
                          (floor (- memory-limit (if filter-p +hash-join-spill-filter-bytes+ 0))
                                 (* 2 +hash-join-writer-charge+)))))
    ;; Reserve at most half the space left after the spill filter for
    ;; writers. Small internal budgets retain the default fanout.
    (if (and estimated-build-bytes (> max-writers +hash-join-batch-count+))
        (let ((batches (ceiling estimated-build-bytes replay-limit)))
          (min (ash 1 (1- (integer-length max-writers)))
               (ash 1 (integer-length (1- (max +hash-join-batch-count+ batches))))))
        +hash-join-batch-count+)))

(defconstant +compact-null-hash+ #xffffffff
  "Mark a preserved NULL key outside the 30-bit domain of HASH-JOIN-ROW-HASH.")

(defun compact-hash-layout (limit estimated-rows)
  "Estimate capacity from a two-field vector (32 bytes), a pointer, two
32-bit words and a rounded-up match bit. Charge heads and actual row sizes
against LIMIT separately. Reserve 512 bytes for headers and scan metadata."
  (let* ((capacity (min (ash 1 (integer-length (1- estimated-rows)))
                        (1- +compact-null-hash+) (floor (- limit 512) (+ 32 8 4 4 1))))
         (size (1+ capacity))
         (buckets (ash 1 (1- (integer-length capacity)))))
    (values size buckets (+ 512 (* 4 buckets) (* 16 size) (ceiling size 8)))))
