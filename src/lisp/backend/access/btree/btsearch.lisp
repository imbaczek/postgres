;;;; B-tree separator, slot and leaf bounds shared by reads and writes.

(in-package #:pg)

(defun btree-equal-child-range (entries key)
  "Return inclusive child offsets for KEY in a nonempty internal page.
A split can leave equal keys in the child immediately before the equal run.
INSERT uses the right endpoint, the last separator at or below KEY, with
child zero as the fallback. The first separator may be stale after inserts
below the previous minimum, so examine every entry."
  (let ((equal-start nil)
        (first 0)
        (last 0))
    (loop for entry in entries
          for index from 0
          for order = (key-compare (car entry) key)
          do (cond
               ((zerop order)
                (unless equal-start
                  (setf equal-start (max 0 (1- index))))
                (setf first equal-start last index))
               (t
                (setf equal-start nil)
                (when (minusp order)
                  (setf first index last index)))))
    (values first last)))

(defstruct btree-scan-bound
  "An encoded key prefix, with equality defined over all of its components."
  (prefix nil :read-only t)
  (inclusive-p t :read-only t))

(defun btree-bound-slice-order (bytes start length bound)
  "Compare the bound prefix with an encoded key slice."
  (let ((prefix (btree-scan-bound-prefix bound)))
    (compare-octet-vector-to-span prefix bytes start (min length (length prefix)))))

(defun btree-bound-key-order (key bound)
  (let ((bytes (btree-logical-key key)))
    (btree-bound-slice-order bytes 0 (length bytes) bound)))

(defun btree-scan-child-range (entries lower upper)
  "Retain children whose separator interval might intersect the scan.
The first child's separator can be stale. Inclusive endpoints can border
duplicates on either side of an equal separator."
  (let ((first 0)
        (last (1- (length entries))))
    (when lower
      (loop for child from 1 below (length entries)
            for order = (btree-bound-key-order (car (aref entries child)) lower)
            while (or (plusp order) (and (zerop order) (not (btree-scan-bound-inclusive-p lower))))
            do (setf first child)))
    (when upper
      (loop for child from 1 below (length entries)
            for order = (btree-bound-key-order (car (aref entries child)) upper)
            when (or (minusp order) (and (zerop order) (not (btree-scan-bound-inclusive-p upper))))
              do (setf last (1- child))
                 (return)))
    (values first last)))

(defun btree-scan-bound-allows-p (key bound direction)
  (let ((bytes (btree-logical-key key)))
    (btree-key-slice-in-scan-p bytes 0 (length bytes) bound direction)))

(defun btree-key-slice-in-scan-p (bytes start length bound direction)
  (or (null bound)
      (let ((order (* direction (btree-bound-slice-order bytes start length bound))))
        (or (minusp order)
            (and (zerop order) (btree-scan-bound-inclusive-p bound))))))

(declaim (sb-ext:maybe-inline btree-compare-page-key))

(defun btree-compare-page-key (page slot logical value-size &optional (slot-count (page-lp-count page)))
  "Compare LOGICAL with the stored key at SLOT.
Return the ordering, value offset and count. Return NIL when SLOT is out of
bounds or is not live. SLOT-COUNT must come from the same immutable page
snapshot."
  (declare (inline page-upper page-u16 page-u32 page-get-lp compare-octet-vector-to-span)
           (optimize (speed 3)))
  (with-live-page-item (page slot start length slot-count)
    (multiple-value-bind (field count key-end)
        (if (= value-size 6)
            (btree-leaf-item-shape page start length)
            (multiple-value-bind (field key-end)
                (btree-internal-item-shape page start length value-size)
              (values field 1 key-end)))
      (let* ((key-start (+ start 2))
             (key-length (- key-end key-start)))
        (values (if (logbitp 15 field)
                    (key-compare logical (btree-unpack-key (subseq page start key-end) field))
                    (compare-octet-vector-to-span logical page key-start key-length))
                key-end count)))))

(defun btree-compare-prefix-to-page-key (prefix page start field key-end)
  "Compare PREFIX with the stored key's prefix. Return any key already decoded.
A negative result places the key above the prefix range, and a positive
result places it below, including when the key is shorter than PREFIX."
  (let ((key-start (+ start 2))
        (prefix-length (length prefix)))
    (if (logbitp 15 field)
        (let* ((key (btree-unpack-key (subseq page start key-end) field))
               (logical (btree-logical-key key)))
          (values (compare-octet-vector-to-span prefix logical 0
                                                (min prefix-length (length logical)))
                  key))
        (compare-octet-vector-to-span prefix page key-start
                                      (min prefix-length (- key-end key-start))))))

(defun btree-probe-scan-bound (page slot bound slot-count value-size)
  "Compare a scan prefix without decoding a speculative tuple.
Decline malformed and segmented entries for the ordinary decoder."
  (with-live-page-item (page slot start size slot-count)
    (multiple-value-bind (field count key-end)
        (if (= value-size 6)
            (btree-leaf-item-shape page start size t)
            (multiple-value-bind (field end) (btree-internal-item-shape page start size 4 t)
              (values field 1 end)))
      (when (and field (not (logbitp 15 field)))
        (values (btree-bound-slice-order page (+ start 2) field bound) key-end count)))))

(defun btree-page-key-lower-bound (page slot-count logical low high value-size &optional after-equal-p)
  "Search slots in [LOW, HIGH) for the first key not less than LOGICAL.
SLOT-COUNT is the line pointer count from the same immutable PAGE snapshot.
A scan bound compares only its prefix and declines speculative decoding.
With AFTER-EQUAL-P, search for the first key greater than LOGICAL instead.
Return the bound, the matching value offset or NIL, the value offset of
BOUND - 1 within the range, and the matching value count or NIL. An upper
bound never reports a match. If a probed slot is not live, return NIL so
the caller can use a linear scan."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type (signed-byte 32) slot-count low high)
           (type (member 4 6) value-size)
           (inline btree-compare-page-key) (optimize (speed 3)))
  (loop with matched = nil
        with matched-count = nil
        with predecessor = nil
        while (< low high)
        for mid = (ash (+ low high) -1)
        do (multiple-value-bind (order position count)
               (if (btree-scan-bound-p logical)
                   (btree-probe-scan-bound page mid logical slot-count value-size)
                   (btree-compare-page-key page mid logical value-size slot-count))
             (declare (type (or null (integer -1 1)) order))
             (cond ((null order) (return nil))
                   ((or (plusp order) (and after-equal-p (zerop order)))
                    (setf low (1+ mid) predecessor position))
                   (t (setf high mid matched (and (zerop order) position)
                            matched-count (and matched count)))))
        finally (return (values low matched predecessor matched-count))))

(defun btree-scan-leaf-range (page lower upper)
  "Restrict a sorted leaf to the slots satisfying both prefix bounds.
Probe the outside slots first so interior leaves cost two comparisons.
Leave the full interval for scalar checks if a probe cannot safely
compare a key, including holes, segmented keys and invalid extents."
  (let* ((lower-offset (page-lower page))
         (count (line-pointer-count-for-lower lower-offset)))
    (when (or (zerop count) (not (or lower upper)))
      (return-from btree-scan-leaf-range (values 1 count t)))
    (unless (and (= (length page) +blcksz+)
                 (slotted-page-bounds-p lower-offset (page-upper page)
                                        (page-u16 page +pd-special-off+)))
      (return-from btree-scan-leaf-range (values 1 count nil)))
    (flet ((edge (bound lower-p low)
             (let* ((slot (if lower-p 1 count))
                    (order (btree-probe-scan-bound page slot bound count 6)))
               (unless order
                 (return-from btree-scan-leaf-range (values 1 count nil)))
               (if (or (if lower-p (minusp order) (plusp order))
                       (and (zerop order) (btree-scan-bound-inclusive-p bound)))
                   (if lower-p 1 (1+ count))
                   ;; Exclusive lower and inclusive upper both skip the equal run.
                   (btree-page-key-lower-bound
                    page count bound low (1+ count) 6
                    (if lower-p (not (btree-scan-bound-inclusive-p bound))
                        (btree-scan-bound-inclusive-p bound)))))))
      (let* ((first (if lower (edge lower t 1) 1))
             (past (when first
                     (if (and upper (<= first count)) (edge upper nil first) (1+ count)))))
        (if past (values first (1- past) t)
            (values 1 count nil))))))

(defun btree-equal-page-children-linear (page key)
  "Find the predecessor and equal separator run when a page contains unused slots."
  (let ((logical (btree-logical-key key))
        (predecessor nil)
        (equal-children nil))
    (loop for slot from 1 to (page-lp-count page)
          do (multiple-value-bind (order position) (btree-compare-page-key page slot logical 4)
               (when order
                 (let ((child (page-u32 page position)))
                   (cond
                     ;; The first live separator may be the stale lower fence.
                     ((or (null predecessor) (plusp order))
                      (setf predecessor child))
                     ((zerop order) (push child equal-children))
                     (t (return)))))))
    (cond (equal-children (coerce (cons predecessor (nreverse equal-children)) 'simple-vector))
          (predecessor (vector predecessor))
          (t #()))))

(defun btree-branch-bound (page logical count &optional after-equal-p)
  "Search branch separators starting at slot 2 and return the bound, the
preceding downlink offset, and the matching downlink offset or NIL. Slot 1
may have a stale key, so use its downlink when the bound is slot 2. If a
required slot is not live, return a NIL offset for linear fallback."
  (when (plusp count)
    (multiple-value-bind (bound matched previous)
        (btree-page-key-lower-bound page count logical 2 (1+ count) 4 after-equal-p)
      (when bound
        (values bound (or previous (nth-value 1 (btree-compare-page-key page 1 logical 4 count)))
                matched)))))

(defun btree-equal-page-children (page key)
  "Retain the predecessor and every child with an equal separator.
Only the first separator may be stale after an insert below the old minimum.
Return a block when binary search identifies a single child. A linear
fallback always returns a vector, which cannot supply an insertion hint."
  (let* ((logical (btree-logical-key key))
         (count (page-lp-count page)))
    (when (zerop count) (return-from btree-equal-page-children #()))
    (multiple-value-bind (first position match-offset) (btree-branch-bound page logical count)
      (unless position
        (return-from btree-equal-page-children (btree-equal-page-children-linear page key)))
      (let ((predecessor (page-u32 page position)))
        (unless match-offset (return-from btree-equal-page-children predecessor))
        (let ((children (list (page-u32 page match-offset))))
          (loop for slot from (1+ first) to count
                do (multiple-value-bind (order next) (btree-compare-page-key page slot logical 4 count)
                     ;; A hole in the equal run requires a scan of all live separators.
                     (unless order
                       (return-from btree-equal-page-children (btree-equal-page-children-linear page key)))
                     (unless (zerop order) (return))
                     (push (page-u32 page next) children)))
          (coerce (cons predecessor (nreverse children)) 'simple-vector))))))

(defun btree-plain-branch-count (page)
  "Return the number of slots if every private branch entry is a plain downlink.
Decline holes, packed keys and malformed entries without probing their data."
  (let ((count (page-lp-count page)))
    (and (plusp count)
         (<= (+ +size-of-page-header+ (* count +size-of-item-id+)) (page-upper page) (length page))
         (loop for i from 1 to count
               always (with-live-page-item (page i start len count)
                        (let ((field (btree-internal-item-shape page start len 4 t)))
                          (and field (not (logbitp 15 field))))))
         count)))

(declaim (inline btree-plain-downlink))

(defun btree-plain-downlink (page slot)
  "Read a block number after BTREE-PLAIN-BRANCH-COUNT has checked the page."
  (multiple-value-bind (start flags size) (page-get-lp page slot)
    (declare (ignore flags))
    (page-u32 page (- (+ start size) 4))))

(defun btree-scan-page-children (page lower upper)
  "Detach only the downlinks intersecting the scan, in ascending order.
The first separator may be stale. Search from slot two and retain the
predecessor of each cut, including the child before an inclusive lower
bound where duplicates can begin. Holes and segmented keys need the
decoded live separators used by BTREE-SCAN-CHILD-RANGE."
  (let* ((count (btree-plain-branch-count page))
         (entries (unless count (coerce (btree-page-entries page t) 'simple-vector))))
    (flet ((predecessor (bound after-equal-p)
             (1- (btree-page-key-lower-bound page count bound 2 (1+ count) 4 after-equal-p))))
      (multiple-value-bind (first last)
          (if entries
              (btree-scan-child-range entries lower upper)
              (values (if lower (predecessor lower (not (btree-scan-bound-inclusive-p lower))) 1)
                      (if upper (predecessor upper (btree-scan-bound-inclusive-p upper)) count)))
        (let ((children (make-array (max 0 (1+ (- last first))) :element-type '(unsigned-byte 32))))
          (loop for slot from first to last
                do (setf (aref children (- slot first))
                         (if entries (cdr (aref entries slot)) (btree-plain-downlink page slot))))
          children)))))

(defun btree-plain-branch-block (page key count)
  "Find a single downlink in a branch certified by BTREE-PLAIN-BRANCH-COUNT.
Unlike BTREE-BRANCH-BOUND this never needs a match position. Equality
requires the regular scan to collect every child, including the predecessor.
Slot one contributes only its downlink because its key may be stale."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type (integer 1 65535) count)
           (inline page-get-lp page-u32 compare-octet-vector-to-span)
           (optimize (speed 3)))
  (loop with low of-type (signed-byte 32) = 2
        with high of-type (signed-byte 32) = (1+ count)
        with logical = (btree-logical-key key)
        while (< low high)
        for mid = (ash (+ low high) -1)
        do (multiple-value-bind (start flags len) (page-get-lp page mid)
             (declare (ignore flags))
             (case (compare-octet-vector-to-span logical page (+ start 2) (- len 6))
               (0 (return nil))
               (-1 (setf high mid))
               (1 (setf low (1+ mid)))))
        finally (return (btree-plain-downlink page (1- low)))))

(defun btree-compare-packed-key-spans (left left-start left-size right right-start right-size)
  "Compare packed key slices in unsigned byte order.
Walk the validated spans directly to avoid generic sequence dispatch."
  (declare (type (simple-array (unsigned-byte 8) (*)) left right)
           (type fixnum left-start left-size right-start right-size)
           (optimize (speed 3) (safety 1)))
  (loop for index fixnum from 0 below (min left-size right-size)
        for a = (aref left (the fixnum (+ left-start index)))
        for b = (aref right (the fixnum (+ right-start index)))
        unless (= a b) return (- a b)
          finally (return (- left-size right-size))))
