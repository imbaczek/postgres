;;;; bufpage.lisp -- PostgreSQL page layout: PageHeaderData + ItemIdData.

(in-package #:pg)

;;; PageHeaderData field offsets.
(defconstant +pd-lsn-off+ 0)
(defconstant +pd-checksum-off+ 8)
(defconstant +pd-flags-off+ 10)
;; Native B-tree pages store their kind in the first flags byte.
(defconstant +btree-page-meta+ 1)
(defconstant +btree-page-leaf+ 2)
(defconstant +btree-page-internal+ 3)
(defconstant +pd-lower-off+ 12)
(defconstant +pd-upper-off+ 14)
(defconstant +pd-special-off+ 16)
(defconstant +pd-pagesize-version-off+ 18)
(defconstant +pd-prune-xid-off+ 20)

;;; On-disk integers are native-endian in PostgreSQL; this box is x86_64
;;; (little-endian), so page accessors use little-endian.

(defmacro return-x86-page-word (name page offset width reader)
  "Use a pinned little-endian load when all requested bytes are in bounds."
  #+x86-64
  `(when (and (typep ,page '(simple-array (unsigned-byte 8) (*)))
              (typep ,offset 'fixnum)
              (<= 0 ,offset (- (length ,page) ,width)))
     (return-from ,name
       (sb-sys:with-pinned-objects (,page)
         (,reader (sb-sys:vector-sap ,page) ,offset))))
  #-x86-64
  (declare (ignore name page offset width reader))
  #-x86-64 nil)

(declaim (sb-ext:maybe-inline page-u16 page-u32 page-set-u32 page-set-lp))

(defun page-u16 (page off)
  (flet ((load-word (page off)
           (logior (aref page off)
                   (ash (aref page (1+ off)) 8))))
    (declare (inline load-word))
    (if (and (typep page '(simple-array (unsigned-byte 8) (*))) (typep off 'fixnum))
        (locally (declare (optimize (speed 3))) (load-word page off))
        (load-word page off))))

(defun page-u32 (page off)
  (flet ((load-word (page off)
           (logior (aref page off)
                   (ash (aref page (+ off 1)) 8)
                   (ash (aref page (+ off 2)) 16)
                   (ash (aref page (+ off 3)) 24))))
    (declare (inline load-word))
    (return-x86-page-word page-u32 page off 4 sb-sys:sap-ref-32)
    (if (and (typep page '(simple-array (unsigned-byte 8) (*))) (typep off 'fixnum))
        (locally (declare (optimize (speed 3))) (load-word page off))
        (load-word page off))))

(defun page-u64 (page off)
  (return-x86-page-word page-u64 page off 8 sb-sys:sap-ref-64)
  (logior (page-u32 page off)
          (ash (page-u32 page (+ off 4)) 32)))

#+(or x86-64 arm64)
(defun equal-packed-word-prefix (left right right-start limit)
  "Return the equal prefix in whole machine words between two packed vectors.
The caller establishes the same element layout for both vectors and bounds
both spans in bytes. Word equality is independent of byte order."
  (declare (type (or (simple-array (unsigned-byte 8) (*)) simple-string) left right)
           (type fixnum right-start limit)
           (optimize (speed 3) (safety 1)))
  (sb-sys:with-pinned-objects (left right)
    (let ((left-sap (sb-sys:vector-sap left))
          (right-sap (sb-sys:vector-sap right)))
      #+arm64
      (unless (zerop (logand 7 (logior (sb-sys:sap-int left-sap)
                                       (+ (sb-sys:sap-int right-sap) right-start))))
        (return-from equal-packed-word-prefix 0))
      (let ((start (sb-sys:sap+ right-sap right-start))
            (index 0))
        (declare (type fixnum index))
        (flet ((match (at)
                 (declare (type fixnum at))
                 (= (sb-sys:sap-ref-64 left-sap at) (sb-sys:sap-ref-64 start at))))
          (declare (inline match))
          ;; Amortize the bounds check on long prefixes. Resume at the
          ;; first unequal group to locate the exact mismatching word.
          (loop while (and (<= index (- limit 32))
                           (match index) (match (+ index 8))
                           (match (+ index 16)) (match (+ index 24)))
                do (incf index 32))
          (loop while (and (<= index (- limit 8)) (match index))
                do (incf index 8))
          index)))))
(declaim (sb-ext:maybe-inline compare-octet-vector-to-span))
(defun compare-octet-vector-to-span (left right right-start right-length)
  "Compare a complete octet vector with a slice of another in unsigned byte order."
  (flet ((compare-slice (left right right-start right-length start)
           (let ((left-length (length left)))
             (loop for i from start below (min left-length right-length)
                   for j from (+ right-start start)
                   for a = (aref left i)
                   for b = (aref right j)
                   do (cond ((< a b) (return -1))
                            ((> a b) (return 1)))
                   finally (return (signum (- left-length right-length)))))))
    (declare (inline compare-slice))
    (if (and (typep left '(simple-array (unsigned-byte 8) (*)))
             (typep right '(simple-array (unsigned-byte 8) (*)))
             (typep right-start 'fixnum) (typep right-length 'fixnum))
        (locally (declare (optimize (speed 3)))
          (let ((start
                  #+(or x86-64 arm64)
                  (let ((common (min (length left) right-length)))
                    (if (and (>= common 32) (>= right-start 0)
                             (<= common (- (length right) right-start)))
                        (equal-packed-word-prefix left right right-start common)
                        0))
                  #-(or x86-64 arm64) 0))
            (compare-slice left right right-start right-length start)))
        (compare-slice left right right-start right-length 0))))

(defun page-set-u16 (page off v)
  (flet ((store-word (page off v)
           (setf (aref page off) (ldb (byte 8 0) v)
                 (aref page (1+ off)) (ldb (byte 8 8) v))))
    (declare (inline store-word))
    (if (and (typep page '(simple-array (unsigned-byte 8) (*)))
             (typep off 'fixnum) (typep v 'fixnum))
        (locally (declare (optimize (speed 3))) (store-word page off v))
        (store-word page off v)))
  v)

(defun page-set-u32 (page off v)
  #+x86-64
  (when (and (typep page '(simple-array (unsigned-byte 8) (*)))
             (typep off 'fixnum) (<= 0 off (- (length page) 4))
             (typep v '(unsigned-byte 32)))
    (sb-sys:with-pinned-objects (page)
      (setf (sb-sys:sap-ref-32 (sb-sys:vector-sap page) off) v))
    (return-from page-set-u32 v))
  (setf (aref page off) (logand v #xFF)
        (aref page (+ off 1)) (logand (ash v -8) #xFF)
        (aref page (+ off 2)) (logand (ash v -16) #xFF)
        (aref page (+ off 3)) (logand (ash v -24) #xFF))
  v)

(defun page-set-u64 (page off v)
  (page-set-u32 page off (logand v #xFFFFFFFF))
  (page-set-u32 page (+ off 4) (logand (ash v -32) #xFFFFFFFF))
  v)

(defun make-page ()
  (make-array +blcksz+ :element-type '(unsigned-byte 8) :initial-element 0))

(defun page-init (&optional (page (make-page) page-supplied-p))
  "Initialize a supplied page, or allocate a fresh initialized page."
  (when page-supplied-p
    (if (typep page '(simple-array (unsigned-byte 8) (*)))
        (locally (declare (optimize (speed 3))) (fill page 0))
        (fill page 0)))
  (page-set-u16 page +pd-lower-off+ +size-of-page-header+)
  (page-set-u16 page +pd-upper-off+ +blcksz+)
  (page-set-u16 page +pd-special-off+ +blcksz+)
  (page-set-u16 page +pd-pagesize-version-off+
                (logior +blcksz+ +pg-page-layout-version+))
  page)

(declaim (sb-ext:maybe-inline page-lower page-lp-count))

(defun page-lower (page) (page-u16 page +pd-lower-off+))
(declaim (sb-ext:maybe-inline page-upper))
(defun page-upper (page) (page-u16 page +pd-upper-off+))
(defun (setf page-lower) (v page) (page-set-u16 page +pd-lower-off+ v))
(defun (setf page-upper) (v page) (page-set-u16 page +pd-upper-off+ v))

(declaim (inline slotted-page-bounds-p))

(defun slotted-page-bounds-p (lower upper special)
  "Check heap and B-tree line pointer geometry without an opaque trailer."
  (and (<= +size-of-page-header+ lower upper +blcksz+)
       (= special +blcksz+)
       (zerop (mod (- lower +size-of-page-header+) +size-of-item-id+))))

(declaim (inline line-pointer-count-for-lower))

(defun line-pointer-count-for-lower (lower)
  (floor (- lower +size-of-page-header+) +size-of-item-id+))

(defun page-lp-count (page)
  (line-pointer-count-for-lower (page-lower page)))

#+sbcl
(declaim (sb-ext:maybe-inline page-get-lp))

(declaim (inline decode-page-line-pointer))

(defun decode-page-line-pointer (packed)
  "Return the offset, flags and length encoded in an ItemIdData word."
  (declare (type (unsigned-byte 32) packed))
  (values (ldb (byte 15 0) packed)
          (ldb (byte 2 15) packed)
          (ldb (byte 15 17) packed)))

(defun page-get-lp (page offnum)
  "Return (values lp_off lp_flags lp_len) for 1-based OFFNUM."
  (decode-page-line-pointer
   (page-u32 page (+ +size-of-page-header+ (* (1- offnum) +size-of-item-id+)))))

(defmacro with-live-page-item ((page offnum off len &optional line-pointer-count) &body body)
  "Run BODY when OFFNUM on PAGE has a normal line pointer.

PAGE and OFFNUM are each evaluated once. OFF and LEN are bound to the line
pointer's tuple offset and length; invalid, unused, and dead slots are skipped.
Supply LINE-POINTER-COUNT when iterating over an immutable page version."
  (let ((page-value (gensym "PAGE-"))
        (offnum-value (gensym "OFFNUM-"))
        (flags (gensym "FLAGS-")))
    `(let ((,page-value ,page)
           (,offnum-value ,offnum))
       (when (<= 1 ,offnum-value ,(or line-pointer-count `(page-lp-count ,page-value)))
         (multiple-value-bind (,off ,flags ,len)
             (page-get-lp ,page-value ,offnum-value)
           (declare (ignorable ,len))
           (when (= ,flags +lp-normal+)
             ,@body))))))

(defmacro do-page-items ((page offnum off flags len &optional (pin-page-p t)) &body body)
  "Visit each line pointer with the page and its slot count evaluated once.
On x86-64, a bounded simple page can stay pinned for the whole walk."
  (let ((source (gensym "PAGE-"))
        (count (gensym "COUNT-"))
        #+x86-64 (position (gensym "POSITION-"))
        #+x86-64 (sap (gensym "SAP-")))
    (flet ((visit (read-pointer)
             `(multiple-value-bind (,off ,flags ,len) ,read-pointer
                (declare (ignorable ,off ,flags ,len))
                ,@body)))
      (let ((portable `(loop for ,offnum from 1 to ,count
                             do ,(visit `(page-get-lp ,source ,offnum)))))
        `(let* ((,source ,page)
                (,count (page-lp-count ,source)))
           ,(if pin-page-p
                #+x86-64
                `(if (and (typep ,source '(simple-array (unsigned-byte 8) (*)))
                          (<= 0 ,count
                              (floor (- (length ,source) +size-of-page-header+) +size-of-item-id+)))
                     (sb-sys:with-pinned-objects (,source)
                       (let ((,sap (sb-sys:vector-sap ,source)))
                         (loop for ,offnum fixnum from 1 to ,count
                               for ,position fixnum from +size-of-page-header+ by +size-of-item-id+
                               do ,(visit `(decode-page-line-pointer (sb-sys:sap-ref-32 ,sap ,position))))))
                     ,portable)
                #-x86-64 portable
                portable))))))

(defmacro do-live-page-items ((page offnum off len &optional pin-page-p) &body body)
  "Visit each normal line pointer, binding its slot, offset and length.
A non-NIL PIN-PAGE-P at expansion time enables the bounded page walk."
  (let ((flags (gensym "FLAGS-")))
    `(do-page-items (,page ,offnum ,off ,flags ,len ,pin-page-p)
       (when (= ,flags +lp-normal+)
         ,@body))))

(defun page-set-lp (page offnum off flags len)
  (page-set-u32 page (+ +size-of-page-header+
                        (* (1- offnum) +size-of-item-id+))
                (logior (logand off #x7FFF)
                        (ash (logand flags #x3) 15)
                        (ash (logand len #x7FFF) 17))))

(defun page-free-space (page)
  (- (page-upper page) (page-lower page)))

(declaim (inline initialize-compacted-page-header copy-normal-page-item))

(defun initialize-compacted-page-header (source destination slots)
  "Copy the header into a cleared compaction destination and reserve its line pointers."
  (declare (type fixnum slots))
  (replace destination source :end2 +size-of-page-header+)
  (setf (page-lower destination) (+ +size-of-page-header+ (* +size-of-item-id+ slots))))

(defun copy-normal-page-item (source destination slot offset length upper &optional lower)
  "Copy a normal item and return the new upper boundary, setting SLOT.
When LOWER is supplied, return NIL before writing an overlapping item."
  (declare (type (unsigned-byte 15) offset length) (type fixnum upper))
  (decf upper (the fixnum (maxalign length)))
  (when (and lower (< upper lower)) (return-from copy-normal-page-item nil))
  ;; Specialize short tuple copies and keep bulk REPLACE for wide tuples.
  (if (<= length 256)
      (replace destination source :start1 upper :start2 offset :end2 (+ offset length))
      (locally (declare (notinline replace))
        (replace destination source :start1 upper :start2 offset :end2 (+ offset length))))
  (page-set-lp destination slot upper +lp-normal+ length)
  upper)

(defun page-compact (page &optional scratch)
  "Move live tuple data to the top of the page, preserving line pointers.
SCRATCH, when supplied, is a separate private page reused for compaction."
  (flet ((compact (page new)
           (let ((n (page-lp-count page))
                 (upper +blcksz+))
             (declare (type fixnum n upper) (inline maxalign page-u32 page-set-u32 page-set-lp))
             (initialize-compacted-page-header page new n)
             (loop for i fixnum from 1 to n
                   do (multiple-value-bind (off flags len) (page-get-lp page i)
                        (declare (type (unsigned-byte 15) off len) (type (unsigned-byte 2) flags))
                        (cond
                          ((= flags +lp-normal+)
                           (setf upper (copy-normal-page-item page new i off len upper)))
                          ;; The cleared destination already encodes LP_UNUSED.
                          ((/= flags +lp-unused+)
                           (page-set-lp new i 0 flags 0)))))
             (setf (page-upper new) upper)
             (locally (declare (notinline replace)) (replace page new))
             page)))
    (declare (inline compact))
    (let ((new (if scratch (fill scratch 0) (make-page))))
      (if (and (typep page '(simple-array (unsigned-byte 8) (*)))
               (typep new '(simple-array (unsigned-byte 8) (*))))
          (locally (declare (optimize (speed 3))) (compact page new))
          (compact page new)))))

(defun page-first-unused-slot (page &optional (start-slot 1))
  "Return the first reusable line pointer at or after the 1-based START-SLOT.
Return NIL when no slot remains, including when START-SLOT is past the end."
  (check-type start-slot (integer 1 #.most-positive-fixnum))
  (let* ((lower (the fixnum (page-lower page)))
         (slot-count (line-pointer-count-for-lower lower))
         (start (if (<= start-slot slot-count)
                    (+ +size-of-page-header+ (* (1- start-slot) +size-of-item-id+))
                    (return-from page-first-unused-slot nil)))
         (end (- lower +size-of-item-id+)))
    (declare (type fixnum start end))
    (flet ((scan (page)
             ;; The two ItemIdData flag bits straddle bytes 1 and 2.
             (loop for offset fixnum from start to end by +size-of-item-id+
                   for slot fixnum from start-slot
                   when (and (zerop (logand (aref page (+ offset 1)) #x80))
                             (zerop (logand (aref page (+ offset 2)) #x01)))
                     return slot)))
      (declare (inline scan))
      (if (typep page '(simple-array (unsigned-byte 8) (*)))
          (locally (declare (optimize (speed 3))) (scan page))
          (scan page)))))

(defun page-add-item (page data &key allow-reuse offset-number
                                  (start 0 start-p) (end (length data) end-p)
                                  (reuse-start-slot 1) compaction-scratch-cell)
  "Copy the span of DATA from START to END into PAGE and return its 1-based line pointer.
Return NIL if there is no room or OFFSET-NUMBER is outside the insertion range.
An explicit OFFSET-NUMBER inserts a pointer and shifts subsequent pointers,
as PageAddItemExtended does; callers must allow existing pointer numbers to change.
When the offset is omitted and ALLOW-REUSE is true, LP_UNUSED slots may be
recycled. LP_DEAD slots remain unavailable until VACUUM has removed every
index entry that can reference them and changed them to LP_UNUSED.
A caller can advance REUSE-START-SLOT after consuming the earliest free slot
on a private page. The car of COMPACTION-SCRATCH-CELL holds a separate private
page allocated on demand.
The second value indicates slot reuse. The third gives the new item's byte offset."
  (declare (inline page-set-lp page-set-u32 maxalign))
  (when (or start-p end-p)
    (unless (and (integerp start) (integerp end) (<= 0 start end (length data)))
      (error "invalid page item span [~s, ~s)" start end)))
  (let* ((len (- end start))
         (aligned (maxalign len))
         (lower (page-lower page))
         (upper (page-upper page))
         (next-slot (1+ (line-pointer-count-for-lower lower)))
         (slot nil)
         (reused-p nil))
    (cond
      (offset-number
       (unless (<= 1 offset-number next-slot)
         (return-from page-add-item nil)))
      (allow-reuse
       (setf slot (page-first-unused-slot page reuse-start-slot)
             reused-p (not (null slot)))))
    ;; Compaction rebuilds both boundaries while preserving slot numbers.
    (let ((required (+ (if slot 0 +size-of-item-id+) aligned)))
      (when (> required (- upper lower))
        (page-compact page
                      (when compaction-scratch-cell
                        (or (car compaction-scratch-cell)
                            (setf (car compaction-scratch-cell) (make-page)))))
        (setf lower (page-lower page) upper (page-upper page))
        (when (> required (- upper lower)) (return-from page-add-item nil))))
    (unless slot
      (setf slot (or offset-number next-slot))
      (when offset-number
        (let ((pointer-start (+ +size-of-page-header+ (* (1- slot) +size-of-item-id+))))
          (when (< pointer-start lower)
            (replace page page :start1 (+ pointer-start +size-of-item-id+)
                               :start2 pointer-start :end2 lower))))
      (setf (page-lower page) (+ lower +size-of-item-id+)))
    (let ((newoff (- upper aligned)))
      (setf (page-upper page) newoff)
      (if (and (typep page '(simple-array (unsigned-byte 8) (*)))
               (typep data '(simple-array (unsigned-byte 8) (*))))
          (locally (declare (optimize (speed 3)))
            (replace page data :start1 newoff :start2 start :end2 end))
          (replace page data :start1 newoff :start2 start :end2 end))
      (page-set-lp page slot newoff +lp-normal+ len)
      (values slot reused-p newoff))))

(defun page-index-tuple-overwrite (page slot item)
  "Replace one normal item on a private, compact index page. Unlike
PAGE-ADD-ITEM, preserve the line pointer number and reuse the old item's
space. As in PageIndexTupleOverwrite, move just the bytes below that
item and adjust offsets by the aligned size delta. Return NIL without
modifying PAGE if the larger item would not fit."
  (declare (type (simple-array (unsigned-byte 8) (*)) page item)
           (inline page-set-lp page-set-u32 maxalign))
  (let* ((lower (page-lower page))
         (upper (page-upper page))
         (special (page-u16 page +pd-special-off+))
         (size (length item)))
    (unless (and (<= +size-of-page-header+ lower upper special +blcksz+)
                 (= special (maxalign special))
                 (<= 1 slot (line-pointer-count-for-lower lower)))
      (ereport "XX001" "invalid index page or slot on replacement"))
    (multiple-value-bind (start flags old-size) (page-get-lp page slot)
      (unless (and (= flags +lp-normal+) (plusp old-size)
                   (<= upper start (+ start old-size) special) (= start (maxalign start)))
        (ereport "XX001" "invalid index item on replacement"))
      (let* ((delta (- (maxalign old-size) (maxalign size)))
             (position (+ start delta)))
        (when (< (+ upper delta) lower) (return-from page-index-tuple-overwrite nil))
        (unless (zerop delta)
          (replace page page :start1 (+ upper delta) :start2 upper :end2 start)
          (setf (page-upper page) (+ upper delta))
          (do-page-items (page i offset state length)
            (when (< offset start)
              (unless (and (= state +lp-normal+) (<= upper offset (+ offset length) start))
                (ereport "XX001" "invalid relocated index item"))
              (page-set-lp page i (+ offset delta) state length))))
        (replace page item :start1 position)
        (page-set-lp page slot position flags size)
        page))))

(defun page-item-data (page offnum)
  "Return a copy of the tuple bytes at 1-based OFFNUM, or NIL if not live."
  (multiple-value-bind (off flags len) (page-get-lp page offnum)
    (when (= flags +lp-normal+)
      (subseq page off (+ off len)))))

(defun page-mark-dead (page offnum)
  (page-set-lp page offnum 0 +lp-dead+ 0)
  page)

(defun page-mark-unused (page offnum)
  (page-set-lp page offnum 0 +lp-unused+ 0)
  page)
