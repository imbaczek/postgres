;;;; Sort item layout, comparison, top-N selection and memory charges.

(in-package #:pg)

;; Plain vectors use the same representation in memory and in a spill run.
;; Terminal wire sorts can retain only projected values. Other consumers need
;; the row and its origin and presence metadata.
(defstruct (query-sort-item (:type vector)
                            (:constructor make-query-sort-item (sequence keys row)))
  sequence
  keys
  row)

(defstruct (query-sort-item-with-metadata
            (:type vector)
            (:include query-sort-item)
            (:constructor make-query-sort-item-with-metadata (sequence keys row origins presence)))
  origins
  presence)

(declaim (inline query-sort-item-key))

(defun query-sort-item-key (item entry position)
  "Get an evaluated key, a projected slot, or a single ordered-aggregate datum."
  (let ((keys (query-sort-item-keys item)))
    (cond ((eq keys t) (query-sort-item-row item))
          (keys (aref keys position))
          (t (sort-output-value (car entry) (query-sort-item-row item))))))

(defun select-sort-item-less-p (left right order)
  (loop for entry in order
        for position from 0
        for comparison =
                       (order-key-compare (query-sort-item-key left entry position)
                                          (query-sort-item-key right entry position)
                                          (cdr entry) (car entry))
        unless (zerop comparison) return (minusp comparison)
          finally (return (< (query-sort-item-sequence left) (query-sort-item-sequence right)))))

(defconstant +radix-sort-chunk-positions+ 65536
  "Bound the number of row positions processed without an interrupt poll.")

(defconstant +query-sort-buckets+ 256
  "One byte of key range. Require at least one row per directory slot on average.")

(defun query-sort-partition-bounds (items entry)
  "Check the leading integer range before detaching any list cells.
Ignore NULLs when computing the range. A run of NULLs needs only one bucket."
  (when (and entry (nthcdr (1- +query-sort-buckets+) items))
    (loop with low = most-positive-fixnum
          with high = most-negative-fixnum
          for item in items
          for count fixnum from 1
          for key = (query-sort-item-key item entry 0)
          when (zerop (mod count +radix-sort-chunk-positions+)) do (check-for-interrupts)
            unless (eq key +null+)
              do (unless (typep key 'fixnum) (return nil))
                 (setf low (min low key)
                       high (max high key))
                 (when (>= (- high low) +query-sort-buckets+) (return nil))
          finally (return (if (<= low high) (values low high) (values 0 0))))))

(defun prepend-ordered-sort-bucket (bucket result)
  "Restore encounter order and link the bucket in one pass. NRECONC cannot
poll for cancellation inside a long run of ties, including an all-NULL key."
  (loop for count fixnum from 0
        while bucket
        when (zerop (mod count +radix-sort-chunk-positions+)) do (check-for-interrupts)
          do (let ((cell bucket))
               (setf bucket (cdr cell)
                     (cdr cell) result
                     result cell))
        finally (return result)))

(defun sort-query-items (items order)
  "Destructively sort a run, retaining the sequence number as the final key.
Like radix_sort_tuple in tuplesort.c, separate NULLs and partition on
the leading integer before comparing ties. A narrow range needs only a
fixed directory and the original list cells. The compact radix sorter
requires arrays of keys and positions that ordinary runs do not own."
  (flet ((less (left right) (select-sort-item-less-p left right order)))
    (multiple-value-bind (low high) (query-sort-partition-bounds items (first order))
      (unless low
        (return-from sort-query-items (stable-sort items #'less)))
      (let* ((buckets (make-array (1+ +query-sort-buckets+) :initial-element nil))
             (entry (first order))
             (descending (order-descending-p (cdr entry)))
             (nulls-first (minusp (order-key-compare +null+ 0 (cdr entry))))
             (width (- high low))
             (ordered-ties (null (rest order)))
             (previous (query-sort-item-sequence (first items)))
             (result nil))
        (declare (dynamic-extent buckets))
        ;; Each bucket builds backwards. With no secondary keys a monotone
        ;; input sequence proves that reversing the bucket orders all ties.
        (loop for count fixnum from 1 while items
              when (zerop (mod count +radix-sort-chunk-positions+)) do (check-for-interrupts)
                do (let* ((cell items)
                          (item (car cell))
                          (key (query-sort-item-key item entry 0))
                          (index (if (eq key +null+) +query-sort-buckets+ (- key low))))
                     (when ordered-ties
                       (let ((sequence (query-sort-item-sequence item)))
                         (setf ordered-ties (<= previous sequence) previous sequence)))
                     (setf items (cdr cell)
                           (cdr cell) (svref buckets index)
                           (svref buckets index) cell)))
        (flet ((prepend (index)
                 (if ordered-ties
                     (setf result (prepend-ordered-sort-bucket (svref buckets index) result))
                     (let ((bucket (nreverse (svref buckets index))))
                       (when (loop for (first second) on bucket
                                   for count fixnum from 1
                                   when (zerop (mod count +radix-sort-chunk-positions+))
                                     do (check-for-interrupts)
                                     thereis (and second (less second first)))
                         (setf bucket (stable-sort bucket #'less)))
                       (setf result (nconc bucket result))))))
          (unless nulls-first (prepend +query-sort-buckets+))
          (loop for i from 0 to width do (prepend (if descending i (- width i))))
          (when nulls-first (prepend +query-sort-buckets+)))
        result))))

(defun query-sort-run-bounds (path first last order)
  "Describe the run by its file and leading integer range. NIL denotes a resident run."
  (let ((start (and order first (query-sort-item-key first (first order) 0)))
        (end (and order last (query-sort-item-key last (first order) 0))))
    (values path (and (typep start 'fixnum) start) (and (typep end 'fixnum) end))))

(defun projected-top-n-item (item)
  "Keep evaluated sort keys even when they refer to unprojected columns."
  (make-query-sort-item (select-top-n-item-sequence item)
                        (select-top-n-item-keys item)
                        (select-top-n-item-row item)))

(defun projected-top-n-item-size (item)
  "Charge the projected run record without allocating it on every heap update."
  (+ (load-time-value (query-spill-record-size #()) t)
     (query-spill-value-size (select-top-n-item-sequence item))
     (query-spill-value-size (select-top-n-item-keys item))
     (query-spill-value-size (select-top-n-item-row item))))

(defun top-n-spill-item (item)
  (let ((row (select-top-n-item-row item)))
    (make-query-sort-item-with-metadata (select-top-n-item-sequence item)
                                        (select-top-n-item-keys item)
                                        (if (consp row) row (cons row row))
                                        (datum-origins-for-spill (select-top-n-item-origins item))
                                        (select-top-n-item-presence item))))

(defun top-n-spill-item-size (item)
  "Charge the spill record and metadata vector without constructing that vector."
  (let ((row (select-top-n-item-row item)))
    (+ (load-time-value (query-spill-record-size #()) t)
       (query-spill-value-size (select-top-n-item-sequence item))
       (query-spill-value-size (select-top-n-item-keys item))
       (cond ((simple-vector-p row)
              (+ +query-spill-cons-overhead+ (* 2 (query-spill-value-size row))))
             ((and (consp row) (simple-vector-p (car row)) (simple-vector-p (cdr row)))
              (let ((projected-bytes (query-spill-value-size (car row))))
                ;; A shared vector is still serialized in both positions.
                (+ +query-spill-cons-overhead+ projected-bytes
                   (if (eq (car row) (cdr row))
                       projected-bytes
                       (query-spill-value-size (cdr row))))))
             (t (query-spill-value-size row)))
       (query-spill-value-size (datum-origins-for-spill (select-top-n-item-origins item)))
       (query-spill-value-size (select-top-n-item-presence item)))))

(defun top-n-item-size-bound (columns slot)
  "Bound the spill charge for a single-key scan using its retained columns.
Charging both source and output is conservative for projection-only sorts."
  (let* ((null-size (load-time-value (query-spill-value-size +null+) t))
         (integer-size (load-time-value (query-spill-value-size #xffffffffffffffff) t))
         (uuid-size (load-time-value
                     (query-spill-value-size (sql-uuid-input "00000000-0000-0000-0000-000000000000")) t))
         (sizes (map 'vector
                     (lambda (column)
                       (case (pg-column-type column)
                         ((:int2 :int4 :int8) (max null-size integer-size))
                         (:uuid (max null-size uuid-size))
                         (:varchar
                          (let ((limit (sql-varchar-typmod-length (or (pg-column-typmod column) -1))))
                            (when limit
                              ;; The typmod counts characters. A wide string uses four bytes each.
                              (max null-size (query-spill-value-size (pg-column-missing-value column))
                                   (+ (load-time-value (query-spill-value-size "") t) (* 4 limit))))))))
                     columns)))
    (when (and (< -1 slot (length sizes)) (every #'identity sizes))
      ;; A scan visits each line pointer once in a 32-bit block address space.
      ;; Source presence contains one fixnum ID and origin capture is disabled.
      (+ (load-time-value (query-spill-record-size #()) t)
         integer-size
         (+ +query-spill-vector-overhead+ (aref sizes slot))
         +query-spill-cons-overhead+
         (* 2 (+ +query-spill-vector-overhead+ (reduce #'+ sizes)))
         (load-time-value (query-spill-value-size nil) t)
         (+ +query-spill-vector-overhead+ integer-size)))))

(deftype inline-sort-value ()
  "These values retain only a single slot in each sort item."
  '(or fixnum symbol character))

(defun projected-sort-value-charge (value)
  "Estimate storage retained outside the parent slot of a projected sort value.
Complex values keep the generic estimate because their backing storage varies."
  (typecase value
    (inline-sort-value 0)
    (cons
     ;; Metadata sorts pair the projection with its source. A spill can
     ;; decode them independently even when the input shared both vectors.
     (if (and (simple-vector-p (car value)) (simple-vector-p (cdr value)))
         (+ 16 (projected-sort-value-charge (car value))
            (projected-sort-value-charge (cdr value)))
         (query-spill-value-size value)))
    (simple-base-string (+ 32 (length value)))
    (simple-vector
     (+ 24 (* 8 (length value))
        (loop for element across value
              unless (typep element 'inline-sort-value) sum (projected-sort-value-charge element))))
    (otherwise (query-spill-value-size value))))

(defun projected-sort-item-charge (item)
  "Charge the run's list cell and the projected item it retains."
  (+ 16 (projected-sort-value-charge item)))
