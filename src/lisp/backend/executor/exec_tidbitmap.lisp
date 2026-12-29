;;;; exec_tidbitmap.lisp -- Bounded, query-local heap TID sets.

(in-package #:pg)

(defstruct (tbm-owner (:constructor %make-tbm-owner (table node generation incarnation snapshot blocks)))
  table node generation incarnation snapshot (blocks 0 :type (unsigned-byte 32)))

(defun make-tbm-owner (table snapshot blocks)
  "Capture the admitted heap and the protected snapshot before any descent.
A new scan, including a sibling partition, always gets its own identity."
  (check-type snapshot snapshot)
  (%make-tbm-owner table (pg-class-relfilenode table) (pg-class-heap-generation table)
                   *wal-storage-incarnation* snapshot blocks))

(defun check-tbm-owner (owner table snapshot)
  (unless (and (eq table (tbm-owner-table owner))
               (eql (pg-class-relfilenode table) (tbm-owner-node owner))
               (eql (pg-class-heap-generation table) (tbm-owner-generation owner))
               (eq *wal-storage-incarnation* (tbm-owner-incarnation owner))
               (eq snapshot (tbm-owner-snapshot owner)))
    (error "bitmap scan lost its admitted heap or snapshot")))

;; A bit per block survives displacement of an exact entry. Each direct
;; mapped entry holds block+1, the recheck flag at bit zero and bits 1..319
;; for one-based offsets. A larger line pointer makes its whole page lossy.
(defconstant +tbm-words+ 10)
(defconstant +tbm-stride+ (1+ +tbm-words+))
(defconstant +tbm-offset-limit+
  (1+ (floor (- +blcksz+ +size-of-page-header+)
             (+ (maxalign +size-of-heap-tuple-header+) +size-of-item-id+)))
  "One past MaxHeapTuplesPerPage. Only offsets below this bound use the packed slots.")

(defstruct (tid-bitmap (:constructor %make-tid-bitmap (owner pages entries capacity bytes)))
  owner (pages nil :type (or null simple-bit-vector))
  (entries nil :type (or null (simple-array (unsigned-byte 32) (*))))
  (capacity 0 :type fixnum) (count 0 :type fixnum) (bytes 0 :type fixnum))

(defun tbm-layout (blocks budget)
  "Return exact page capacity and total charged bytes for plan or execution."
  (let ((directory (+ 16 (align-up (ceiling blocks 8) 16))))
    (if (or (zerop blocks) (< budget directory))
        (values 0 0)
        (let* ((available (max 0 (logandc2 (- budget directory 16) 15)))
               (capacity (min blocks (floor available (* 4 +tbm-stride+))))
               (words (* capacity +tbm-stride+)))
          (values capacity (+ directory (if (plusp capacity) (+ 16 (align-up (* 4 words) 16)) 0)))))))

(defun tbm-create (owner budget)
  "Charge both candidate arrays, including their two-word SBCL headers
and alignment, before allocation. The fixed scan descriptors have no
per-candidate state. VACUUM's growable offset sets cannot bound the
directory or discard offsets, since removing a live TID is never safe."
  (let ((blocks (tbm-owner-blocks owner)))
    (multiple-value-bind (capacity bytes) (tbm-layout blocks budget)
      (%make-tid-bitmap
       owner (when (plusp bytes) (make-array blocks :element-type 'bit :initial-element 0))
       (when (plusp capacity)
         (make-array (* capacity +tbm-stride+) :element-type '(unsigned-byte 32) :initial-element 0))
       capacity bytes))))

(defun tbm-close (map)
  (setf (tid-bitmap-pages map) nil (tid-bitmap-entries map) nil
        (tid-bitmap-owner map) nil (tid-bitmap-capacity map) 0 (tid-bitmap-count map) 0))

(declaim (inline tbm-all-pages-p tbm-slot tbm-exact-slot tbm-page-present-p))

(defun tbm-all-pages-p (map)
  (and (null (tid-bitmap-pages map)) (plusp (tid-bitmap-count map))))

(defun tbm-slot (map block)
  (let ((capacity (tid-bitmap-capacity map)))
    (when (plusp capacity)
      (* +tbm-stride+ (if (< block capacity) block (mod block capacity))))))

(defun tbm-exact-slot (map block)
  (let ((slot (tbm-slot map block)))
    (when (and slot (= (1+ block) (aref (tid-bitmap-entries map) slot))) slot)))

(defun tbm-page-present-p (map block)
  (let ((pages (tid-bitmap-pages map)))
    (if pages (plusp (sbit pages block)) (tbm-all-pages-p map))))

(defun tbm-mark-all (map)
  "A bitmap without a directory is empty until the first candidate."
  (setf (tid-bitmap-pages map) nil (tid-bitmap-entries map) nil
        (tid-bitmap-capacity map) 0 (tid-bitmap-count map) (tbm-owner-blocks (tid-bitmap-owner map)))
  nil)

(defun tbm-insert-page (map block exact-p)
  "Return the exact slot if present or newly allocated. A collision
evicts only the older offsets. Its page bit remains set, so later
inserts cannot make a partial offset set look complete."
  (let ((pages (tid-bitmap-pages map)))
    (unless pages (return-from tbm-insert-page (tbm-mark-all map)))
    (let ((entries (tid-bitmap-entries map)))
      (cond ((plusp (sbit pages block))
             (let ((slot (tbm-exact-slot map block)))
               (when (and slot (not exact-p))
                 (setf (aref entries slot) 0 slot nil))
               slot))
            (t
             (setf (sbit pages block) 1)
             (incf (tid-bitmap-count map))
             (let ((slot (and exact-p (tbm-slot map block))))
               (when slot
                 (setf (aref entries slot) (1+ block))
                 (fill entries 0 :start (1+ slot) :end (+ slot +tbm-stride+))
                 slot)))))))

(defun tbm-add-page (map block)
  (tbm-insert-page map block nil))

(declaim (inline tbm-set-offset))

(defun tbm-set-offset (entries slot offset)
  (let ((index (+ slot 1 (ash offset -5))))
    (setf (aref entries index) (logior (aref entries index) (ash 1 (logand offset 31))))))

(defun tbm-add-tid (map block offset &optional recheck)
  "Reject impossible offsets. Native compaction can retain LP_DEAD
holes pending index cleanup. Unlike C's MaxHeapTuplesPerPage cap on
line pointers, these can leave a higher physical offset, so fall back
to a page recheck for that case."
  (unless (<= 1 offset (floor (- +blcksz+ +size-of-page-header+) +size-of-item-id+))
    (ereport "XX001" "tuple offset out of range: ~d" offset))
  (let ((slot (tbm-insert-page map block (< offset +tbm-offset-limit+))))
    (when slot
      (tbm-set-offset (tid-bitmap-entries map) slot offset)
      (when recheck (tbm-set-offset (tid-bitmap-entries map) slot 0)))))

(defun tbm-next-page (map start)
  "Return block, exact slot or NIL for a lossy page, and recheck flag."
  (let* ((pages (tid-bitmap-pages map))
         (block (if pages (position 1 pages :start start)
                    (when (< start (tid-bitmap-count map)) start))))
    (when block
      (let ((slot (tbm-exact-slot map block)))
        (values block slot (or (not slot) (oddp (aref (tid-bitmap-entries map) (1+ slot)))))))))

(defun tbm-next-offset (map slot start)
  "Return the next one-based TID offset. Bit zero is only the recheck flag."
  (let ((entries (tid-bitmap-entries map)) (start (max 1 start)))
    (loop for i from (ash start -5) below +tbm-words+
          for word = (aref entries (+ slot i 1))
          for mask = (logand word (ash -1 (logand start 31))) then word
          when (plusp mask)
            return (+ (* i 32) (1- (integer-length (logand mask (- mask))))))))

(defun tbm-union-page (map block other slot)
  (let ((out (tbm-insert-page map block slot)))
    (when out
      (let ((x (tid-bitmap-entries map)) (y (tid-bitmap-entries other)))
        (loop for i from 1 to +tbm-words+
              do (setf (aref x (+ out i)) (logior (aref x (+ out i)) (aref y (+ slot i)))))))))

(defun tbm-intersect-page (map block slot other)
  "Keep exact offsets against a lossy page and require a recheck. If
the destination was lossy, recover the other set only in a free slot."
  (let ((x (tid-bitmap-entries map)) (y (tid-bitmap-entries other)))
    (when (tbm-page-present-p other block)
      (let ((in (tbm-exact-slot other block)))
        (cond
          ((not slot)
           (let ((free (and in (tbm-slot map block))))
             (when (and free (zerop (aref x free)))
               (replace x y :start1 free :end1 (+ free +tbm-stride+) :start2 in)
               (tbm-set-offset x free 0)))
           (return-from tbm-intersect-page))
          ((not in)
           (tbm-set-offset x slot 0)
           (return-from tbm-intersect-page))
          (t
           (let ((flags (logior (aref x (1+ slot)) (aref y (1+ in))))
                 (nonempty nil))
             (loop for i from 1 to +tbm-words+
                   for word = (logand (aref x (+ slot i)) (aref y (+ in i)))
                   do (setf (aref x (+ slot i)) word)
                      (when (> word (if (= i 1) 1 0)) (setf nonempty t)))
             (when nonempty
               (when (oddp flags) (tbm-set-offset x slot 0))
               (return-from tbm-intersect-page)))))))
    (when slot (setf (aref x slot) 0))
    (setf (sbit (tid-bitmap-pages map) block) 0)
    (decf (tid-bitmap-count map))))

(defun tbm-combine (map other operation)
  "Update MAP in place, leaving OTHER unchanged. The two maps must be
from the same admission. An all-pages destination without a directory
cannot regain precision on intersection, except for an empty result."
  (unless (and (tid-bitmap-owner map) (eq (tid-bitmap-owner map) (tid-bitmap-owner other)))
    (error "cannot combine bitmaps from different scans"))
  (let ((union-p (ecase operation (:or t) (:and nil))))
    (cond
      ((and union-p (tbm-all-pages-p other)) (tbm-mark-all map))
      ((tbm-all-pages-p map)
       (when (and (not union-p) (zerop (tid-bitmap-count other))) (setf (tid-bitmap-count map) 0)))
      (t
       (loop with source = (if union-p other map)
             with start = 0
             for n from 0
             do (multiple-value-bind (block slot) (tbm-next-page source start)
                  (unless block (return))
                  (when (zerop (logand n 255)) (check-for-interrupts))
                  (if union-p
                      (tbm-union-page map block other slot)
                      (tbm-intersect-page map block slot other))
                  (setf start (1+ block)))))))
  map)
