;;;; Collect projected and window rows and select a sorting strategy.

(in-package #:pg)

(defun missing-scalar-sort-collation-p (type collation)
  (and (eql collation 0)
       (plusp (sql-type-collation-oid type))
       (not (sql-array-element-type type))))

(defun check-query-sort-collations (order)
  (dolist (item order)
    (let ((key (car item)))
      (when (missing-scalar-sort-collation-p (expr-type key) (expr-collation key))
        (report-indeterminate-comparison-collation "<")))))

(defun projected-sort-keys-p (order)
  "True when every key can be read from the projected vector alone."
  (every (lambda (entry) (eq (caar entry) :sort-output)) order))

(defun expand-window-scalar-key (item scratch)
  "Present a scalar RANGE key as an ordinary window item until the next pull.
Only the ordered collector and read-only partition readers can reuse storage."
  (let ((pair (or scratch (cons (vector nil) nil))))
    (setf (svref (car pair) 0) (car item)
          (cdr pair) (cdr item))
    pair))

(defun collect-ordered-window-rows (input order memory-limit consume)
  "Recognize a complete ordered window run before building sort records.
Keep replay entries with their source presence. As in OFFER-INTEGER-SORT-ITEM,
stop at one eighth of work_mem so the ordinary collector can take over
before packing or spilling. Compare only integer and NULL keys here to
avoid raising ordering errors ahead of later input expressions.
On fallback, transfer the prefix in arrival order without reevaluating it."
  (let ((entries nil)
        (budget (floor memory-limit 8))
        (scalar-row nil)
        (item (make-query-sort-item-with-metadata 0 nil nil nil nil)))
    (flet ((offer (row)
             (let* ((key (car row))
                    (scalar-p (not (vectorp key))))
               ;; Charge the ordinary layout so fallback retains its headroom.
               (when scalar-p
                 (setf scalar-row (expand-window-scalar-key row scalar-row)))
               (setf (query-sort-item-row item) (if scalar-p scalar-row row)
                     (query-sort-item-with-metadata-presence item) *query-row-presence*)
               (when (or (minusp (decf budget (projected-sort-item-charge item)))
                         (if scalar-p
                             (and entries (minusp (order-key-compare key (caaar entries) (cdar order))))
                             (or (not (every (lambda (k) (or (integerp k) (eq k +null+))) key))
                                 (and entries (row-less-p row (caar entries) order)))))
                 (loop for (saved . presence) in (nreverse entries)
                       do (check-for-interrupts)
                          (let ((*query-row-presence* presence))
                            (funcall consume saved)))
                 (funcall consume row)
                 (return-from offer :stop)))
             (push (cons row *query-row-presence*) entries)
             nil))
      (unless (eq :stop (map-sql-iterator input #'offer))
        (values (nreverse entries) t)))))

(defun collect-ordered-projections (input order memory-limit buffer)
  "Keep only the evaluated key and projection while the input stays monotone.
The first unequal pair determines the direction. On a reverse run the
stack already has the desired key order, but each tie group is backwards.
As for ordered windows, reserve seven eighths of work_mem for fallback.
Replay the prefix into BUFFER on rejection and return its row count so
subsequent ties retain their original positions. Only a single forward
reader may borrow the reusable sort item."
  (let* ((expression (caar order))
         (keys (unless (projected-sort-keys-p order) (vector nil)))
         (item (make-query-sort-item 0 keys nil))
         (budget (floor memory-limit 8))
         (direction nil)
         (entries nil)
         (sequence 0))
    (labels ((fill-item (key projection)
               (when keys (setf (aref keys 0) key))
               (setf (query-sort-item-row item) projection))
             (changes-direction-p (key previous)
               (let ((comparison (order-key-compare key previous (cdar order) expression)))
                 (case direction
                   (:forward (minusp comparison))
                   (:backward (plusp comparison))
                   (otherwise
                    (unless (zerop comparison)
                      (setf direction (if (minusp comparison) :backward :forward)))
                    nil))))
             (offer (row)
               (let ((key (select-order-value expression row))
                     (projection (if (consp row) (car row) row)))
                 (fill-item key projection)
                 (let ((previous (caar entries)))
                   (push (cons key projection) entries)
                   (when (or (minusp (decf budget (projected-sort-item-charge item)))
                             (not (or (integerp key) (eq key +null+)))
                             (and (cdr entries) (changes-direction-p key previous)))
                     (loop for (saved . projected) in (nreverse entries)
                           do (check-for-interrupts)
                              (let ((record (make-query-sort-item sequence (when keys (vector saved)) projected)))
                                (offer-projected-sort-item buffer record)
                                (incf sequence)))
                     (return-from offer :stop))))
               nil)
             (pull ()
               (when entries
                 (let ((entry (pop entries)))
                   (fill-item (car entry) (cdr entry)))
                 (setf (query-sort-item-sequence item) sequence)
                 (incf sequence)
                 (values item t))))
      (cond ((eq :stop (map-sql-iterator input #'offer)) (values nil sequence))
            ((eq direction :backward)
             (let ((pending entries)
                   (remaining (length entries)))
               (setf entries nil)
               (make-sql-iterator
                (lambda ()
                  (when (and (null entries) pending)
                    ;; Relink equal keys into arrival order. The number of
                    ;; rows left below this group is its first input ordinal.
                    (loop with key = (caar pending)
                          while (and pending (eql key (caar pending)))
                          do (check-for-interrupts)
                             (let ((cell pending))
                               (setf pending (cdr cell) (cdr cell) entries entries cell))
                             (decf remaining))
                    (setf sequence remaining))
                  (pull)))))
            (t (setf entries (nreverse entries))
               (make-sql-iterator #'pull))))))

(defun prepare-select-sort (input order arena limit projected-only-p scratch memory-limit &optional publish reuse-envelope-p source indexed-window-p)
  "Consume INPUT and return an iterator over sorted items.
The second value names the method selected for this invocation.
A third value supplies the resident list for a second forward cursor when available.
For indexed windows the fourth value can instead hold a packed index or
an ordered list of replay entries. The latter replaces sequential output.
LIMIT bounds the initial top-N collector. If it exceeds the memory budget,
its retained items become sorted runs and the reader enforces the final limit.
PROJECTED-ONLY-P stores projected values without row metadata. The caller owns
the temporary-file scope for the lifetime of the result and must close the
iterator. In-memory arena items are copied out before the arena is destroyed."
  (check-query-sort-collations order)
  (let* ((sequence 0)
         (window-item nil)
         (key-count (length order))
         (window-p (member reuse-envelope-p '(:window :borrow-window)))
         (single-order-key (and (null (cdr order)) (caar order)))
         ;; Both row layouts retain the projection through merge and spill.
         ;; Keep a separate vector only when the order includes computed keys.
         (projected-keys-p (projected-sort-keys-p order))
         (memory-limit (max 1 (or memory-limit (effective-query-work-memory-bytes))))
         (buffer (make-query-sort-run-buffer
                  :order order :memory-limit memory-limit
                  :compact-key-slots
                  (when (and reuse-envelope-p (not (or limit arena *datum-origin-capture*))
                             (<= 1 (length order) 2))
                    (cond ((and window-p (not projected-only-p)
                                projected-keys-p
                                (loop for entry in order for i from 1 always (eql i (second (car entry)))))
                           :window)
                          ((and projected-only-p (not projected-keys-p)
                                (every (lambda (entry) (member (expr-type (car entry)) '(:int2 :int4 :int8))) order))
                           :projection)))))
         (item-size-bound (and (cdr scratch) (top-n-key-cutoff-item-size-bound (cdr scratch))))
         (retain (if projected-only-p #'projected-top-n-item #'top-n-spill-item))
         (top-n (when limit
                  (make-select-top-n-collector
                   limit order
                   (unless (and item-size-bound (< (* limit item-size-bound) memory-limit))
                     (if projected-only-p #'projected-top-n-item-size #'top-n-spill-item-size))
                   projected-only-p))))
    (labels ((make-item (row)
               (let ((sequence-number sequence)
                     (keys (unless projected-keys-p
                             (fill-sort-keys (make-array key-count) order row))))
                 (incf sequence)
                 (if projected-only-p
                     (make-query-sort-item sequence-number keys (if (consp row) (car row) row))
                     (make-query-sort-item-with-metadata
                      sequence-number keys (if (consp row) row (cons row row))
                      (and *datum-origin-capture* (datum-origins-for-spill *query-row-origins*))
                      *query-row-presence*))))
             (consume (row)
               ;; Materialize a scalar window key before ordinary sorting or spill.
               (when (and window-p (not (vectorp (car row))))
                 (setf (car row) (vector (car row))))
               (if top-n
                   (progn
                     (offer-select-top-n-row top-n row scratch)
                     (when (>= (select-top-n-collector-bytes top-n) memory-limit)
                       ;; Transfer evaluated keys and tie breakers for the surviving rows.
                       (let ((heap (select-top-n-collector-heap top-n)))
                         (when (cdr scratch) (setf (top-n-key-cutoff-value (cdr scratch)) nil))
                         (setf sequence (select-top-n-collector-next-sequence top-n)
                               top-n nil)
                         (loop for item across heap
                               do (offer-query-sort-run-item buffer (funcall retain item)
                                                             (select-top-n-item-bytes item) arena)))))
                   (let ((item (if window-item
                                   (progn
                                     (setf (query-sort-item-sequence window-item) sequence
                                           (query-sort-item-row window-item) row
                                           (query-sort-item-with-metadata-presence window-item) *query-row-presence*)
                                     (incf sequence)
                                     window-item)
                                   (make-item (if (and scratch (eq row (car scratch))) (copy-seq row) row)))))
                     (if (or arena limit)
                         (offer-query-sort-run-item buffer item (query-spill-record-size item) arena)
                         (offer-projected-sort-item buffer item))
                     ;; A packed run copied the fields. Fallback retained ITEM.
                     (when window-p
                       (setf window-item (and (query-sort-run-buffer-compact-run buffer) item)))))
               nil))
      (unwind-protect
           (progn
             (when (and (eq reuse-envelope-p :projection) projected-only-p
                        (not (or limit source scratch arena *datum-origin-capture*))
                        single-order-key (member (first single-order-key) '(:col :sort-output))
                        (member (expr-type single-order-key) '(:int2 :int4 :int8)))
               (multiple-value-bind (reader count)
                   (collect-ordered-projections input order memory-limit buffer)
                 (when reader (return-from prepare-select-sort (values reader :in-memory)))
                 (setf sequence count)))
             (when (and indexed-window-p window-p projected-keys-p
                        (not (or limit source arena projected-only-p *datum-origin-capture*)))
               (multiple-value-bind (entries complete-p)
                   (collect-ordered-window-rows input order memory-limit #'consume)
                 (when complete-p
                   ;; Partition readers take the complete index on the first pull.
                   (return-from prepare-select-sort
                     (values (make-sql-iterator (constantly nil)) :in-memory nil entries)))))
             (if source (funcall source #'consume) (map-sql-iterator input #'consume))
             (when top-n
               (setf (query-sort-run-buffer-items buffer)
                     (map 'list retain (select-top-n-collector-heap top-n))))
             (finish-query-sort-run-buffer buffer arena top-n publish (and reuse-envelope-p :envelope)
                                           (eq reuse-envelope-p :borrow-window)))
        (close-query-sort-run-buffer buffer)))))
