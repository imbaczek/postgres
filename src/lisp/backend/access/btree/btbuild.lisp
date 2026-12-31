;;;; B-tree bulk build for routed batches and private relations.

(in-package #:pg)

(defun btree-insert-grouped-build-batch (node keys count tids)
  "Order a nonunique build batch by key and route one level at a time.
Equal keys retain physical TID order. Ordered probes share a branch
page until the next downlink, including when dirty pages have spilled."
  (let* ((rows (loop for tid in tids for i from 0 collect (cons (svref keys i) tid)))
         (ordered (stable-sort rows #'key< :key #'car))
         (grouped (make-array count))
         (scratch (make-buf-spill-read-cache :spill-only-p t)))
    ;; Reuse the sorted list spine for the writer's parallel TID list.
    (loop for cell on ordered for i from 0
          do (setf (svref grouped i) (caar cell)
                   (car cell) (cdar cell)))
    (btree-insert-routed-batch node grouped ordered scratch (make-array count) :sorted-p t)))

(defun btree-insert-build-batch (node keys count tids unique remaining)
  "Pack dense duplicates in a bounded nonunique build batch under the writer lock.
Sample both halves before packing. Group unordered plain keys by leaf
when there is room for the sort and routing vectors. Allow
128 bytes per row for the three-cell entry, list cells and posting groups.
Unique checks and ordinary DML require their original insertion order.
Return true only when packing halved the item count, so the caller
can amortize later descents over longer runs of repeated keys."
  (flet ((repeats-p (start)
           (loop for i from (1+ start) below (min count (+ start 17))
                   thereis (key= (svref keys start) (svref keys i)))))
    (let ((packed
            (when (and (not unique) (>= remaining (* count 128))
                       (repeats-p 0) (repeats-p (floor count 2)))
              (btree-pack-leaf-entries
               (sort (loop for (block . offset) in tids for i from 0
                           collect (list (svref keys i) block offset))
                     #'leaf-entry-less-p)))))
      ;; Keep the routed writer unless packing removes at least half the items.
      (cond ((and packed (<= (* 2 (length packed)) count))
             (dolist (entry packed)
               (if (btree-leaf-posting-p entry)
                   (btree-insert-build-posting node entry)
                   (btree-insert-unlocked node (first entry) (second entry) (third entry))))
             t)
            ((and (not unique) (not packed)
                  ;; Two conses and two pointer slots per key. A spilled
                  ;; branch can require one shared scratch page.
                  (>= remaining (+ +blcksz+ 256 (* count 48)))
                  ;; Sample only. Rechecking an entire increasing batch
                  ;; duplicates the rightmost writer's comparisons.
                  (loop for i from 1 below (min count 17)
                          thereis (key< (svref keys i) (svref keys (1- i)))))
             (btree-insert-grouped-build-batch node keys count tids)
             nil)
            (t (btree-insert-batch-unlocked node (make-btree-insert-route) keys 0 1 tids nil)
               nil)))))

(defun btree-private-build-key-p (key)
  "Keep compressed keys on the posting-aware path and leave room for
multiple downlinks on every full internal page."
  (and (not (btree-storage-key-p key))
       (<= (length key) (floor +blcksz+ 3))))

(defun btree-pack-private-postings (entries)
  "Coalesce plain (key . packed-TID) cells in stable heap order.
Reuse the first cell for each group. Its cdr holds a complete leaf
item instead of a packed TID. Ordinary posting lists use three-cell
entries, which would require rebuilding every input TID here."
  (loop for tail on entries
        for key = (caar tail)
        for index from 0
        when (zerop (logand index 1023)) do (check-for-interrupts)
          when (and (cdr tail) (key= key (caadr tail)))
            do (let* ((limit (btree-posting-tid-limit key))
                      (count (loop for (other) in tail repeat (max 0 limit)
                                   while (key= key other) count t)))
                 (when (> count 1)
                   (multiple-value-bind (item start) (btree-allocate-posting-item key count)
                     (loop for (nil . tid) in tail repeat count for pos from start by 6
                           do (btree-write-packed-tid item pos tid))
                     (setf (cdar tail) item
                           (cdr tail) (nthcdr count tail))))))
  entries)

(defun btree-build-private-level (relfilenode entries level first-block &optional next-leaf)
  "Pack a sorted level into private pages and return its parent downlinks.
Leaves start at block one, replacing the empty root. Internal pages keep
their first child's low key, as in BTREE-STAGE-SPLIT. A parent needs at
least two children per full page so that successive levels converge.
For a merged leaf stream, the key and leaf bytes expire at the next
pull. Copy the first key for the parent before appending the page."
  (let* ((internal-p (plusp level))
         (capacity (- +blcksz+ +size-of-page-header+))
         (reserve (floor (* capacity (if internal-p 3 1)) 10))
         (block first-block)
         (workspace (unless internal-p (list nil)))
         (parents nil))
    (loop while entries
          for low = (if next-leaf (copy-seq (caar entries)) (caar entries))
          for page = (btree-new-page internal-p)
          do (check-for-interrupts)
             (loop while entries
                   while (btree-append-entry page (car entries) internal-p workspace)
                   do (if next-leaf
                          (unless (setf (car entries) (funcall next-leaf)) (setf entries nil))
                          (pop entries))
                   until (< (page-free-space page) reserve))
             (when (or (zerop (page-lp-count page))
                       (and internal-p entries (< (page-lp-count page) 2)))
               (ereport "54000" "index entry is too large"))
             (with-wal-page-batch
               (buf-write relfilenode block page :main :recycle))
             (push (cons low block) parents)
             (incf block))
    (values (nreverse parents) block)))

(defun btree-build-private (relfilenode entries &key detached-p next-leaf)
  "Load ordered leaf entries into an empty replacement or detached index.
DETACHED-P requires the unpublished relfile owned by CREATE INDEX.
NEXT-LEAF supplies remaining entries in key and physical TID order.
Only the owning transaction can see the pages before the root is installed.
The caller discards the fork on error."
  (with-btree-relation-lock (relfilenode)
    (unless (and entries (or detached-p (current-relation-replacement relfilenode :main))
                 (= (buf-nblocks relfilenode) 2)
                 (multiple-value-bind (level root) (btree-read-meta relfilenode)
                   (and (zerop level) (= root 1)))
                 (zerop (page-lp-count (buf-read relfilenode 1))))
      (error "Expected an empty private index for relation ~d" relfilenode))
    (loop with block = 1
          for level from 0
          do (multiple-value-setq (entries block)
               (btree-build-private-level relfilenode entries level block (and (zerop level) next-leaf)))
             (unless (cdr entries)
               (with-wal-page-batch
                 (btree-write-meta relfilenode level (cdar entries))
                 (btree-record-mutation relfilenode))
               (return)))))
