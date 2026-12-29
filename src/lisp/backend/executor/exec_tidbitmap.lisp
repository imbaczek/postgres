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

(defstruct (tid-bitmap (:constructor %make-tid-bitmap (owner pages singles slots entries capacity bytes)))
  owner (pages nil :type (or null simple-bit-vector))
  (singles nil :type (or null (simple-array (unsigned-byte 8) (*)) (simple-array (unsigned-byte 16) (*))))
  (slots nil :type (or null (simple-array (unsigned-byte 32) (*))))
  (assigned 0 :type fixnum)
  (entries nil :type (or null (simple-array (unsigned-byte 32) (*))))
  (capacity 0 :type fixnum) (count 0 :type fixnum) (bytes 0 :type fixnum))

(defun tbm-array-bytes (payload)
  "Charge an SBCL specialized vector before reserving it. ANALYZE's
sample estimate takes an existing array and uses a conservative header."
  (+ 16 (align-up payload 16)))

(defun tbm-layout (blocks budget)
  "Return bitset capacity, charged bytes and bytes per singleton.
When the bitsets would collide, try to retain one offset per block.
One byte suffices for the first 127 offsets on a large, wide heap.
Higher offsets can still claim a bitset."
  (let ((directory (tbm-array-bytes (ceiling blocks 8))))
    (if (or (zerop blocks) (< budget directory))
        (values 0 0 0)
        (let* ((available (max 0 (logandc2 (- budget directory 16) 15)))
               (stride (* 4 +tbm-stride+))
               (width (cond ((>= available (* stride blocks)) 0)
                            ((>= available (+ stride (tbm-array-bytes (* blocks 2)))) 2)
                            ((>= available (+ stride (tbm-array-bytes blocks))) 1)
                            (t 0)))
               (reserve (if (plusp width) (tbm-array-bytes (* blocks width)) 0))
               (capacity (min blocks (floor (- available reserve) stride)))
               (bitsets (if (plusp capacity) (tbm-array-bytes (* capacity stride)) 0)))
          (values capacity (+ directory reserve bitsets) width)))))

(defun tbm-entry-array (count)
  (make-array (* count +tbm-stride+) :element-type '(unsigned-byte 32) :initial-element 0))

(defun tbm-initial-layout (blocks budget expected capacity bytes)
  "Return the initial number of bitsets and any extra charge. For
sparse input leave some headroom for estimation error. At growth both
vectors and the one-based block directory must fit in the original share.
Keep direct mapping if there is no initial saving, or if it would cost
even a single exact slot."
  (when (and expected (= blocks capacity) (< expected blocks))
    (let* ((initial (max 1 (* 2 expected)))
           (prefix (tbm-array-bytes (* initial 4 +tbm-stride+)))
           (slots (tbm-array-bytes (* blocks 4)))
           (extra (+ prefix slots)))
      (when (and (< extra (* capacity 4 +tbm-stride+)) (<= (+ bytes extra) budget))
        (return-from tbm-initial-layout (values initial extra)))))
  (values capacity 0))

(defun tbm-create (owner budget &optional expected)
  "Charge the candidate arrays, including their two-word SBCL headers
and alignment, before allocation. The fixed scan descriptors have no
per-candidate state. VACUUM's growable offset sets cannot bound the
directory or discard offsets, since removing a live TID is never safe."
  (let ((blocks (tbm-owner-blocks owner)))
    (multiple-value-bind (capacity bytes width) (tbm-layout blocks budget)
      (multiple-value-bind (initial extra) (tbm-initial-layout blocks budget expected capacity bytes)
        (%make-tid-bitmap
         owner (when (plusp bytes) (make-array blocks :element-type 'bit :initial-element 0))
         (case width
           (1 (make-array blocks :element-type '(unsigned-byte 8) :initial-element 0))
           (2 (make-array blocks :element-type '(unsigned-byte 16) :initial-element 0)))
         (when (plusp extra) (make-array blocks :element-type '(unsigned-byte 32) :initial-element 0))
         (when (plusp initial) (tbm-entry-array initial))
         capacity (+ bytes extra))))))

(defun tbm-release-arrays (map)
  (setf (tid-bitmap-pages map) nil (tid-bitmap-singles map) nil (tid-bitmap-entries map) nil
        (tid-bitmap-slots map) nil (tid-bitmap-assigned map) 0 (tid-bitmap-capacity map) 0))

(defun tbm-close (map)
  (tbm-release-arrays map)
  (setf (tid-bitmap-owner map) nil (tid-bitmap-count map) 0))

(declaim (inline tbm-all-pages-p tbm-slot tbm-exact-slot tbm-page-present-p))

(defun tbm-all-pages-p (map)
  (and (null (tid-bitmap-pages map)) (plusp (tid-bitmap-count map))))

(defun tbm-slot (map block &optional create-p)
  "Look up BLOCK in the sparse one-based slot directory. Zero means
unassigned. Direct maps derive the slot from the block number."
  (let ((slots (tid-bitmap-slots map))
        (capacity (tid-bitmap-capacity map)))
    (cond (slots
           (let ((ordinal (aref slots block)))
             (when (and create-p (zerop ordinal))
               (setf ordinal (tbm-assign-slot map slots block)))
             (when (plusp ordinal) (* +tbm-stride+ (1- ordinal)))))
          ((plusp capacity)
           (* +tbm-stride+ (if (< block capacity) block (mod block capacity)))))))

(defun tbm-exact-slot (map block)
  "A nonnegative slot addresses a bitset. A negative slot encodes one
offset shifted left by one, with the low bit reserved for recheck."
  (let ((single (and (tid-bitmap-singles map) (aref (tid-bitmap-singles map) block))))
    (if (and single (plusp single))
        (- single)
        (let ((slot (tbm-slot map block)))
          (when (and slot (= (1+ block) (aref (tid-bitmap-entries map) slot))) slot)))))

(declaim (inline tbm-singleton-offset))

(defun tbm-singleton-offset (slot)
  (when (and slot (minusp slot)) (ash (- slot) -1)))

(defun tbm-page-present-p (map block)
  (let ((pages (tid-bitmap-pages map)))
    (if pages (plusp (sbit pages block)) (tbm-all-pages-p map))))

(defun tbm-mark-all (map)
  "A bitmap without a directory is empty until the first candidate."
  (tbm-release-arrays map)
  (setf (tid-bitmap-count map) (tbm-owner-blocks (tid-bitmap-owner map)))
  nil)

(declaim (inline tbm-set-offset))

(defun tbm-set-offset (entries slot offset)
  (declare (type (simple-array (unsigned-byte 32) (*)) entries)
           (type fixnum slot offset))
  (let ((index (+ slot 1 (ash offset -5))))
    (setf (aref entries index) (logior (aref entries index) (ash 1 (logand offset 31))))))

(defun tbm-assign-slot (map slots block)
  "Assign a new one-based slot on first use of BLOCK. Keep its ordinal
even across removal and reinsertion. Grow once to the charged capacity
if the estimate was low."
  (let ((next (tid-bitmap-assigned map))
        (entries (tid-bitmap-entries map)))
    (when (= (* next +tbm-stride+) (length entries))
      (setf (tid-bitmap-entries map)
            (replace (tbm-entry-array (tid-bitmap-capacity map)) entries)))
    (setf (aref slots block) (1+ next)
          (tid-bitmap-assigned map) (1+ next))))

(defun tbm-reset-slot (map block)
  "Claim and clear the slot for BLOCK, including a reused dropped slot.
Displacement leaves the former owner's membership bit set, so that page
becomes lossy and is rechecked."
  (let* ((slot (tbm-slot map block t))
         (entries (tid-bitmap-entries map)))
    (when slot
      (setf (aref entries slot) (1+ block))
      (fill entries 0 :start (1+ slot) :end (+ slot +tbm-stride+))
      slot)))

(defun tbm-clear-slot (map block slot)
  (when slot
    (if (minusp slot)
        (setf (aref (tid-bitmap-singles map) block) 0)
        (setf (aref (tid-bitmap-entries map) slot) 0))))

(defun tbm-recheck-p (map slot)
  (or (not slot) (if (minusp slot) (oddp slot) (oddp (aref (tid-bitmap-entries map) (1+ slot))))))

(defun tbm-drop-page (map block slot)
  (tbm-clear-slot map block slot)
  (setf (sbit (tid-bitmap-pages map) block) 0)
  (decf (tid-bitmap-count map)))

(defun tbm-insert-page (map block exact-p &optional offset recheck)
  "Return a bitset slot if the caller still needs to add offsets.
A singleton keeps one offset until another requires a bitset. An existing
lossy page must stay lossy even after new exact probes."
  (let ((pages (tid-bitmap-pages map))
        (singles (tid-bitmap-singles map)))
    (unless pages (return-from tbm-insert-page (tbm-mark-all map)))
    (if (zerop (sbit pages block))
        (progn
          (setf (sbit pages block) 1)
          (incf (tid-bitmap-count map))
          (when exact-p
            (if (and offset singles
                     (or (< offset 128) (typep singles '(simple-array (unsigned-byte 16) (*)))))
                (progn (setf (aref singles block) (+ (* 2 offset) (if recheck 1 0))) nil)
                (tbm-reset-slot map block))))
        (let ((slot (tbm-exact-slot map block)))
          (cond ((not exact-p) (tbm-clear-slot map block slot) nil)
                ((or (not slot) (not (minusp slot))) slot)
                ((eql offset (tbm-singleton-offset slot))
                 (when recheck (setf (aref singles block) (logior 1 (- slot))))
                 nil)
                (t
                 (let ((out (tbm-reset-slot map block)))
                   (tbm-clear-slot map block slot)
                   (when out
                     (tbm-set-offset (tid-bitmap-entries map) out (tbm-singleton-offset slot))
                     (when (oddp slot) (tbm-set-offset (tid-bitmap-entries map) out 0)))
                   out)))))))

(defun tbm-add-page (map block)
  (tbm-insert-page map block nil))

(defun tbm-add-tid (map block offset &optional recheck previous-slot)
  "Reject impossible offsets. Native compaction can retain LP_DEAD
holes pending index cleanup. Unlike C's MaxHeapTuplesPerPage cap on
line pointers, these can leave a higher physical offset, so fall back
to a page recheck for that case. A single producer may feed the returned
slot back on its next call for this map. Check its owner even then."
  (declare (type fixnum block) (type (or null fixnum) previous-slot))
  (unless (<= 1 offset (floor (- +blcksz+ +size-of-page-header+) +size-of-item-id+))
    (ereport "XX001" "tuple offset out of range: ~d" offset))
  (let ((slot (if (and previous-slot (< offset +tbm-offset-limit+)
                       (= (1+ block) (aref (tid-bitmap-entries map) previous-slot)))
                  previous-slot
                  (tbm-insert-page map block (< offset +tbm-offset-limit+) offset recheck))))
    (when slot
      (tbm-set-offset (tid-bitmap-entries map) slot offset)
      (when recheck (tbm-set-offset (tid-bitmap-entries map) slot 0))
      slot)))

(defun tbm-next-page (map start)
  "Return block, exact slot or NIL for a lossy page, and recheck flag."
  (let* ((pages (tid-bitmap-pages map))
         (block (if pages (position 1 pages :start start)
                    (when (< start (tid-bitmap-count map)) start))))
    (when block
      (let ((slot (tbm-exact-slot map block)))
        (values block slot (tbm-recheck-p map slot))))))

(defun tbm-next-offset (map slot start)
  "Return the next one-based TID offset. Bit zero is only the recheck flag."
  (let ((offset (tbm-singleton-offset slot)))
    (when offset
      (return-from tbm-next-offset (when (>= offset start) offset))))
  (let ((entries (tid-bitmap-entries map)) (start (max 1 start)))
    (loop for i from (ash start -5) below +tbm-words+
          for word = (aref entries (+ slot i 1))
          for mask = (logand word (ash -1 (logand start 31))) then word
          when (plusp mask)
            return (+ (* i 32) (1- (integer-length (logand mask (- mask))))))))

(defun tbm-union-page (map block other slot)
  (let ((offset (tbm-singleton-offset slot)))
    (when offset (return-from tbm-union-page (tbm-add-tid map block offset (oddp slot)))))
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
      (let* ((in (tbm-exact-slot other block))
             (offset (or (tbm-singleton-offset slot) (tbm-singleton-offset in))))
        (cond
          (offset
           (when (and (or (not slot) (eql offset (tbm-next-offset map slot offset)))
                      (or (not in) (eql offset (tbm-next-offset other in offset))))
             (when (or slot (tid-bitmap-singles map))
               (let ((again (or (tbm-recheck-p map slot) (tbm-recheck-p other in))))
                 (tbm-drop-page map block slot)
                 (tbm-add-tid map block offset again)))
             (return-from tbm-intersect-page)))
          ((not slot)
           (let* ((free (and in (tbm-slot map block t)))
                  (target (tid-bitmap-entries map)))
             (when (and free (zerop (aref target free)))
               (replace target y :start1 free :end1 (+ free +tbm-stride+) :start2 in)
               (tbm-set-offset target free 0)))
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
    (tbm-drop-page map block slot)))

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
