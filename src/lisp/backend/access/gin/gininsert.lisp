;;;; gininsert.lisp -- Immediate insertion into inline lists and posting trees.

(in-package #:pg)

(declaim (inline gin-leaf-entry))

(defun gin-leaf-entry (token tids root &optional prefix start (count 0))
  "Encode one token. For an append to an inline entry, copy its packed
prefix in one span. A posting tree entry contains only its root block."
  (let* ((size (length token))
         (tag (if root +gin-tree-tag+ (+ count (length tids))))
         (item (index-key-buffer (+ size 2 (if root 4 (* tag +gin-tid-width+))) nil)))
    (setf (aref item 0) size
          (aref item (1+ size)) tag)
    (replace item token :start1 1)
    (if root
        (page-set-u32 item (+ size 2) root)
        (let ((position (+ size 2 (* count +gin-tid-width+))))
          (when prefix
            (replace item prefix :start1 (+ size 2) :end1 position :start2 start))
          (dolist (tid tids)
            (btree-write-packed-tid item position tid)
            (incf position +gin-tid-width+))))
    item))

(defun gin-merge-posting-tids (page count tids limit)
  "Merge a sorted run with a leaf. Consume at most one page of new
TIDs below the next subtree's lower bound, so two pages always suffice."
  (let* ((in 0)
         (out 0)
         (remaining +gin-posting-capacity+)
         (buffer (index-key-buffer (* 2 +gin-posting-capacity+ +gin-tid-width+) nil)))
    (loop while (or (< in count)
                    (and tids (plusp remaining) (or (null limit) (< (car tids) limit))))
          for old = (and (< in count) (gin-read-tid page (gin-posting-position in)))
          for new = (and (plusp remaining) (or (null limit) (and tids (< (car tids) limit))) (car tids))
          do (when (and old (or (null new) (<= old new))) (incf in))
             (when (and new (or (null old) (<= new old)))
               (pop tids)
               (decf remaining))
             (btree-write-packed-tid buffer (* out +gin-tid-width+) (if (and new (or (not old) (< new old))) new old))
             (incf out))
    (values buffer out tids)))

(defun gin-posting-splice (page tids limit)
  "Append directly in physical order. Interleaved TIDs from slot reuse
or a leaf split need a sorted merge. Keep the old link on the last page."
  (let* ((count (gin-posting-count page))
         (end (and (plusp count) (gin-read-tid page (gin-posting-position (1- count))))))
    (when (or (not end) (< end (car tids)))
      (flet ((append-tids (target position)
               (loop while (and tids (< position +gin-posting-capacity+) (or (not limit) (< (car tids) limit)))
                     do (btree-write-packed-tid target (gin-posting-position position) (pop tids))
                        (incf position))
               (gin-set-posting-count target position)))
        (append-tids page count)
        ;; Growing the rightmost leaf preserves all existing postings.
        ;; Start its new neighbor without decoding or copying the old TIDs.
        (when (null limit)
          (let ((right (when tids (gin-new-page +gin-posting-leaf+))))
            (when right (append-tids right 0))
            (return-from gin-posting-splice (values page right tids))))
        (when (or (not tids) (>= (car tids) limit))
          (return-from gin-posting-splice (values page nil tids)))
        (setf count +gin-posting-capacity+)))
    (multiple-value-bind (merged total rest) (gin-merge-posting-tids page count tids limit)
      (let* ((split (> total +gin-posting-capacity+))
             (cut (if split (ash total -1) total))
             (right (when split (gin-new-page +gin-posting-leaf+))))
        (replace page merged :start1 +gin-posting-start+ :end2 (* cut +gin-tid-width+))
        (gin-set-posting-count page cut)
        (when right
          (page-set-u32 right +gin-posting-right-off+ (page-u32 page +gin-posting-right-off+))
          (replace right merged :start1 +gin-posting-start+
                                :start2 (* cut +gin-tid-width+) :end2 (* total +gin-tid-width+))
          (gin-set-posting-count right (- total cut)))
        (values page right rest)))))

(defconstant +gin-writer-page-target+ 64
  "Target private page count. Finish the current leaf and install all
its split downlinks before publishing and descending again.")

(defun gin-insert-postings (writer root tids)
  "Return the unconsumed suffix once this batch can be published."
  (loop while tids
        do (check-for-interrupts)
           (multiple-value-bind (page block path limit) (gin-descend writer root (car tids))
             (multiple-value-bind (left right remaining) (gin-posting-splice page tids limit)
               (gin-finish-split writer block path left right)
               (setf tids remaining)))
        when (>= (hash-table-count (gin-writer-pages writer)) +gin-writer-page-target+)
          return tids))

(defun gin-run-exceeds-p (items limit)
  "Stop at the shorter of the list and LIMIT + 1. LENGTH would rescan long
posting suffixes at every flush. SBCL's NTHCDR walks all LIMIT steps even
for a singleton, the common case when indexing many distinct keys."
  (loop for tail on items for n from 0 thereis (= n limit)))

(defun gin-insert-token (writer token tids)
  "Consume a sorted, distinct run up to the writer's page target. Return
the remaining new TIDs. Publication must retain *all* old TIDs, including
an inline tail that sorts after the first batch of new postings."
  (multiple-value-bind (page block path) (gin-descend writer +gin-entry-root+ token)
    (multiple-value-bind (slot found) (gin-search-page page token)
      (let ((root nil) (rest nil))
        (flet ((insert-entry (&optional start (count 0))
                 ;; The splice copies the whole entry before any page is staged.
                 ;; Only an inline run or a posting root fits here.
                 (let ((item (gin-leaf-entry token tids root (when start page) start count)))
                   (declare (dynamic-extent item))
                   (multiple-value-bind (left right) (gin-splice-item page slot item found)
                     (gin-finish-split writer block path left right)))))
          (when found
            (multiple-value-bind (start count end tree) (gin-entry-postings page slot)
              (when tree
                (return-from gin-insert-token (gin-insert-postings writer tree tids)))
              (when (and (plusp count) (< (gin-read-tid page (- end +gin-tid-width+)) (car tids))
                         (not (gin-run-exceeds-p tids (- +gin-inline-limit+ count))))
                (insert-entry start count)
                (return-from gin-insert-token nil))
              (if (gin-run-exceeds-p tids +gin-inline-limit+)
                  ;; Seed the root before merging a multi-batch run. A page
                  ;; splice preserves every old TID even on the first split.
                  (let ((leaf (gin-new-page +gin-posting-leaf+)))
                    (replace leaf page :start1 +gin-posting-start+ :start2 start :end2 end)
                    (gin-set-posting-count leaf count)
                    (setf root (gin-append-page writer leaf)))
                  (let ((old (loop repeat count for pos from start by +gin-tid-width+
                                   collect (gin-read-tid page pos))))
                    (setf tids (gin-unique-entries (merge 'list old tids #'<)))))))
          (when (or root (gin-run-exceeds-p tids +gin-inline-limit+))
            (unless root (setf root (gin-append-page writer (gin-new-page +gin-posting-leaf+))))
            (setf rest (gin-insert-postings writer root tids))
            (wal-test-pause :gin-posting-promotion))
          (insert-entry)
          rest)))))

(defun gin-insert-groups-unlocked (index groups)
  "Consume groups of (token . sorted-tids) under the caller's index
writer lease. Packed trigram codes borrow one key buffer. The descent
and page splice consume its bytes before processing the next code.
A document has no duplicate tokens. Reusing an old TID
requires VACUUM to have removed it from all postings first. Each batch
can exceed its 64-page target when a posting leaf split and an entry
leaf split with their downlink paths complete during promotion."
  (let ((node (gin-check-meta index))
        (scratch nil)
        (*wal-dirty-page-recycle-pool* *wal-dirty-page-recycle-pool*))
    (loop while groups
          for writer = (make-gin-writer node)
          do (loop for group from 0
                   while (and groups (< (hash-table-count (gin-writer-pages writer)) +gin-writer-page-target+))
                   for (token . tids) = (car groups)
                   do (when (zerop (logand group 63)) (check-for-interrupts))
                      (let* ((key (if (integerp token)
                                      (setf scratch (trigram-gin-token token scratch))
                                      token))
                             (rest (gin-insert-token writer key tids)))
                        (if rest (setf (cdar groups) rest) (pop groups))))
             ;; Keep one writer's worth of retired pages only if a second
             ;; batch is needed. A single posting run can span many batches.
             (when (and groups
                        (or (not *wal-dirty-page-recycle-pool*)
                            (< (array-total-size *wal-dirty-page-recycle-pool*) +gin-writer-page-target+)))
               (setf *wal-dirty-page-recycle-pool*
                     (make-array +gin-writer-page-target+ :fill-pointer 0 :initial-element nil)))
             (gin-publish-pages writer))))

(defun gin-flush-accumulator (index table building-p)
  "Group by token before descending either tree. A build's heap scan is
already in TID order. A batch writer may reuse slots on older pages."
  (let ((groups
          (loop for group being the hash-values of table
                for tids = (cdr group)
                do (setf (cdr group) (if building-p (nreverse tids) (sort tids #'<)))
                collect group)))
    (clrhash table)
    (when groups
      ;; trgm2int keys are nonnegative. Their numeric order equals
      ;; that of the int4 storage bytes needed by the entry tree.
      (setf groups (sort groups (if (trigram-index-p index) #'< #'key<) :key #'car))
      (if building-p
          (with-btree-relation-lock ((pg-index-relfilenode index))
            (gin-insert-groups-unlocked index groups))
          (gin-insert-groups-unlocked index groups)))))

(defun gin-value-tokens (class value)
  "One ordered set for the single-row writer and ANALYZE. The bulk
writer eliminates duplicates as it groups occurrences from either class."
  (ecase class
    (#.+gin-jsonb-opclass+ (jsonb-gin-tokens value))
    (#.+gin-trigram-opclass+ (trigram-gin-tokens value))))

(defun call-with-gin-accumulator (index scan &key building-p)
  "Accumulate one posting per token and TID in bounded memory. Testing
the most recent TID avoids a per-document sort. A flush can split one
large document, so merging with existing postings also removes duplicates.
Sort packed trigram keys before encoding them once per group on flush."
  (let* ((trigram-p (trigram-index-p index))
         (groups (make-hash-table :test (if trigram-p #'eql #'equalp)))
         (capacity (min (effective-query-work-memory-bytes) (* 32 1024 1024)))
         (available capacity))
    (flet ((add (value tid)
             (flet ((emit (key)
                      (let ((group (gethash key groups)))
                        (cond ((not group)
                               (decf available (if trigram-p 96 (+ 96 (align-up (length key) 16))))
                               (setf (gethash key groups) (list key tid)))
                              ((/= tid (second group))
                               (decf available 16)
                               (push tid (cdr group)))))
                      (when (<= available 0)
                        (gin-flush-accumulator index groups building-p)
                        (setf available capacity))))
               (declare (dynamic-extent #'emit))
               (if trigram-p
                   (unless (eq value +null+) (map-trigram-codes value #'emit))
                   (map-jsonb-gin-tokens value #'emit)))))
      (declare (dynamic-extent #'add))
      (funcall scan #'add))
    (gin-flush-accumulator index groups building-p)))

(defun gin-insert-unlocked (index value block offset)
  (let ((tid (btree-tid-key block offset)))
    (gin-insert-groups-unlocked index (loop for token in (gin-value-tokens (pg-index-opclass index) value) collect (list token tid)))))

(defun gin-insert-batch-unlocked (index keys position stride tids)
  (call-with-gin-accumulator
   index
   (lambda (add)
     (loop for (block . offset) in tids
           for i from position by stride
           do (funcall add (svref keys i) (btree-tid-key block offset))))))
