;;;; exec_order.lisp -- Row ordering, bounded top-N sorting, and LIMIT validation.

(in-package #:pg)

(declaim (inline order-fixnum-compare))

(defun order-fixnum-compare (left right)
  (declare (type fixnum left right))
  (cond ((< left right) -1) ((> left right) 1) (t 0)))

(defun order-compare (a b)
  (cond
    ((and (typep a 'fixnum) (typep b 'fixnum))
     (order-fixnum-compare a b))
    ((and (eq a +null+) (eq b +null+)) 0)
    ((eq a +null+) 1)
    ((eq b +null+) -1)
    (t (compare-3way a b))))

(declaim (inline sql-grouping-value-equal-p))

(defun sql-grouping-value-equal-p (left right)
  "Compare grouping or peer values with SQL NULLs-not-distinct equality."
  (cond ((and (integerp left) (integerp right)) (= left right))
        ((or (eq left +null+) (eq right +null+)) (eq left right))
        (t (sql-compare "=" left right))))

(defun grouping-rows-equal-p (keys left right)
  "Compare grouping keys in LEFT and RIGHT using SQL not-distinct semantics.
Two NULLs match, and one NULL does not. As in C ExecBuildGroupingEqual, visit
the least significant key first and stop at the first unequal key. Record
equality likewise stops at the first unequal field; an error in a later field
is raised only if comparison reaches it."
  (loop for key in (reverse keys)
        for a = (eval-expr key left)
        for b = (eval-expr key right)
        always (sql-grouping-value-equal-p a b)))

(declaim (inline order-descending-p order-key-compare))

(defun order-descending-p (direction)
  (or (eq direction t) (eq direction :desc-nulls-last)))

(defun check-array-sort-element-collation (left right key)
  "Check collation when array ordering reaches a pair of non-NULL elements."
  (when (and key (sql-array-p right)
             (plusp (sql-type-collation-oid (expr-type key)))
             (zerop (expr-collation key)))
    (check-indeterminate-array-ordering left right "<")))

(defun order-key-compare (left right direction &optional key)
  (let ((result
          (cond ((and (typep left 'fixnum) (typep right 'fixnum))
                 (order-fixnum-compare left right))
                (t
                 (when (sql-array-p left)
                   (when (getf (cddr key) :check-array-ordering-p)
                     (check-sql-array-ordering left right))
                   (check-array-sort-element-collation left right key))
                 (let ((comparison (order-compare left right)))
                   (if (and (keywordp direction) (or (eq left +null+) (eq right +null+)))
                       (- comparison)
                       comparison))))))
    (if (order-descending-p direction) (- result) result)))

(declaim (inline sort-output-value))

(defun sort-output-value (expression row)
  "Read a projected slot from a bare vector or a projection paired with its source."
  (aref (if (consp row) (car row) row) (1- (second expression))))

(declaim (inline select-order-value fill-sort-keys))

(defun select-order-value (expression row)
  ;; Reuse selected projection slots across ordinary, top-N and external sorts.
  (if (eq (first expression) :sort-output)
      (sort-output-value expression row)
      (let ((source (if (consp row) (cdr row) row)))
        (if (and source (eq (first expression) :col))
            (aref source (1- (second expression)))
            (eval-expr expression source)))))

(defun row-less-p (a b order)
  (loop for (expr . direction) in order
        for comparison = (order-key-compare (select-order-value expr a)
                                            (select-order-value expr b)
                                            direction expr)
        unless (zerop comparison) return (minusp comparison)
          finally (return nil)))

(defstruct select-top-n-item
  row
  keys
  sequence
  origins
  presence
  (bytes 0))

(defstruct top-n-key-cutoff
  slot descending-p value item-size-bound rejected-p)

(defstruct (select-top-n-collector (:constructor %make-select-top-n-collector))
  limit
  order
  item-order
  heap
  candidate
  next-sequence
  item-size-function
  projected-only-p
  last-replacement-at-leaf-p
  ;; Worst row of a worst-to-best ring, or NIL once we need a heap.
  (ring-head 0)
  (bytes 0))

(defun make-select-top-n-collector (limit order &optional item-size-function projected-only-p)
  (%make-select-top-n-collector
   :limit limit
   :order order
   :item-order (make-select-top-n-item-order order)
   :item-size-function item-size-function
   :projected-only-p projected-only-p
   :heap (make-array (min limit 32) :adjustable t :fill-pointer 0)
   :candidate (make-select-top-n-item :keys (make-array (length order)))
   :next-sequence 0))

(defun select-top-n-push (heap item limit)
  (when (= (fill-pointer heap) (array-dimension heap 0))
    (setf heap
          (adjust-array heap
                        (min limit (max 1 (* 2 (array-dimension heap 0))))
                        :fill-pointer (fill-pointer heap))))
  (vector-push item heap)
  heap)

(defun select-top-n-item-less-p (a b order)
  (loop for entry in order
        for position from 0
        for comparison = (order-key-compare (aref (select-top-n-item-keys a) position)
                                            (aref (select-top-n-item-keys b) position)
                                            (cdr entry) (car entry))
        unless (zerop comparison) return (minusp comparison)
          finally
             (return (< (select-top-n-item-sequence a)
                        (select-top-n-item-sequence b)))))

(defun make-select-top-n-item-order (order)
  "Resolve direction and NULL placement for the common single-key bounded sort."
  (if (and order (null (cdr order))
           (not (sql-array-element-type (expr-type (caar order)))))
      (let* ((direction (cdar order))
             (descending-p (order-descending-p direction))
             (reverse-nulls-p (keywordp direction))
             (compare (case (expr-type (caar order))
                        ((:text :varchar :name) #'sql-string-compare)
                        (:uuid #'sql-uuid-compare))))
        (lambda (a b)
          (let ((left (svref (select-top-n-item-keys a) 0))
                (right (svref (select-top-n-item-keys b) 0)))
            (if (and (typep left 'fixnum) (typep right 'fixnum))
                (cond ((= left right)
                       (< (select-top-n-item-sequence a) (select-top-n-item-sequence b)))
                      (descending-p (> left right))
                      (t (< left right)))
                (let* ((null-key-p (or (eq left +null+) (eq right +null+)))
                       (comparison (if (and compare (not null-key-p))
                                       (funcall compare left right)
                                       (order-compare left right))))
                  (if (zerop comparison)
                      (< (select-top-n-item-sequence a) (select-top-n-item-sequence b))
                      (let ((reverse-p (and reverse-nulls-p null-key-p)))
                        (if (eq descending-p reverse-p)
                            (minusp comparison)
                            (plusp comparison)))))))))
      (lambda (a b) (select-top-n-item-less-p a b order))))

(defun select-top-n-sift-up (heap less-p index)
  (when (plusp index)
    (let ((parent (floor (1- index) 2)))
      (when (funcall less-p (aref heap parent) (aref heap index))
        (rotatef (aref heap index) (aref heap parent))
        (select-top-n-sift-up heap less-p parent)))))

(defun select-top-n-replace-root (heap less-p item last-at-leaf-p)
  "Replace the heap root with ITEM and report whether a leaf placement favors a full descent next."
  ;; The collector creates a non-displaced vector and never grows it here.
  (let* ((data (sb-ext:array-storage-vector heap))
         (index 0)
         (heap-length (length heap))
         (parents (floor heap-length 2)))
    (declare (simple-vector data)
             (type fixnum index heap-length parents))
    (loop while (< index parents)
          for left of-type fixnum = (the fixnum (1+ (* 2 index)))
          for right of-type fixnum = (the fixnum (1+ left))
          for child of-type fixnum = (if (and (< right heap-length)
                                              (funcall less-p (svref data left) (svref data right)))
                                         right
                                         left)
          ;; A previous leaf placement predicts deep replacements in
          ;; partially ordered input. Keep the root check for abrupt changes.
          while (or (and last-at-leaf-p (plusp index))
                    (funcall less-p item (svref data child)))
          do (setf (svref data index) (svref data child)
                   index child))
    (when last-at-leaf-p
      ;; The path above the hole is ordered. A candidate near the leaves
      ;; needs only one comparison against its new parent.
      (loop while (plusp index)
            for parent of-type fixnum = (ash (1- index) -1)
            for value = (svref data parent)
            while (funcall less-p value item)
            do (setf (svref data index) value
                     index parent)))
    (setf (svref data index) item)
    ;; A path of at most two edges needs no more candidate comparisons
    ;; than checking both ends, so use ordinary descent in small heaps.
    (and (>= heap-length 8) (>= index parents))))

(defun select-top-n-replace-worst (collector heap less-p item head)
  "Replace the worst retained row, returning it for reuse."
  (let* ((evicted (aref heap (or head 0)))
         (limit (length heap)))
    (cond
      ((and head (funcall less-p item (aref heap (1- (if (zerop head) limit head)))))
       (setf (aref heap head) item
             (select-top-n-collector-ring-head collector)
             (if (= (1+ head) limit) 0 (1+ head))))
      (t
       (when head
         ;; Restore worst-to-best order once. This is already a max-heap.
         (unless (zerop head)
           (flet ((reverse-span (start end)
                    (loop for i from start for j downfrom (1- end) while (< i j)
                          do (rotatef (aref heap i) (aref heap j)))))
             (reverse-span 0 head)
             (reverse-span head limit)
             (reverse-span 0 limit)))
         (setf (select-top-n-collector-ring-head collector) nil))
       (setf (select-top-n-collector-last-replacement-at-leaf-p collector)
             (select-top-n-replace-root
              heap less-p item (select-top-n-collector-last-replacement-at-leaf-p collector)))))
    evicted))

(defun fill-sort-keys (keys order row)
  "Evaluate keys once in SQL order into a fresh or reusable candidate vector."
  (declare (simple-vector keys))
  (if (and order (null (cdr order)))
      (setf (svref keys 0) (select-order-value (caar order) row))
      (loop for entry in order for position from 0
            do (setf (svref keys position) (select-order-value (car entry) row))))
  keys)

(defun offer-select-top-n-row (collector row &optional scratch)
  "Reuse the candidate outside the sort heap so only admitted items retain rows."
  (let* ((order (select-top-n-collector-order collector))
         (heap (select-top-n-collector-heap collector))
         (less-p (select-top-n-collector-item-order collector))
         (head (select-top-n-collector-ring-head collector))
         (limit (select-top-n-collector-limit collector))
         (item (select-top-n-collector-candidate collector))
         (keys (select-top-n-item-keys item)))
    (declare (simple-vector keys))
    (fill-sort-keys keys order row)
    (setf (select-top-n-item-sequence item)
          (select-top-n-collector-next-sequence collector))
    (incf (select-top-n-collector-next-sequence collector))
    (cond
      ((and (plusp limit)
            (or (< (length heap) limit)
                (funcall less-p item (aref heap (or head 0)))))
       ;; All keys, including expressions over the source, are now independent
       ;; of the row environment. A terminal projection needs only its values.
       (if (select-top-n-collector-projected-only-p collector)
           (setf (select-top-n-item-row item) (if (consp row) (car row) row))
           (setf (select-top-n-item-row item) row
                 (select-top-n-item-presence item)
                 ;; A bare row comes from a scan with immutable source presence.
                 (if (consp row) (copy-seq *query-row-presence*) *query-row-presence*)
                 (select-top-n-item-origins item) (and *datum-origin-capture* *query-row-origins*)))
       (let ((size-function (select-top-n-collector-item-size-function collector)))
         (when size-function
           (setf (select-top-n-item-bytes item) (funcall size-function item))
           (incf (select-top-n-collector-bytes collector) (select-top-n-item-bytes item))))
       (if (< (length heap) limit)
           (let ((expanded (select-top-n-push heap item limit)))
             (when (and scratch (eq row (car scratch)))
               (setf (car scratch) (make-array (length row))))
             (setf (select-top-n-collector-heap collector) expanded
                   (select-top-n-collector-candidate collector)
                   (make-select-top-n-item :keys (make-array (length keys))))
             (let ((index (1- (length expanded))))
               (unless (and head (or (zerop index)
                                     (funcall less-p item (aref expanded (1- index)))))
                 (setf (select-top-n-collector-ring-head collector) nil)
                 (select-top-n-sift-up expanded less-p index))))
           (let ((evicted (select-top-n-replace-worst collector heap less-p item head)))
             ;; A borrowing iterator yields only its current scratch vector.
             ;; Transfer the accepted vector and reuse the evicted one.
             (when (and scratch (eq row (car scratch)))
               (setf (car scratch) (select-top-n-item-row evicted)))
             (decf (select-top-n-collector-bytes collector) (select-top-n-item-bytes evicted))
             (setf (select-top-n-collector-candidate collector) evicted
                   (select-top-n-item-row evicted) nil
                   (select-top-n-item-origins evicted) nil
                   (select-top-n-item-presence evicted) nil
                   (select-top-n-item-bytes evicted) 0)
             (fill (select-top-n-item-keys evicted) nil)
             nil))
       (when (and (cdr scratch)
                  (= (length (select-top-n-collector-heap collector)) limit))
         (setf (top-n-key-cutoff-value (cdr scratch))
               (svref (select-top-n-item-keys
                       (aref (select-top-n-collector-heap collector)
                             (or (select-top-n-collector-ring-head collector) 0))) 0))))
      (t
       ;; Ordered inputs can replace the worst key on every row. Let
       ;; scans delay early comparisons until the collector discards one.
       (when (cdr scratch) (setf (top-n-key-cutoff-rejected-p (cdr scratch)) t))
       (fill keys nil)
       nil))))

(defun select-top-n-collector-rows (collector &optional with-origins with-presence)
  (mapcar (cond
            (with-presence
                (lambda (item)
                  (list (select-top-n-item-row item) (select-top-n-item-origins item)
                        (select-top-n-item-presence item))))
            (with-origins
                (lambda (item) (cons (select-top-n-item-row item) (select-top-n-item-origins item))))
            (t #'select-top-n-item-row))
          (stable-sort (coerce (select-top-n-collector-heap collector) 'list)
                       (select-top-n-collector-item-order collector))))

(defun check-select-limit (count &optional offset-p)
  "Validate the bigint row count when its row-count operation begins execution."
  (unless (<= +int8-min+ count +int8-max+)
    (ereport "22003" "bigint out of range"))
  (when (minusp count)
    (if offset-p
        (ereport "2201X" "OFFSET must not be negative")
        (ereport "2201W" "LIMIT must not be negative")))
  count)
