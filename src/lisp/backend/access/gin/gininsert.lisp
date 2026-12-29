;;;; gininsert.lisp -- Immediate insertion into inline lists and posting trees.

(in-package #:pg)

(defun gin-leaf-entry (token tids root)
  "Encode one token. Only an unpromoted leaf item contains TIDs."
  (let* ((size (length token))
         (count (if root +gin-tree-tag+ (length tids)))
         (item (index-key-buffer (+ size 2 (if root 4 (* count +gin-tid-width+))) nil)))
    (setf (aref item 0) size
          (aref item (1+ size)) count)
    (replace item token :start1 1)
    (if root
        (page-set-u32 item (+ size 2) root)
        (loop for tid in tids
              for pos from (+ size 2) by +gin-tid-width+
              do (btree-write-packed-tid item pos tid)))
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

(defun gin-insert-postings (writer root tids)
  (loop while tids
        do (multiple-value-bind (page block path limit) (gin-descend writer root (car tids))
             (multiple-value-bind (left right remaining) (gin-posting-splice page tids limit)
               (gin-finish-split writer block path left right)
               (setf tids remaining)))))

(defun gin-insert-token (writer token tids)
  "Insert a private, sorted list of distinct heap TIDs. Once promoted,
a posting tree keeps its root block even if VACUUM empties all its leaves."
  (multiple-value-bind (page block path) (gin-descend writer +gin-entry-root+ token)
    (multiple-value-bind (slot found) (gin-search-page page token)
      (when found
        (multiple-value-bind (start count end root) (gin-entry-postings page slot)
          (declare (ignore end))
          (when root
            (return-from gin-insert-token (gin-insert-postings writer root tids)))
          (let ((old (loop repeat count for pos from start by +gin-tid-width+
                           collect (gin-read-tid page pos))))
            (setf tids (gin-unique-entries (merge 'list old tids #'<))))))
      (let ((root nil))
        (when (> (length tids) +gin-inline-limit+)
          (setf root (gin-append-page writer (gin-new-page +gin-posting-leaf+)))
          (gin-insert-postings writer root tids)
          (wal-test-pause :gin-posting-promotion))
        (multiple-value-bind (left right) (gin-splice-item page slot (gin-leaf-entry token tids root) found)
          (gin-finish-split writer block path left right))))))

(defun gin-insert-groups-unlocked (index groups)
  "Consume groups of (token . sorted-tids) under the caller's index
writer lease. A document has no duplicate tokens. Reusing an old TID
requires VACUUM to have removed it from all postings first. Bound the
number of private page paths held together, even for large documents."
  (let ((node (gin-check-meta index)))
    (loop while groups
          for writer = (make-gin-writer node)
          do (check-for-interrupts)
             (loop repeat 64 while groups
                   for (token . tids) = (pop groups)
                   do (gin-insert-token writer token tids))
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
      (setf groups (sort groups #'key< :key #'car))
      (if building-p
          (with-btree-relation-lock ((pg-index-relfilenode index))
            (gin-insert-groups-unlocked index groups))
          (gin-insert-groups-unlocked index groups)))))

(defun gin-value-tokens (class value)
  "One ordered set for the single-row writer and ANALYZE. The bulk
writer streams unsorted JSONB through its own duplicate elimination."
  (ecase class
    (#.+gin-jsonb-opclass+ (jsonb-gin-tokens value))
    (#.+gin-trigram-opclass+ (trigram-gin-tokens value))))

(defun call-with-gin-accumulator (index scan &key building-p)
  "Accumulate one posting per token and TID in bounded memory. Testing
the most recent TID avoids a per-document sort. A flush can split one
large document, so merging with existing postings also removes duplicates."
  (let* ((groups (make-hash-table :test #'equalp))
         (capacity (min (effective-query-work-memory-bytes) (* 1024 1024)))
         (available capacity))
    (flet ((add (value tid)
             (flet ((emit (token)
                      (let ((group (gethash token groups)))
                        (cond ((not group)
                               (decf available (+ 96 (align-up (length token) 16)))
                               (setf (gethash token groups) (list token tid)))
                              ((/= tid (second group))
                               (decf available 16)
                               (push tid (cdr group)))))
                      (when (<= available 0)
                        (gin-flush-accumulator index groups building-p)
                        (setf available capacity))))
               (declare (dynamic-extent #'emit))
               (if (trigram-index-p index)
                   (mapc #'emit (trigram-gin-tokens value))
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
