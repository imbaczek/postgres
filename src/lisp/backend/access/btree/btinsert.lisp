;;;; B-tree insertion and split propagation.

;;; Internal-page insertion places a split's separator immediately after the
;;; child it came from (see btree-insert-rec) instead of re-sorting, so equal
;;; separators keep their key-range order even though KEY< is not a total order.

(in-package #:pg)

(defun btree-split-index (sizes capacity total rightmost-append-p)
  "Choose the first fitting boundary closest to the balance or fill target."
  (let ((left-target (when rightmost-append-p (floor (* capacity 9) 10)))
        (left 0)
        (best nil)
        (best-difference nil))
    (loop for (size next) on sizes
          for split from 1
          while next
          do (incf left size)
             (let* ((right (- total left))
                    (difference (abs (- left (or left-target right)))))
               (when (and (<= left capacity) (<= right capacity)
                          (or (null best-difference) (< difference best-difference)))
                 (setf best split best-difference difference))))
    best))

(defun btree-split-entries (entries internal-p &optional rightmost-append-p)
  "Split ENTRIES at a fitting boundary, balancing occupied page bytes by default.
For a rightmost leaf append, use C nbtree's default 90% leaf fillfactor
as the left-page target and leave space on the right for later appends.
Include alignment and line pointers in either case. Signal 54000 if no split fits."
  (let* ((sizes (mapcar (lambda (entry)
                          (multiple-value-bind (payload field)
                              (btree-pack-key (if internal-p (car entry) (btree-leaf-entry-key entry)))
                            (declare (ignore field))
                            (+ +size-of-item-id+
                               (maxalign (+ (length payload) 2
                                            (cond (internal-p 4)
                                                  ((btree-leaf-posting-p entry)
                                                   (* 6 (btree-leaf-posting-count entry)))
                                                  (t (+ 6 (length (btree-return-tuple (first entry)))))))))))
                        entries))
         (total (reduce #'+ sizes :initial-value 0))
         (capacity (- +blcksz+ +size-of-page-header+))
         (best (btree-split-index sizes capacity total (and rightmost-append-p (not internal-p)))))
    (unless best (ereport "54000" "index entry is too large"))
    (values (subseq entries 0 best) (subseq entries best))))

(defun btree-plain-leaf-items-valid-p (page count &optional allow-tuples-p)
  "Check every line pointer and entry shape before a plain-key insertion.
The pinned path shares the portable bounds checks across direct word loads."
  (declare (inline page-u16 page-upper) (optimize (speed 3)))
  (let ((upper (page-upper page)))
    (macrolet ((valid-item-p (upper start flags len read-field allow-tuples-p)
                 `(and (= ,flags +lp-normal+)
                       (btree-leaf-item-fits-p ,upper ,start ,len +blcksz+)
                       (let ((field ,read-field))
                         (cond ((logbitp 15 field) nil)
                               ((or (logbitp 14 field) (and ,allow-tuples-p (logbitp 13 field)))
                                (btree-leaf-item-shape page ,start ,len)
                                t)
                               (t (= field (- ,len 8))))))))
      #+x86-64
      (when (and (typep page '(simple-array (unsigned-byte 8) (*)))
                 (= (length page) +blcksz+)
                 (<= 0 count (floor (- +blcksz+ +size-of-page-header+) +size-of-item-id+)))
        (return-from btree-plain-leaf-items-valid-p
          (sb-sys:with-pinned-objects (page)
            (let ((sap (sb-sys:vector-sap page)))
              (loop repeat count
                    for position fixnum from +size-of-page-header+ by +size-of-item-id+
                    always (multiple-value-bind (start flags len)
                               (decode-page-line-pointer (sb-sys:sap-ref-32 sap position))
                             (valid-item-p upper start flags len (sb-sys:sap-ref-16 sap start) allow-tuples-p)))))))
      (do-page-items (page slot start flags len)
        (unless (valid-item-p upper start flags len (page-u16 page start) allow-tuples-p)
          (return-from btree-plain-leaf-items-valid-p nil)))
      t)))

(defun btree-validated-leaf-insert-slot (page key block offset)
  "Search a leaf whose item shapes were checked before the current run of plain inserts."
  (let ((count (page-lp-count page)) (key (btree-logical-key key)))
    (flet ((before-or-at-p (position)
             (let ((other-block (page-u32 page position)))
               (or (< block other-block)
                   (and (= block other-block)
                        (<= offset (page-u16 page (+ position 4))))))))
      (let ((low 1)
            (high (1+ count)))
        (loop while (< low high)
              for middle = (ash (+ low high) -1)
              do (multiple-value-bind (start flags len) (page-get-lp page middle)
                   (declare (ignore flags))
                   (let* ((field (page-u16 page start))
                          (key-length (logand field +btree-leaf-key-length-mask+))
                          (order (compare-octet-vector-to-span key page (+ start 2) key-length)))
                     (if (or (minusp order)
                             (and (zerop order)
                                  (before-or-at-p (if (logbitp 13 field)
                                                      (+ start 2 key-length)
                                                      (- (+ start len) 6)))))
                         (setf high middle)
                         (setf low (1+ middle))))))
        (when (<= low count)
          (let* ((start (page-get-lp page low))
                 (field (page-u16 page start)))
            (when (logbitp 14 field)
              (let* ((key-length (logandc2 field +btree-posting-flag+))
                     (first-tid (+ start 2 key-length)))
                (when (and (zerop (compare-octet-vector-to-span key page (+ start 2) key-length))
                           (not (before-or-at-p first-tid)))
                  (return-from btree-validated-leaf-insert-slot nil))))))
        low))))

(defun btree-plain-leaf-insert-slot (page key block offset)
  "Find a slot for a plain key without crossing an existing posting's TID range.
A segmented key, non-normal pointer or overlapping posting needs a rebuild."
  (when (btree-plain-leaf-items-valid-p page (page-lp-count page) (btree-return-tuple key))
    (btree-validated-leaf-insert-slot page key block offset)))

(declaim (inline btree-page-layout-p))

(defun btree-page-layout-p (page)
  (slotted-page-bounds-p (page-lower page) (page-upper page) (page-u16 page +pd-special-off+)))

(defun btree-right-edge-below-bound-p (relfilenode lower)
  "Prove the physical index ends before the inclusive LOWER bound.
The caller holds the index writer lock. Exclude every earlier child without
decoding branch keys, then apply the ordinary scan predicate to the last leaf.
Return NIL when the ordinary range scan is needed."
  (multiple-value-bind (level root) (btree-read-meta relfilenode)
    (loop with block = root
          for depth from level downto 0
          do (check-for-interrupts)
             (with-buf-read-page (page relfilenode block)
               (unless page (return-from btree-right-edge-below-bound-p nil))
               (when (zerop depth)
                 (return-from btree-right-edge-below-bound-p
                   (and (= (btree-page-type page) +btree-page-leaf+)
                        (btree-page-layout-p page)
                        (loop for slot from 1 to (page-lp-count page)
                              never (btree-scan-leaf-tid page slot lower nil)))))
               (unless (= (btree-page-type page) +btree-page-internal+)
                 (return-from btree-right-edge-below-bound-p nil))
               (let ((child nil))
                 (do-live-page-items (page slot start size)
                   (multiple-value-bind (field key-end) (btree-internal-item-shape page start size 4 t)
                     (let ((key-start (+ start 2)))
                       (unless (and field (not (logbitp 15 field))
                                    (or (null child)
                                        (plusp (btree-bound-slice-order
                                                page key-start (- key-end key-start) lower))))
                         (return-from btree-right-edge-below-bound-p nil))
                       (setf child (page-u32 page key-end)))))
                 (unless child (return-from btree-right-edge-below-bound-p nil))
                 (setf block child))))))

(defun btree-plain-leaf-room-p (page key)
  (and (not (btree-segmented-payload key))
       (>= (page-free-space page)
           (+ +size-of-item-id+ (maxalign (+ (length (btree-logical-key key)) 8
                                             (length (btree-return-tuple key))))))))

(defun btree-insert-plain-leaf (page key block offset)
  "Insert into an owned leaf with room for the new tuple and its line pointer.
Return NIL without changing PAGE when the general rebuild or split is needed."
  (when (and (btree-page-layout-p page) (btree-plain-leaf-room-p page key))
    (let ((slot (btree-plain-leaf-insert-slot page key block offset)))
      (when slot
        (page-add-item page (encode-leaf-entry key block offset) :offset-number slot)))))

(defun btree-insert-branch-entries (relfilenode block)
  "Decode detached internal entries and release the read handle before descending."
  (with-buf-read-page (page relfilenode block)
    (unless page
      (ereport "XX000" "index page ~a is missing" block))
    (btree-page-entries page t)))

(defun btree-insert-page-child (page block key)
  (unless page
    (ereport "XX000" "index page ~a is missing" block))
  (let ((count (page-lp-count page)))
    (multiple-value-bind (bound position) (btree-branch-bound page (btree-logical-key key) count t)
      (if position
          (values (page-u32 page position) (= bound (1+ count)) bound)
          (let ((entries (btree-page-entries page t)))
            (unless entries (ereport "XX001" "empty B-tree internal page"))
            (let ((remaining (nthcdr (nth-value 1 (btree-equal-child-range entries key)) entries)))
              (values (cdar remaining) (null (cdr remaining)))))))))

(defun btree-insert-branch-child (relfilenode block key &optional scratch)
  "Return the child, whether it is last, and the slot after it for an encoded search."
  (with-buf-read-page (page relfilenode block :main scratch)
    (btree-insert-page-child page block key)))

(defun btree-try-plain-insert (relfilenode block page key tid-block tid-off)
  "Insert into an owned plain leaf and write it.
Return NIL when the general insertion path is needed."
  (when (btree-insert-plain-leaf page key tid-block tid-off)
    (buf-write relfilenode block page :main :insert-leaf)
    (mark-dirty relfilenode)
    t))

(declaim (inline btree-packed-leaf-item))

(defun btree-packed-leaf-item (page incoming slot index)
  "Return the source, offset and size at one-based INDEX after inserting
INCOMING at SLOT on a validated leaf. Neither source is modified."
  (if (= index slot)
      (values incoming 0 (length incoming))
      (multiple-value-bind (start flags size)
          (page-get-lp page (if (< index slot) index (1- index)))
        (declare (ignore flags))
        (values page start size))))

(defun btree-packed-leaf-split (page key tid-block tid-off rightmost-p)
  "Split unsegmented keys without decoding their values. A typed
entry always owns its TID, so equal keys need only an order check.
Use the decoded path when singletons could form a posting instead."
  (unless (and (not (btree-segmented-payload key)) (btree-page-layout-p page))
    (return-from btree-packed-leaf-split nil))
  (let* ((slot (btree-plain-leaf-insert-slot page key tid-block tid-off))
         (count (page-lp-count page)))
    (unless slot (return-from btree-packed-leaf-split nil))
    (let ((incoming (encode-leaf-entry key tid-block tid-off))
          (typed (btree-return-tuple key))
          (capacity (- +blcksz+ +size-of-page-header+))
          (sizes nil)
          (total 0)
          (last-source nil)
          (last-start 0)
          (last-size 0)
          (last-singleton nil))
      (loop for index from 1 to (1+ count)
            do (multiple-value-bind (source start length) (btree-packed-leaf-item page incoming slot index)
                 (let* ((field (page-u16 source start))
                        (key-start (+ start 2))
                        (key-size (logand field +btree-leaf-key-length-mask+))
                        (singleton (not (logbitp 14 field)))
                        (size (+ +size-of-item-id+ (maxalign length))))
                   (when (and typed (not (logbitp 13 field)))
                     (return-from btree-packed-leaf-split nil))
                   (when last-source
                     (let ((order (btree-compare-packed-key-spans
                                   last-source last-start last-size source key-start key-size)))
                       (when (or (plusp order)
                                 (and (zerop order) singleton last-singleton
                                      (or (not typed)
                                          (> (btree-read-packed-tid last-source (+ last-start last-size))
                                             (btree-read-packed-tid source (+ key-start key-size))))))
                         (return-from btree-packed-leaf-split nil))))
                   (setf last-source source last-start key-start
                         last-size key-size last-singleton singleton)
                   (push size sizes)
                   (incf total size))))
      ;; Fragmentation can leave insufficient contiguous space on a page
      ;; whose compacted form still fits all items.
      (when (> total capacity)
        (let ((split (btree-split-index (nreverse sizes) capacity total
                                        (and rightmost-p (= slot (1+ count))))))
          (when split
            (let ((left (btree-new-page nil)) (right (btree-new-page nil)) (separator nil))
              (loop for index from 1 to (1+ count)
                    do (multiple-value-bind (source start length) (btree-packed-leaf-item page incoming slot index)
                         (unless (page-add-item (if (<= index split) left right)
                                                source :start start :end (+ start length))
                           (return-from btree-packed-leaf-split nil))
                         (when (= index (1+ split))
                           (let* ((key-start (+ start 2))
                                  (key-size (logand (page-u16 source start) +btree-leaf-key-length-mask+)))
                             (setf separator (subseq source key-start (+ key-start key-size)))))))
              (values left right separator))))))))

(defun btree-stage-split-pages (relfilenode block old-page new-page separator)
  "Transfer both private sibling pages to the caller's WAL batch."
  (buf-write relfilenode block old-page :main :take-ownership)
  (let ((new-block (buf-nblocks relfilenode)))
    (buf-write relfilenode new-block new-page :main :take-ownership)
    (btree-record-mutation relfilenode)
    (wal-mark-btree-split)
    (mark-dirty relfilenode)
    (values t separator new-block)))

(defun btree-stage-split (relfilenode block old-entries new-entries internal-p)
  "Validate both sibling pages before staging them in the caller's WAL batch."
  (let ((old-page (btree-page-build old-entries internal-p))
        (new-page (btree-page-build new-entries internal-p)))
    (unless (and old-page new-page)
      (ereport "54000" (if internal-p
                           "index internal entry is too large"
                           "index entry is too large")))
    (btree-stage-split-pages
     relfilenode block old-page new-page
     (if internal-p (caar new-entries) (btree-leaf-entry-key (first new-entries))))))

(defvar *btree-posting-scratch-cell* nil
  "The statement owns this cell. Its CAR holds a page allocated on the first posting rebuild.")

(defun btree-rebuild-packed-leaf (page key tid-block tid-off)
  "Return a rebuilt plain leaf, or NIL for the decoded insertion path.
Keep existing postings in packed form so rebuilding a page does not expand
all of their TIDs. Combine adjacent singletons only when needed to fit."
  (unless (and (not (btree-storage-key-p key)) (btree-page-layout-p page))
    (return-from btree-rebuild-packed-leaf nil))
  (let* ((slot (btree-plain-leaf-insert-slot page key tid-block tid-off))
         (count (1+ (page-lp-count page))))
    (unless slot (return-from btree-rebuild-packed-leaf nil))
    (let ((incoming (encode-leaf-entry key tid-block tid-off))
          (capacity (- +blcksz+ +size-of-page-header+))
          (total 0)
          (dedup-possible-p nil)
          (previous-source nil) (previous-key-start 0) (previous-key-size 0)
          (previous-tid 0) (previous-singleton-p nil))
      (flet ((same-singleton-p (source key-start key-size index)
               (multiple-value-bind (next start size) (btree-packed-leaf-item page incoming slot index)
                 (declare (ignore size))
                 (let ((field (page-u16 next start)))
                   (and (= field key-size)
                        (zerop (btree-compare-packed-key-spans
                                source key-start key-size next (+ start 2) field)))))))
        (loop for index from 1 to count
              do (multiple-value-bind (source start length) (btree-packed-leaf-item page incoming slot index)
                   (let* ((field (page-u16 source start))
                          (key-size (logandc2 field +btree-posting-flag+))
                          (key-start (+ start 2))
                          (singleton-p (not (logbitp 14 field))))
                     ;; Compare this span's first TID with the previous span's last.
                     (when previous-source
                       (let ((order (btree-compare-packed-key-spans
                                     previous-source previous-key-start previous-key-size
                                     source key-start key-size)))
                         (when (or (plusp order)
                                   (and (zerop order)
                                        (> previous-tid (btree-read-packed-tid source (+ key-start key-size)))))
                           (return-from btree-rebuild-packed-leaf nil))
                         (when (and (zerop order) singleton-p previous-singleton-p
                                    (>= (btree-posting-span-limit key-size) 2))
                           (setf dedup-possible-p t))))
                     (setf previous-source source
                           previous-key-start key-start
                           previous-key-size key-size
                           previous-tid (btree-read-packed-tid source (- (+ start length) 6))
                           previous-singleton-p singleton-p)
                     (incf total (+ +size-of-item-id+ (maxalign length))))))
        (unless (or (<= total capacity) dedup-possible-p)
          (return-from btree-rebuild-packed-leaf nil))
        (let ((replacement (btree-new-page nil))
              (scratch (car *btree-posting-scratch-cell*))
              (dedup-p (> total capacity))
              (upper +blcksz+)
              (slots 0))
          (declare (type fixnum upper slots) (inline maxalign page-set-lp page-set-u32))
          (loop with index = 1 while (<= index count)
                do (multiple-value-bind (source start length) (btree-packed-leaf-item page incoming slot index)
                     (let* ((field (page-u16 source start))
                            (key-start (+ start 2))
                            (group (if (and dedup-p (not (logbitp 14 field)))
                                       (loop for next from (1+ index)
                                               below (min (1+ count) (+ index (btree-posting-span-limit field)))
                                             while (same-singleton-p source key-start field next)
                                             count t into adjacent
                                             finally (return (1+ adjacent)))
                                       1)))
                       (when (> group 1)
                         (let ((key-end (+ 2 field)))
                           (unless scratch
                             (setf scratch (make-page))
                             (when *btree-posting-scratch-cell*
                               (setf (car *btree-posting-scratch-cell*) scratch)))
                           (replace scratch source :start2 start :end2 (+ start key-end))
                           (page-set-u16 scratch 0 (logior +btree-posting-flag+ field))
                           (dotimes (i group)
                             (multiple-value-bind (member member-start member-length) (btree-packed-leaf-item page incoming slot (+ index i))
                               (replace scratch member :start1 (+ key-end (* i 6))
                                                       :start2 (- (+ member-start member-length) 6)
                                                       :end2 (+ member-start member-length))))
                           (setf source scratch start 0 length (+ key-end (* group 6)))))
                       ;; A fresh page cannot recover space through compaction.
                       ;; Reserve both the line pointer and the aligned tuple before copying.
                       (incf slots)
                       (when (< (- upper (maxalign length))
                                (+ +size-of-page-header+ (* slots +size-of-item-id+)))
                         (return-from btree-rebuild-packed-leaf nil))
                       (setf upper (copy-normal-page-item source replacement slots start length upper))
                       (incf index group))))
          (setf (page-lower replacement) (+ +size-of-page-header+ (* slots +size-of-item-id+))
                (page-upper replacement) upper)
          replacement)))))

(declaim (inline btree-singleton-entry-fits-p))

(defun btree-singleton-entry-fits-p (key)
  "Check whether KEY and its TID can stand on an otherwise empty leaf."
  (<= (+ +size-of-item-id+ (maxalign (+ 8 (length (btree-pack-key key)) (length (btree-return-tuple key)))))
      (- +blcksz+ +size-of-page-header+)))

(defun btree-insert-downlink (node block slot child separator new-block)
  "Insert the new right sibling just after CHILD, as in _bt_insertonpg.
The writer lock keeps SLOT valid throughout the child split. Check the
old entries before copying them unchanged. A missing slot, compressed
separator or full page still needs the decoded rebuild."
  (let ((page (buf-read node block)))
    (unless (and page (= (btree-page-type page) +btree-page-internal+)
                 (btree-page-layout-p page)
                 (<= 2 slot (1+ (page-lp-count page))))
      (return-from btree-insert-downlink nil))
    (do-page-items (page i start flags size)
      (unless (= flags +lp-normal+) (return-from btree-insert-downlink nil))
      (multiple-value-bind (field end) (btree-internal-item-shape page start size 4)
        (when (or (logbitp 15 field)
                  (and (= i (1- slot)) (/= child (page-u32 page end))))
          (return-from btree-insert-downlink nil))))
    (when (page-add-item page (encode-internal-entry separator new-block) :offset-number slot)
      (buf-write node block page :main :take-ownership)
      (mark-dirty node)
      t)))

(defun btree-insert-rec (relfilenode level block key tid-block tid-off rightmost-p &optional branch-scratch)
  "Return split details and a rightmost leaf after a non-splitting plain insert.
A true fifth value certifies that no leaf split occurred anywhere below,
even when rebuilding a full leaf. A parent can absorb a split without
splitting itself, so the first value alone cannot certify leaf hints.
RIGHTMOST-P means descent used the last child of every ancestor."
  (if (zerop level)
      (let ((page (buf-read relfilenode block)))
        (unless page
          (ereport "XX000" "index page ~a is missing" block))
        (when (btree-try-plain-insert relfilenode block page key tid-block tid-off)
          (return-from btree-insert-rec (values nil nil nil (and rightmost-p block) t)))
        ;; A posting may reuse an older key's compressed representation.
        ;; Check that the incoming key can stand alone before deduplication.
        (unless (btree-singleton-entry-fits-p key)
          (ereport "54000" "index entry is too large"))
        (multiple-value-bind (left right separator)
            (btree-packed-leaf-split page key tid-block tid-off rightmost-p)
          (when left
            (return-from btree-insert-rec
              (btree-stage-split-pages relfilenode block left right separator))))
        (let ((built (btree-rebuild-packed-leaf page key tid-block tid-off)))
          (when built
            (buf-write relfilenode block built :main :take-ownership)
            (mark-dirty relfilenode)
            (return-from btree-insert-rec (values nil nil nil nil t))))
        (multiple-value-bind (entries postings-p) (btree-page-entries page nil t)
          (let* ((new-entry (list key tid-block tid-off))
                 (all (if postings-p
                          (btree-insert-packed-leaf-entry entries new-entry)
                          (sort (cons new-entry entries) #'leaf-entry-less-p)))
                 (rightmost-append-p (and rightmost-p (eq new-entry (car (last all)))))
                 (built (btree-page-build all nil)))
            (unless built
              (let ((packed (btree-pack-leaf-entries all)))
                (when packed
                  (setf all packed
                        built (btree-page-build all nil)))))
            (if built
                (progn
                  (buf-write relfilenode block built :main :take-ownership)
                  (mark-dirty relfilenode)
                  (values nil nil nil nil t))
                (multiple-value-bind (old-entries new-entries)
                    (btree-split-entries all nil rightmost-append-p)
                  (btree-stage-split relfilenode block old-entries new-entries nil))))))
      (multiple-value-bind (child last-child-p sibling-slot)
          (btree-insert-branch-child relfilenode block key branch-scratch)
        (multiple-value-bind (split-p sep new-block rightmost-leaf stable-p)
            (btree-insert-rec relfilenode (1- level) child
                              key tid-block tid-off (and rightmost-p last-child-p) branch-scratch)
          (cond ((not split-p)
                 ;; Only encoded searches certify the same probes for a larger key.
                 (values nil nil nil (and sibling-slot rightmost-leaf) stable-p))
                ((and sibling-slot (btree-insert-downlink relfilenode block sibling-slot child sep new-block))
                 (values nil nil nil))
                (t
                 (let* ((entries (btree-insert-branch-entries relfilenode block))
                        (chosen-index (nth-value 1 (btree-equal-child-range entries key)))
                        (all (append (subseq entries 0 (1+ chosen-index))
                                     (list (cons sep new-block))
                                     (subseq entries (1+ chosen-index))))
                        (built (btree-page-build all t)))
                   (if built
                       (progn
                         (buf-write relfilenode block built :main :take-ownership)
                         (mark-dirty relfilenode)
                         (values nil nil nil))
                       (multiple-value-bind (old-entries new-entries)
                           (btree-split-entries all t)
                         (btree-stage-split relfilenode block old-entries new-entries t))))))))))

(defstruct btree-insert-route
  "Insertion hints for one series of writes to an index.
Hold the writer lock and use this route for every insertion into the index
during the series. Discard the route if an enclosing WAL batch aborts.
ROOT-BLOCK is NIL until the first metapage read.
CHECKED-LEAVES holds target blocks by row from batch uniqueness probes
or a build descent. Rebuilding the contents of a leaf leaves its block
and parent downlinks intact. Any split invalidates the remaining hints."
  checked-leaves
  rightmost-leaf
  last-key
  root-level
  root-block)

(defun btree-insert-unlocked (relfilenode key tid-block tid-off &optional checked-leaf branch-scratch route)
  "Insert under the caller's writer lock.
CHECKED-LEAF is the target of an equality probe or build descent for KEY
under the same writer lock.
BRANCH-SCRATCH belongs to the writer and is reused after each branch read.
ROUTE belongs to this index until the writer lock is released. It caches the
metapage root block and level and records the last-child route for increasing keys."
  (let* ((rightmost (and route (btree-insert-route-rightmost-leaf route)
                         (key< (btree-insert-route-last-key route) key)
                         (btree-insert-route-rightmost-leaf route)))
         (target (or rightmost checked-leaf))
         (next-rightmost nil)
         (meta-level nil)
         (meta-root nil))
    (with-wal-page-batch
      (if (and target
               (let ((page (buf-read relfilenode target)))
                 (and page (btree-try-plain-insert relfilenode target page key tid-block tid-off))))
          (setf next-rightmost rightmost)
          (multiple-value-bind (level root)
              (if (and route (btree-insert-route-root-block route))
                  (values (btree-insert-route-root-level route)
                          (btree-insert-route-root-block route))
                  (btree-read-meta relfilenode))
            (setf meta-level level meta-root root)
            (multiple-value-bind (split-p sep new-block leaf stable-p)
                (btree-insert-rec relfilenode level root key tid-block tid-off t branch-scratch)
              (setf next-rightmost leaf)
              (when (and route (not stable-p))
                (setf (btree-insert-route-checked-leaves route) nil))
              (when split-p
                (wal-mark-btree-split)
                (let* ((new-root (buf-nblocks relfilenode))
                       (root-page (btree-page-build
                                   (list (cons (empty-key) root)
                                         (cons sep new-block))
                                   t)))
                  (unless root-page
                    (ereport "54000" "index root is too large"))
                  (buf-write relfilenode new-root root-page :main :take-ownership)
                  (btree-write-meta relfilenode (1+ level) new-root)
                  (setf meta-level (1+ level) meta-root new-root))))))
      ;; Count every insertion for scan invalidation, including plain appends.
      (btree-record-mutation relfilenode))
    (when route
      (setf (btree-insert-route-rightmost-leaf route) next-rightmost
            (btree-insert-route-last-key route) (when next-rightmost key))
      (when meta-root
        (setf (btree-insert-route-root-level route) meta-level
              (btree-insert-route-root-block route) meta-root))))
  (values))

(defun btree-insert (relfilenode key tid-block tid-off)
  (with-btree-relation-lock (relfilenode)
    (btree-insert-unlocked relfilenode key tid-block tid-off)))
