;;;; B-tree batch routing and checked leaf runs.

(in-package #:pg)

(defun btree-append-rightmost-run (node route keys position stride tids)
  "Return the number of consecutive increasing keys added to the rightmost leaf.
The caller holds the writer lock across the previous insertion and this run.
If the first insertion lands inside the leaf, stop after that one key.
Only extend the page after validating its last slot. Each subsequent key
must strictly exceed its predecessor so no equal-key TID can intervene."
  (let ((target (btree-insert-route-rightmost-leaf route))
        (last (btree-insert-route-last-key route))
        (added 0))
    (when (and target tids (key< last (svref keys position)))
      (with-wal-page-batch
        (let* ((page (buf-read node target))
               (key (svref keys position))
               (slot (and page (btree-insert-plain-leaf page key (caar tids) (cdar tids)))))
          (when slot
            (setf added 1 last key)
            (when (= slot (page-lp-count page))
              (loop for (block . offset) in (cdr tids)
                    for i from (+ position stride) by stride
                    for next = (svref keys i)
                    while (and (key< last next) (btree-plain-leaf-room-p page next))
                    while (page-add-item page (encode-leaf-entry next block offset))
                    do (incf added)
                       (setf last next)))
            (buf-write node target page :main :insert-leaf)
            (mark-dirty node)
            (btree-record-mutation node added))))
      (setf (btree-insert-route-last-key route) last))
    added))

(defun btree-fill-checked-leaf (node target first-key visit)
  "Let VISIT offer entries for one checked leaf under the writer lock.
Stop at the first refusal. Only plain insertions preserve the validated
item shapes and the routes to other leaves."
  (declare (dynamic-extent visit))
  (let ((added 0))
    (with-wal-page-batch
      (let ((page (buf-read node target)))
        (when (and page (btree-page-layout-p page)
                   (btree-plain-leaf-room-p page first-key)
                   (btree-plain-leaf-items-valid-p page (page-lp-count page) (btree-return-tuple first-key)))
          (flet ((offer (key tid &optional checked-slot)
                   (let ((slot (and (btree-plain-leaf-room-p page key)
                                    (or checked-slot (btree-validated-leaf-insert-slot page key (car tid) (cdr tid))))))
                     (when (and slot (page-add-item page (encode-leaf-entry key (car tid) (cdr tid))
                                                    :offset-number slot))
                       (incf added)))))
            (declare (dynamic-extent #'offer))
            (funcall visit #'offer))
          (when (plusp added)
            (buf-write node target page :main :insert-leaf)
            (mark-dirty node)
            (btree-record-mutation node added)))))
    added))

(defun btree-insert-checked-run (node leaves row keys position stride tids)
  "Consume consecutive probes for one leaf. Leave singletons to the scalar writer."
  (let ((target (svref leaves row)))
    (if (and target (cdr tids) (eql target (svref leaves (1+ row))))
        (btree-fill-checked-leaf
         node target (svref keys position)
         (lambda (offer)
           (loop for tid in tids for i from position by stride for j from row
                 while (and (eql target (svref leaves j)) (funcall offer (svref keys i) tid)))))
        0)))

(defstruct btree-insert-groups
  heads links slots
  (direction nil :type (member nil -1 1) :read-only t))

(declaim (inline btree-extend-key-order))

(defun btree-extend-key-order (order before after)
  "Return 1 or -1 while keys stay strictly ordered. Start with NIL.
A tie or reversal ends the ordered prefix and returns zero."
  (let ((step (key-compare after before)))
    (if (or (null order) (= step order)) step 0)))

(defun btree-key-batch-direction (keys)
  "Return 1 or -1 only for strict key order, which also proves distinctness."
  (loop with order = nil
        for i from 1 below (length keys)
        do (setf order (btree-extend-key-order order (svref keys (1- i)) (svref keys i)))
           (when (zerop order) (return nil))
        finally (return order)))

(defun btree-absent-key-slot (page count key gap direction)
  "Return the insertion gap only for a physically absent key.
On an unchanged leaf, the next key in strict order can start at the last
gap. Check up to three neighbors for dense runs before binary search.
A physical match or an unused slot makes the proof inconclusive."
  (declare (inline btree-compare-page-key)
           (type (or null fixnum) gap)
           (type (member nil 1 -1) direction))
  (when (and gap direction)
    (loop repeat 3
          for slot = (if (plusp direction) gap (1- gap))
          do (unless (<= 1 slot count) (return-from btree-absent-key-slot gap))
             (let ((order (btree-compare-page-key page slot key 6 count)))
               (cond ((or (null order) (zerop order)) (return-from btree-absent-key-slot nil))
                     ((/= order direction) (return-from btree-absent-key-slot gap))
                     (t (incf gap direction))))))
  (multiple-value-bind (slot match) (btree-page-key-lower-bound page count key 1 (1+ count) 6)
    (unless match slot)))

(defun btree-probe-insert-groups (node keys)
  "Check a batch of unique octet keys while holding the index writer lock.
Group by downlink at each level to borrow each page once. Retain strict
order, row links and original lower bounds. Ambiguous routes, repeated
keys and physical matches need the ordinary visibility-aware path."
  (multiple-value-bind (level root) (btree-read-meta node)
    (let* ((size (length keys))
           (direction (btree-key-batch-direction keys))
           (heads (make-hash-table :size size))
           (links (make-array size))
           (targets (make-array size :initial-element root))
           (scratch *btree-equality-probe-pages*))
      (flet ((regroup ()
               (clrhash heads)
               (loop for i downfrom (1- size) to 0
                     for target = (svref targets i)
                     do (setf (svref links i) (gethash target heads)
                              (gethash target heads) i))))
        (regroup)
        (loop for depth downfrom level to 0
              for leaf-p = (zerop depth)
              do (call-with-buf-read-page-cache
                  node
                  (lambda (read-page)
                    (maphash
                     (lambda (block first)
                       (let ((page (funcall read-page block)))
                         (unless page (ereport "XX000" "index page ~a is missing" block))
                         ;; REGROUP preserves input order on each page.
                         (loop with gap = nil
                               with count = (and leaf-p (page-lp-count page))
                               for i = first then (svref links i) while i
                               for key = (svref keys i)
                               for target = (if leaf-p
                                                (setf gap (btree-absent-key-slot page count key gap direction))
                                                (btree-equal-page-children page key))
                               do (unless (integerp target)
                                    (return-from btree-probe-insert-groups nil))
                                  (setf (svref targets i) target))))
                     heads))
                  (when scratch (if leaf-p (btree-probe-leaf-scratch scratch) (btree-probe-branch scratch))))
              unless leaf-p do (regroup)))
      (unless direction
        (let ((seen (make-hash-table :size size :test #'equalp :hash-function #'wal-crc32)))
          (loop for key across keys
                do (when (gethash key seen) (return-from btree-probe-insert-groups nil))
                   (setf (gethash key seen) t))))
      (make-btree-insert-groups :heads heads :links links :slots targets :direction direction))))

(defun btree-adjusted-insert-slot (keys slots links start i)
  "Shift the original gap by earlier plain inserts on this leaf.
Keys in the same gap are distinct and must be compared directly."
  (let ((at (svref slots i)))
    (+ at (loop for j = start then (svref links j) until (= i j)
                for other = (svref slots j)
                count (or (< other at)
                          (and (= other at) (key< (svref keys j) (svref keys i))))))))

(defun btree-offer-checked-group (keys groups start pending offer)
  "Reuse the original insertion gaps for distinct, physically absent keys.
Regrouping preserves strict batch order. Otherwise track this leaf's
ordered prefix. Earlier inserts shift every ascending gap and no descending
gap. After a turn, adjust only short prefixes before searching the page."
  (let ((links (btree-insert-groups-links groups))
        (slots (btree-insert-groups-slots groups))
        (direction (btree-insert-groups-direction groups)))
    (loop with order = direction
          for i = start then next while i
          for rank from 0
          for next = (svref links i)
          for key = (svref keys i)
          for gap = (svref slots i)
          for slot = (case order
                       ((nil -1) gap)
                       (1 (+ gap rank))
                       (0 (when (< rank 16) (btree-adjusted-insert-slot keys slots links start i))))
          while (funcall offer key (svref pending i) slot)
          do (setf (svref pending i) nil)
             (when (and next (null direction) (not (eql order 0)))
               (setf order (btree-extend-key-order order key (svref keys next)))))))

(defun btree-insert-checked-groups (node groups keys tids scratch)
  "Consume GROUPS before releasing the writer lock or splitting a leaf.
Retry every unconsumed suffix in input order by descending from the root."
  (let ((slots (btree-insert-groups-slots groups))
        (pending (coerce tids 'simple-vector)))
    (maphash
     (lambda (target start)
       (btree-fill-checked-leaf
        node target (svref keys start)
        (lambda (offer)
          (btree-offer-checked-group keys groups start pending offer))))
     (btree-insert-groups-heads groups))
    (let ((first (position-if #'identity pending)))
      (when first
        ;; The first refusal often needs a split. Finish it before
        ;; routing the remaining keys from the current root.
        (let ((tid (svref pending first)))
          (btree-insert-unlocked node (svref keys first) (car tid) (cdr tid) nil scratch))
        (let* ((start (1+ first))
               (count (count-if #'identity pending :start start)))
          (when (plusp count)
            (let* ((remaining (make-array count))
                   (entries (loop with index = 0 for i from start below (length pending)
                                  for tid = (svref pending i) when tid
                                  do (setf (svref remaining index) (svref keys i)) (incf index)
                                  and collect tid)))
              ;; After the first scalar write the old lower bounds are unusable.
              ;; Reuse their vector only as storage for fresh downlinks.
              (btree-insert-routed-batch node remaining entries scratch slots)))))))
  (values))

(defun btree-try-build-posting (node posting)
  "Try the longest prefix that fits in the leaf's free space during a single-writer build.
Return the TID count, zero for a full plain leaf or NIL for scalar insertion."
  (let* ((key (btree-leaf-posting-key posting))
         (entries (btree-leaf-posting-entries posting))
         (first (car entries)))
    (with-wal-page-batch
      (multiple-value-bind (level block) (btree-read-meta node)
        (loop repeat level do (setf block (btree-insert-branch-child node block key)))
        (let* ((page (buf-read node block))
               (count (and page (btree-page-layout-p page)
                           (min (btree-leaf-posting-count posting)
                                (btree-posting-span-limit (length key) (page-free-space page)))))
               (slot (and count (btree-plain-leaf-insert-slot page key (second first) (third first))))
               (last (when (and slot (>= count 2)) (nth (1- count) entries))))
          (cond ((null slot) nil)
                ((null last) 0)
                ((and (eql slot (btree-validated-leaf-insert-slot page key (second last) (third last)))
                      (page-add-item page (encode-leaf-posting posting count) :offset-number slot))
                 (buf-write node block page :main :take-ownership)
                 (mark-dirty node)
                 (btree-record-mutation node count)
                 count)))))))

(defun btree-insert-build-posting (node posting)
  "Consume a private posting. Retry after a scalar insert can split or compact
a full leaf. On overlap or segmented keys, finish the entire run individually."
  (loop for left = (btree-leaf-posting-count posting)
        for entries = (btree-leaf-posting-entries posting)
        for added = (and (> left 1) (btree-try-build-posting node posting))
        do (cond ((null added)
                  (loop for (key block offset) in entries
                        do (btree-insert-unlocked node key block offset))
                  (return))
                 ((= added left) (return))
                 ((zerop added)
                  (destructuring-bind (key block offset) (car entries)
                    (btree-insert-unlocked node key block offset))
                  (setf added 1)))
           (setf (btree-leaf-posting-count posting) (- left added)
                 (btree-leaf-posting-entries posting) (nthcdr added entries))))

(defun btree-route-batch-leaves (node keys leaves start scratch)
  "Fill LEAVES from START through the end of the key batch in input order.
Restart from the current root even if only a leaf appears to have split.
All branch borrows end before the caller resumes writes."
  (multiple-value-bind (level root) (btree-read-meta node)
    (fill leaves root :start start :end (length keys))
    (loop repeat level do
      (call-with-buf-read-page-cache
       node
       (lambda (read-page)
         (loop for i from start below (length keys)
               for block = (svref leaves i)
               do (setf (svref leaves i)
                        (btree-insert-page-child (funcall read-page block) block (svref keys i)))))
       scratch)))
  leaves)

(defun btree-insert-routed-batch (node keys tids scratch leaves &key sorted-p)
  "Route a dense batch from the current root under the index writer lock.
After a split recompute at most one batch worth of downlinks in total.
Only sorted builds can use matching old endpoints to predict a single
leaf run and let the rightmost append path handle it. Unordered inserts
can cross many leaves or run backwards even within one old leaf."
  (let* ((count (length keys))
         (route (make-btree-insert-route
                 :checked-leaves (when (> count 1)
                                   (btree-route-batch-leaves node keys leaves 0 scratch))))
         (budget count))
    (flet ((refresh (start)
             (let ((remaining (- count start)))
               (when (and (<= 2 remaining budget)
                          (or (not sorted-p)
                              (/= (svref leaves start) (svref leaves (1- count)))))
                 (decf budget remaining)
                 (setf (btree-insert-route-checked-leaves route)
                       (btree-route-batch-leaves node keys leaves start scratch))))))
      (declare (dynamic-extent #'refresh))
      (btree-insert-batch-unlocked node route keys 0 1 tids scratch #'refresh))))

(defun btree-insert-batch-unlocked (node route keys position stride tids scratch &optional refresh)
  "Insert one index's column of the prepared key matrix in input order.
The writer lock protects ROUTE through every page batch and split.
REFRESH may reroute the unwritten suffix when a scalar write invalidates
the checked downlinks, even if the root did not change."
  (loop with row = 0
        while tids
        for leaves = (btree-insert-route-checked-leaves route)
        for added = (cond (leaves (btree-insert-checked-run node leaves row keys position stride tids))
                          ((btree-insert-route-rightmost-leaf route)
                           (btree-append-rightmost-run node route keys position stride tids))
                          (t 0))
        do (when (zerop added)
             (btree-insert-unlocked node (svref keys position) (caar tids) (cdar tids)
                                    (and leaves (svref leaves row)) scratch route)
             (when (and refresh leaves (cdr tids) (null (btree-insert-route-checked-leaves route)))
               (funcall refresh (1+ row)))
             (setf added 1))
           (setf tids (nthcdr added tids))
           (incf row added)
           (incf position (* added stride)))
  (values))
