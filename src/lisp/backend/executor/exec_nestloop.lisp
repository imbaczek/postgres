;;;; Count, replay and track matched rows for nested loops.

(in-package #:pg)

(defun collect-integer-join-key (probe key)
  "Observe keys before rejecting pairs, including when the outer key is NULL."
  (let ((collect (count-join-probe-collect probe)))
    (cond ((eq key +null+))
          ((not (integerp key)) (setf (count-join-probe-collect probe) nil))
          ((eq collect :bounds)
           (setf (count-join-probe-minimum probe) (min key (or (count-join-probe-minimum probe) key))
                 (count-join-probe-maximum probe) (max key (or (count-join-probe-maximum probe) key))))
          (t (incf (aref collect (- key (count-join-probe-minimum probe))))))))

(defun integer-join-candidate-p (left right offsets probe)
  "Reject nonmatches without copying a replayed row or combining environments."
  (let ((a (aref left (car offsets)))
        (b (aref right (cdr offsets))))
    (when (and probe (count-join-probe-collect probe))
      (collect-integer-join-key probe b))
    (cond ((or (eq a +null+) (eq b +null+)) nil)
          ((and (integerp a) (integerp b)) (values (= a b) t))
          (t t))))

(defun integer-join-frequency (probe counts key)
  (cond ((hash-table-p counts) (gethash key counts 0))
        ((or (eq key +null+) (< key (count-join-probe-minimum probe))
             (> key (count-join-probe-maximum probe))) 0)
        (t (aref counts (- key (count-join-probe-minimum probe))))))

(defun count-join-probe-matches (probe row)
  "Use a whole-page count or look up a single ordinary left row."
  (let ((counts (count-join-probe-counts probe)))
    (when counts
      (if (integerp row) row
          (let ((key (aref row (count-join-probe-slot probe))))
            (when (or (integerp key) (eq key +null+))
              (integer-join-frequency probe counts key)))))))

(defun bind-range-join-operand (expression start end width)
  (multiple-value-bind (local side) (local-join-operand expression start end width)
    (when local (values (make-simple-routine-expression-evaluator local :row) side))))

(defun make-integer-range-counter (store rows inner outer operator reversed-p)
  "Index non-NULL inner values for COUNT without retaining joined rows.
The replay stays owned by STORE. Reserve a signed int8 slot per row and
the vector header within its remaining budget. Use one boundary for an ordered
comparison or two to isolate all duplicates for equality and its negator."
  (let* ((spool (query-replay-store-spool store))
         (metadata-p (or (query-replay-store-capture-origins-p store)
                         (query-replay-store-capture-presence-p store))))
    (when (<= (+ (query-row-spool-memory-bytes spool) 128 (* 8 (length rows)))
              (query-row-spool-memory-limit spool))
      (let* ((keys (make-array (length rows) :element-type '(signed-byte 64) :fill-pointer 0))
             (predicate (signed-integer-filter-operator operator reversed-p))
             (exclude-p (equal operator "<>"))
             (two-bounds-p (or exclude-p (equal operator "=")))
             (ascending-p (or two-bounds-p (funcall predicate 1 0)))
             (comparisons 0))
        (loop for item across rows
              do (check-for-interrupts)
                 (let ((key (funcall inner (if metadata-p (first item) item))))
                   (unless (eq key +null+) (vector-push key keys))))
        (setf keys (sort keys (lambda (a b)
                                (when (zerop (mod (incf comparisons) +radix-sort-chunk-positions+))
                                  (check-for-interrupts))
                                (if ascending-p (< a b) (> a b)))))
        (flet ((boundary (value test)
                 (let ((low 0) (high (length keys)))
                   (loop while (< low high)
                         for mid = (ash (+ low high) -1)
                         do (if (funcall test value (aref keys mid))
                                (setf low (1+ mid))
                                (setf high mid)))
                   low)))
          (if two-bounds-p
              (lambda (row)
                (let ((value (funcall outer row)))
                  (if (eq value +null+) 0
                      (let ((matches (- (boundary value #'>=)
                                        (boundary value #'>))))
                        (if exclude-p (- (length keys) matches) matches)))))
              (lambda (row)
                (let ((value (funcall outer row)))
                  (if (eq value +null+) 0 (boundary value predicate))))))))))

(defun bind-range-join-count (join store)
  "Only replace repeated inner scans after the first complete replay.
The first pass evaluates every inner expression in normal execution order.
Keep empty, spilled and correlated inputs on the ordinary path."
  (let ((qual (getf join :qual))
        (rows (query-replay-store-memory-rows store)))
    (when (and (query-replay-store-eof-p store) (plusp (length rows))
               (not (getf join :qual-prefix-width))
               (consp qual) (eq (first qual) :binop)
               (integer-row-comparison-p qual))
      (multiple-value-bind (start end width) (join-input-slot-bounds join)
        (multiple-value-bind (a side-a) (bind-range-join-operand (third qual) start end width)
          (multiple-value-bind (b side-b) (bind-range-join-operand (fourth qual) start end width)
            (when (and a b (not (eq side-a side-b)))
              (let ((reversed-p (eq side-a :inner)))
                (when reversed-p (rotatef a b))
                (make-integer-range-counter store rows b a (second qual) reversed-p)))))))))

(defun cached-integer-join-counts (store right-offset)
  "Index a small, sealed inner replay by non-NULL integer key."
  (let ((rows (query-replay-store-memory-rows store))
        (metadata-p (or (query-replay-store-capture-origins-p store)
                        (query-replay-store-capture-presence-p store))))
    (when (and rows (<= (length rows) 32))
      (let ((counts (make-hash-table :test #'eql)))
        (loop for value across rows
              for right = (if metadata-p (first value) value)
              for key = (aref right right-offset)
              do (cond ((integerp key) (incf (gethash key counts 0)))
                       ((not (eq key +null+))
                        (return-from cached-integer-join-counts nil))))
        counts))))

(defun make-integer-join-frequencies (probe spool)
  "Use the observed key span, independent of signed key width or offset.
Budget the counters alongside retained rows or the sealed spill reader.
Limit the vector to at most one counter per inner row."
  (when (count-join-probe-minimum probe)
    (let* ((span (1+ (- (count-join-probe-maximum probe) (count-join-probe-minimum probe))))
           (rows (query-row-spool-count spool))
           (bits (cond ((< rows (ash 1 16)) 16) ((< rows (ash 1 32)) 32) (t 64)))
           (buffer (if (query-row-spool-pathname spool) (query-row-spool-compact-buffer-size spool) 0)))
      (when (and (<= span rows) (< span array-dimension-limit)
                 (<= (+ (query-row-spool-memory-bytes spool) buffer 128 (* span (/ bits 8)))
                     (query-row-spool-memory-limit spool)))
        (make-array span :element-type (list 'unsigned-byte bits) :initial-element 0)))))

(defun finish-integer-join-pass (probe store right-offset)
  "Keep the immediate lookup for tiny resident inputs. Larger inputs
can fill bounded counters during the next ordinary rewind, avoiding
a second reader and doing no extra work on the inner producer."
  (let ((collect (shiftf (count-join-probe-collect probe) nil)))
    (cond ((eq collect :bounds)
           (unless (setf (count-join-probe-counts probe) (cached-integer-join-counts store right-offset))
             (setf (count-join-probe-collect probe)
                   (make-integer-join-frequencies probe (query-replay-store-spool store)))))
          (collect (setf (count-join-probe-counts probe) collect)))))

(defun make-nested-loop-replay (right memory fixed-presence)
  "Keep a single scan's immutable presence vector in the join, outside its rows.
A compact replay otherwise copies and spills that vector for every tuple.
For varying presence or datum origins, retain the full per-row metadata."
  (if fixed-presence
      (progn
        (assert (not *datum-origin-capture*))
        (%make-query-replay-store
         :producer right
         :spool (make-compact-query-row-spool (max 1 (- memory (query-spill-value-size fixed-presence))))))
      (make-query-replay-store right memory nil t)))

(defun pull-nested-loop-outer (left resident reduce-inner)
  "After the first pass, skip only inner scans reduced in their entirety.
Each new outer row still polls and carries its own iterator context."
  (if (and resident reduce-inner)
      (loop (multiple-value-bind (row present origins toast presence) (sql-iterator-next left)
              (unless (and present (funcall reduce-inner row resident))
                (return (values row present origins toast presence)))))
      (sql-iterator-next left)))

(defun pull-nested-loop-inner (reader polled-p rows index)
  "Use the join's ordinal directly for sealed read-only rows without metadata.
The first pass, spills and candidate filters require the replay reader."
  (unless polled-p (check-for-interrupts))
  (if rows
      (when (< index (length rows)) (values (aref rows index) t))
      (sql-iterator-next-after-poll reader)))

;; The join owns LEFT and a replay store owning RIGHT.  A fresh reader scans
;; RIGHT for each left row; right/full joins make one final pass for unmatched
;; rows.  Closing the join closes the active reader, both inputs and match map.
(defun make-nested-loop-iterator (join left right &optional metadata count-only-p reuse-row-p probe fixed-presence reduce-inner)
  "Join LEFT with RIGHT, retaining the inner rows for successive outer rows.
The iterator owns both inputs and its replay store. A sealed replay reader can
rewind for reuse, and closing the iterator releases the reader and store.
With REUSE-ROW-P the read-only row expires at the next pull. MIN and MAX can
retain a replayed datum since refilling the row overwrites only its slots."
  (let* ((qual (getf join :qual))
         (outer-p (member (getf join :type) '(:right :full)))
         (spool-memory (nested-loop-spool-memory outer-p))
         (match-memory (nested-loop-match-memory spool-memory))
         (store (make-nested-loop-replay right spool-memory fixed-presence))
         (reader nil) (rewind-reader nil) (current-left nil) (left-origins nil) (left-presence nil) (left-present nil)
         (key-offsets (integer-join-key-offsets join qual))
         (probe (when (and count-only-p key-offsets (eq (getf join :type) :inner))
                  (or probe (make-count-join-probe :slot (car key-offsets)))))
         (range-count (and count-only-p (not (or probe metadata *datum-origin-capture*))
                           (eq (getf join :type) :inner) :pending))
         (candidate-proven-p nil)
         (candidate-p (when key-offsets
                        (lambda (row)
                          (multiple-value-bind (candidate proven)
                              (integer-join-candidate-p current-left row key-offsets probe)
                            (setf candidate-proven-p proven)
                            (if (and candidate proven count-only-p) :count-match candidate)))))
         (left-done nil) (left-seen nil) (matched nil) (right-phase nil)
         (right-index 0) (resident nil)
         (matches nil)
         (qualify nil) (join-mode nil) (extend nil)
         (null-left (make-array (getf join :left-width) :initial-element +null+))
         (null-right (make-array (getf join :right-width) :initial-element +null+)))
    (multiple-value-setq (qualify join-mode extend) (bind-select-join-pair join reuse-row-p))
    (make-sql-iterator
     (lambda ()
       ;; Entry already polled. Only forward that check to a resumed inner scan.
       ;; Fetching a new left row or rejecting a pair requires another check.
       (loop for polled-p = left-present then nil do
         (unless (or left-present left-done)
           (multiple-value-bind (row present origins toast presence) (pull-nested-loop-outer left resident reduce-inner)
             (declare (ignore toast))
             (setf current-left row left-present present
                   left-origins origins left-presence presence))
           (unless left-present (setf left-done t))
           (when left-present
             (when (and outer-p (not left-seen))
               (setf matches (make-query-match-map match-memory)))
             (setf left-seen t matched nil right-index 0)
             (when (and reader (eq range-count :pending))
               (setf range-count (bind-range-join-count join store)))
             (let ((count (cond (probe (count-join-probe-matches probe current-left))
                                ((and reader range-count) (funcall range-count current-left)))))
               (when count
                 (setf left-present nil)
                 (return (values count t))))
             (unless reader
               (multiple-value-setq (reader rewind-reader)
                 (make-query-replay-reader store :candidate-p candidate-p :rewind-p t :row-mode join-mode)))))
         (when (and left-done (not outer-p)) (return (values nil nil)))
         (when (and left-done (not right-phase))
           (setf right-phase t right-index 0 resident nil)
           (when left-seen
             (close-sql-iterator reader)
             (setf reader (make-query-replay-reader store)
                   rewind-reader nil)
             (query-match-map-finish matches)))
         ;; With no left rows, nothing will replay the right input or consult the match map.
         (multiple-value-bind (row present right-origins toast right-presence)
             (pull-nested-loop-inner (if left-seen reader right) polled-p resident right-index)
           (declare (ignore toast))
           (when (and fixed-presence present left-seen)
             (setf right-presence fixed-presence))
           (cond
             (right-phase
              (unless present
                (unless left-seen (close-sql-iterator right))
                (return (values nil nil)))
              (let ((index right-index))
                (incf right-index)
                (unless (and left-seen (query-match-map-matched-p matches index))
                  (return (funcall extend row right-origins right-presence null-left t)))))
             (present
              (when (and matches (= (query-match-map-count matches) right-index))
                (query-match-map-append matches))
              (let ((index right-index))
                (incf right-index)
                ;; The reader still counts a rejected candidate as a right row.
                (multiple-value-bind (joined origins presence)
                    (when row
                      (if (and count-only-p candidate-proven-p)
                          #()
                          (funcall qualify current-left row left-origins right-origins
                                   left-presence right-presence candidate-proven-p)))
                  (cond (joined
                         (setf matched t)
                         (when matches (query-match-map-mark matches index))
                         (return (values joined t origins nil presence)))
                        (metadata
                         (incf (plan-node-metadata-filtered-row-count metadata)))))))
             (t
              (if (and rewind-reader (funcall rewind-reader))
                  (cond ((and probe (count-join-probe-collect probe))
                         (finish-integer-join-pass probe store (cdr key-offsets)))
                        ((and fixed-presence (eq join-mode :read-only) (not candidate-p))
                         (setf resident (query-replay-store-memory-rows store))))
                  (progn
                    (close-sql-iterator reader)
                    (setf reader nil rewind-reader nil)))
              (setf left-present nil)
              (when (and (not matched) (member (getf join :type) '(:left :full)))
                (return (funcall extend current-left left-origins left-presence null-right nil))))))))
     (lambda ()
       (close-sql-iterator reader)
       (close-sql-iterator left)
       (when probe (setf (count-join-probe-counts probe) nil (count-join-probe-collect probe) nil))
       (close-query-replay-store store)
       (when matches
         (close-query-match-map matches)
         (when (query-match-map-pathname matches)
           (delete-query-temp-file (query-match-map-pathname matches))))
       (setf resident nil range-count nil current-left nil left-origins nil)))))
