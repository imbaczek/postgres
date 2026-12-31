;;;; Bounded, bidirectional B-tree scans and TID delivery.

(in-package #:pg)

(defstruct btree-scan-frame
  "An internal frame owns immutable child blocks. A leaf retains a page image."
  level children page next end
  bounds-checked-p
  (posting-position 0 :type fixnum)
  (posting-remaining 0 :type fixnum))

(defstruct btree-scan-cursor
  relfilenode lower upper (step 1 :type (member -1 1)) stack)

(defun btree-scan-push-node (cursor level block &optional leaf-scratch)
  "Push a scan frame, using the caller-owned LEAF-SCRATCH cell when supplied."
  (check-for-interrupts)
  (with-buf-read-page (page (btree-scan-cursor-relfilenode cursor) block)
    (unless page (ereport "XX001" "index page ~a is missing" block))
    (let* ((leaf-p (zerop level))
           (lower (btree-scan-cursor-lower cursor))
           (upper (btree-scan-cursor-upper cursor))
           (children (unless leaf-p (btree-scan-page-children page lower upper))))
      (multiple-value-bind (first last checked)
          (if leaf-p
              (btree-scan-leaf-range page lower upper)
              (values 0 (1- (length children))))
        (when (<= first last)
          (when (minusp (btree-scan-cursor-step cursor))
            (rotatef first last))
          ;; The previous leaf has been popped before reusing the private image.
          (let ((leaf (when leaf-p
                        (if leaf-scratch
                            (setf (car leaf-scratch) (copy-private-page page (car leaf-scratch)))
                            (copy-private-page page)))))
            (push (make-btree-scan-frame :level level :children children
                                         :next first :end last :page leaf :bounds-checked-p checked)
                  (btree-scan-cursor-stack cursor))))))))

(declaim (inline btree-read-scan-tid))

(declaim (inline btree-scan-tid-pair))

(defun btree-scan-tid-pair (block offset scratch)
  "Fill caller-owned SCRATCH when the caller can consume a borrowed pair."
  (if scratch
      (progn
        (setf (car scratch) block (cdr scratch) offset)
        scratch)
      (cons block offset)))

(defun btree-read-scan-tid (page position scratch)
  (declare (inline page-u16 page-u32))
  (btree-scan-tid-pair (page-u32 page position) (page-u16 page (+ position 4)) scratch))

(defun btree-scan-leaf-tid (page slot lower upper &optional equality-key (step 1) tid-scratch)
  "Return the first in-range TID and the byte position and count of any remaining TIDs."
  (with-live-page-item (page slot start length)
    (multiple-value-bind (field count tid-start) (btree-leaf-item-shape page start length)
      (let* ((key-start (+ start 2))
             (key-length (- tid-start key-start)))
        (when (if (logbitp 15 field)
                  (let ((key (btree-unpack-key (subseq page start tid-start) field)))
                    (if equality-key
                        (zerop (key-compare key equality-key))
                        (and (btree-scan-bound-allows-p key lower 1)
                             (btree-scan-bound-allows-p key upper -1))))
                  (if equality-key
                      (zerop (compare-octet-vector-to-span (btree-logical-key equality-key)
                                                           page key-start key-length))
                      (and (btree-key-slice-in-scan-p page key-start key-length lower 1)
                           (btree-key-slice-in-scan-p page key-start key-length upper -1))))
          (let ((position (if (plusp step) tid-start (+ tid-start (* 6 (1- count))))))
            (values (btree-read-scan-tid page position tid-scratch)
                    (+ position (* 6 step))
                    (1- count))))))))

(defun btree-scan-next-tid (cursor &optional leaf-scratch tid-scratch)
  "Yield one in-range heap TID. Hold the lease unless confined to a private prefix.
A detaching clone can give newly visited leaves a private LEAF-SCRATCH cell.
When supplied, return TID-SCRATCH itself. The caller must consume the TID
before reusing the cell."
  (let ((step (btree-scan-cursor-step cursor)))
    (loop for frame = (first (btree-scan-cursor-stack cursor))
          while frame
          for position = (btree-scan-frame-next frame)
          for level = (btree-scan-frame-level frame)
          do (cond ((plusp (btree-scan-frame-posting-remaining frame))
                    (let ((page (btree-scan-frame-page frame))
                          (offset (btree-scan-frame-posting-position frame)))
                      (decf (btree-scan-frame-posting-remaining frame))
                      (incf (btree-scan-frame-posting-position frame) (* 6 step))
                      (return (btree-read-scan-tid page offset tid-scratch))))
                   ((plusp (* step (- position (btree-scan-frame-end frame))))
                    (pop (btree-scan-cursor-stack cursor)))
                   (t
                    (incf (btree-scan-frame-next frame) step)
                    (if (plusp level)
                        (btree-scan-push-node cursor (1- level)
                                              (aref (btree-scan-frame-children frame) position)
                                              leaf-scratch)
                        (multiple-value-bind (tid next remaining)
                            (btree-scan-leaf-tid (btree-scan-frame-page frame) position
                                                 (btree-scan-cursor-lower cursor)
                                                 (btree-scan-cursor-upper cursor) nil step tid-scratch)
                          (when tid
                            (when (plusp remaining)
                              (setf (btree-scan-frame-posting-position frame) next
                                    (btree-scan-frame-posting-remaining frame) remaining))
                            (return tid)))))))))

#+x86-64
(defun btree-refill-plain-leaf-tids (page output position end step)
  "Decode a bounded run of singleton TIDs from an immutable leaf image.
Stop before a hole, invalid extent, segmented key, or posting so the scalar
reader handles that position at the next pull. Pin once to read the adjacent
line pointers and TIDs without pinning each field separately."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type (simple-array (unsigned-byte 64) (*)) output)
           (inline page-u16 page-u32)
           (type fixnum position end)
           (type (member -1 1) step)
           (optimize (speed 3)))
  (let ((upper (the (unsigned-byte 16) (page-upper page)))
        (page-size (length page))
        (slots (the fixnum (page-lp-count page)))
        (used 0))
    (unless (and (<= 1 position slots) (<= 1 end slots)
                 (<= (+ +size-of-page-header+ (* slots +size-of-item-id+)) page-size))
      (return-from btree-refill-plain-leaf-tids 0))
    (sb-sys:with-pinned-objects (page)
      (let ((sap (sb-sys:vector-sap page)))
        (loop while (and (< used (length output))
                         (if (plusp step) (<= position end) (>= position end)))
              for lp-offset of-type fixnum =
                                           (+ +size-of-page-header+ (* (1- position) +size-of-item-id+))
              do (multiple-value-bind (start flags size)
                     (decode-page-line-pointer (sb-sys:sap-ref-32 sap lp-offset))
                   (let ((item-end (+ start size)))
                     (unless (and (= flags +lp-normal+)
                                  (btree-leaf-item-fits-p upper start size page-size))
                       (return))
                     (let* ((field (sb-sys:sap-ref-16 sap start))
                            (tid (cond ((= field (- size 8)) (- item-end 6))
                                       ((<= +btree-return-flag+ field (1- +btree-posting-flag+))
                                        (nth-value 2 (btree-leaf-item-shape page start size t))))))
                       ;; Stop before an uncertain slot. Only the scalar
                       ;; reader may raise an error for a consumed item.
                       (unless tid (return))
                       (setf (aref output used)
                             (logior (sb-sys:sap-ref-32 sap tid)
                                     (ash (sb-sys:sap-ref-16 sap (+ tid 4)) 32))))
                     (incf used)))
                 (incf position step))))
    used))

#+x86-64
(defun make-btree-plain-leaf-tid-puller ()
  "Cache decoded TIDs for one cursor over checked leaf intervals, advancing only when consumed.
A detached clone reads from the ordinary frame position and never shares the
refill buffer. The buffer only contains packed TIDs and does not retain pages."
  (let ((buffer nil)
        (next 0)
        (end 0))
    (lambda (cursor leaf-scratch tid-scratch)
      (block next-tid
        (let ((frame (car (btree-scan-cursor-stack cursor))))
          (when (and frame (btree-scan-frame-bounds-checked-p frame)
                     (zerop (btree-scan-frame-posting-remaining frame)))
            (let ((position (btree-scan-frame-next frame))
                  (step (btree-scan-cursor-step cursor)))
              (when (= next end)
                (let ((last (btree-scan-frame-end frame))
                      (page (btree-scan-frame-page frame)))
                  (when (and (if (plusp step) (<= position last) (>= position last))
                             (typep page '(simple-array (unsigned-byte 8) (*))))
                    (unless buffer (setf buffer (make-array 32 :element-type '(unsigned-byte 64))))
                    (setf next 0
                          end (btree-refill-plain-leaf-tids page buffer position last step)))))
              (when (< next end)
                (let ((value (aref buffer next)))
                  (incf next)
                  (incf (btree-scan-frame-next frame) step)
                  (setf (car tid-scratch) (ldb (byte 32 0) value)
                        (cdr tid-scratch) (ldb (byte 16 32) value))
                  (return-from next-tid tid-scratch))))))
        (btree-scan-next-tid cursor leaf-scratch tid-scratch)))))

(defun btree-scan-empty-p (lower upper)
  "Detect crossing endpoints, taking inclusive suffixes into account."
  (when (and lower upper)
    (let ((low-key (btree-scan-bound-prefix lower))
          (high-key (btree-scan-bound-prefix upper)))
      (case (key-compare low-key high-key)
        (-1 (and (not (btree-scan-bound-inclusive-p lower))
                 (zerop (btree-bound-key-order high-key lower))))
        (0 (not (and (btree-scan-bound-inclusive-p lower)
                     (btree-scan-bound-inclusive-p upper))))
        (1 (or (not (btree-scan-bound-inclusive-p upper))
               (not (zerop (btree-bound-key-order low-key upper)))))))))

(defun open-btree-scan-cursor-unlocked (relfilenode lower upper &key backward-p leaf-scratch)
  "Open a prefix-bounded scan under the caller's relation read lease.
A caller supplying LEAF-SCRATCH owns the cell until the cursor is discarded."
  (let ((cursor (make-btree-scan-cursor :relfilenode relfilenode :lower lower :upper upper
                                        :step (if backward-p -1 1))))
    (unless (btree-scan-empty-p lower upper)
      (multiple-value-bind (level root) (btree-read-meta relfilenode)
        (btree-scan-push-node cursor level root leaf-scratch)))
    cursor))

(defun isolate-btree-scan-prefix (cursor)
  "After the first leaf TID, isolate a private prefix and return the next full key.
The last slot must be untouched and strictly beyond its predecessor. Its
key then restarts the scan inclusively even across a split or a duplicate
run. A posting in progress still belongs to the prefix. On uncertainty,
keep the path intact for ordinary traversal under the read lease.
The secondary value is the detached path, clipped by exactly one slot.
Only an unchanged-tree proof under a fresh lease permits restoring them."
  (let* ((frame (car (btree-scan-cursor-stack cursor)))
         (step (btree-scan-cursor-step cursor)))
    (when (and frame (btree-scan-frame-bounds-checked-p frame))
      (let* ((page (btree-scan-frame-page frame))
             (count (page-lp-count page))
             (end (btree-scan-frame-end frame))
             (prior (- end step)))
        (when (and (<= 1 prior count)
                   (not (minusp (* step (- end (btree-scan-frame-next frame))))))
          (with-live-page-item (page end start size count)
            (multiple-value-bind (field tids key-end) (btree-leaf-item-shape page start size t)
              (declare (ignore tids))
              (when (and field (not (logbitp 15 field)))
                (let* ((bound (make-btree-scan-bound :prefix (subseq page (+ start 2) key-end)))
                       (order (btree-probe-scan-bound page prior bound count 6)))
                  (when (and order (plusp (* step order)))
                    (setf (btree-scan-frame-end frame) prior)
                    (values bound (shiftf (btree-scan-cursor-stack cursor) (list frame)))))))))))))
