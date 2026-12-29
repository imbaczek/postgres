;;;; ginpage.lisp -- Native GIN page identities and private split batches.

(in-package #:pg)

(defconstant +gin-format+ #x47494e01)
(defconstant +gin-meta+ #x4710)
(defconstant +gin-entry-leaf+ #x4711)
(defconstant +gin-entry-branch+ #x4712)
(defconstant +gin-posting-leaf+ #x4713)
(defconstant +gin-posting-branch+ #x4714)
(defconstant +gin-entry-root+ 1)
(defconstant +gin-tree-tag+ 255)
(defconstant +gin-inline-limit+ (1- +gin-tree-tag+)
  "Use the full one-byte count before dedicating a posting page. Even
with a maximum-width key the tuple remains below one third of a page.")
(defconstant +gin-tid-width+ 6)
(defconstant +gin-posting-right-off+ 28)
(defconstant +gin-posting-start+ 32)
(defconstant +gin-posting-capacity+ (floor (- +blcksz+ +gin-posting-start+) +gin-tid-width+))

(defun gin-new-page (kind)
  (let ((page (wal-init-private-page)))
    (page-set-u16 page +pd-flags-off+ kind)
    (when (= kind +gin-posting-leaf+)
      (setf (page-lower page) +gin-posting-start+))
    page))

(defun gin-page-kind (page)
  (unless page (ereport "XX001" "missing GIN page"))
  (page-u16 page +pd-flags-off+))

(defun gin-init (index)
  "Block zero owns the format and operator class. The entry root stays
at block one, even when a split adds a level. Both trees use the main fork."
  (with-new-index-pages (node index)
    (let ((meta (gin-new-page +gin-meta+)))
      (page-set-u32 meta 24 +gin-format+)
      (page-set-u32 meta 28 (pg-index-opclass index))
      (setf (page-lower meta) 32)
      (buf-write node 0 meta :main :take-ownership))
    (buf-write node +gin-entry-root+ (gin-new-page +gin-entry-leaf+) :main :take-ownership)))

(defun gin-validate-meta (index page)
  (unless (and (= (gin-page-kind page) +gin-meta+)
               (= (page-u32 page 24) +gin-format+)
               (eql (page-u32 page 28) (pg-index-opclass index)))
    (ereport "XX001" "invalid GIN metapage for relation ~d" (pg-index-relfilenode index))))

(defun gin-check-meta (index)
  (let ((node (pg-index-relfilenode index)))
    (with-buf-read-page (page node 0)
      (gin-validate-meta index page))
    node))

(defstruct (gin-writer (:constructor make-gin-writer (node)))
  "One batch under the index writer lease. Keep one owned copy
of each visited page and emit each changed block only once. The WAL batch
installs all split downlinks with their target pages."
  node next-block entry-path posting-path
  (pages (make-hash-table))
  dirty)

(defun gin-read-page (source block &optional scratch)
  "Read into cursor-owned SCRATCH when supplied. A seek can reuse it
after the previous page's last use. A writer caches every visited block
for the batch and retains changed pages until publication."
  (if (integerp source)
      (buf-read-private-page source block :main scratch)
      (let ((pages (gin-writer-pages source)))
        (cdr (or (gethash block pages)
                 (setf (gethash block pages)
                       (cons nil (buf-read (gin-writer-node source) block))))))))

(defun gin-stage-page (writer block page)
  "Keep PAGE in the writer until publication. Mark each block dirty once,
even when subsequent changes replace its staged page."
  (let* ((pages (gin-writer-pages writer))
         (entry (or (gethash block pages) (setf (gethash block pages) (cons nil nil)))))
    (unless (car entry)
      (push block (gin-writer-dirty writer))
      (setf (car entry) t))
    (setf (cdr entry) page)
    block))

(defun gin-append-page (writer page)
  (let ((block (or (gin-writer-next-block writer) (buf-nblocks (gin-writer-node writer)))))
    (setf (gin-writer-next-block writer) (1+ block))
    (gin-stage-page writer block page)))

(defun gin-publish-pages (writer)
  "Finish this batch. Publish changed blocks in allocation order for
transaction-private replacements. The other pages are private copies
of the search paths. Only these may go back to the pool here."
  (let ((node (gin-writer-node writer))
        (pages (gin-writer-pages writer)))
    (when (gin-writer-dirty writer)
      (with-index-page-update (node)
        (dolist (block (nreverse (gin-writer-dirty writer)))
          (buf-write node block (cdr (gethash block pages)) :main :recycle))))
    (when *wal-dirty-page-recycle-pool*
      (loop for entry being the hash-values of pages
            unless (car entry)
              do (wal-recycle-retired-dirty-page (shiftf (cdr entry) nil) t)))))

(declaim (inline gin-read-tid gin-posting-position))

(defun gin-read-tid (bytes start)
  (btree-tid-key (page-u32 bytes start) (page-u16 bytes (+ start 4))))

(defun gin-posting-position (i)
  (+ +gin-posting-start+ (* i +gin-tid-width+)))

(defun gin-posting-count (page)
  (let ((count (page-u16 page 24)))
    (unless (and (= (gin-page-kind page) +gin-posting-leaf+)
                 (<= count +gin-posting-capacity+)
                 (= (page-lower page) (gin-posting-position count)))
      (ereport "XX001" "invalid GIN posting leaf"))
    count))

(defun gin-set-posting-count (page count)
  (setf (page-lower page) (gin-posting-position count))
  (page-set-u16 page 24 count))

(defun gin-item (page slot)
  "Entry and branch tuples begin with a key width and the key bytes.
A branch carries a block number. An entry leaf carries a count and
packed TIDs or a tree tag and a posting root block."
  (multiple-value-bind (start flags size) (page-get-lp page slot)
    (unless (and (= flags +lp-normal+) (<= (page-upper page) start (+ start 2) (+ start size) +blcksz+))
      (ereport "XX001" "invalid GIN line pointer"))
    (let* ((width (aref page start))
           (payload (+ start 1 width))
           (end (+ start size)))
      (unless (and (< payload end)
                   (case (gin-page-kind page)
                     (#.+gin-entry-leaf+
                      (let ((tag (aref page payload)))
                        (and (plusp width)
                             (if (= tag +gin-tree-tag+)
                                 (= end (+ payload 5))
                                 (and (<= tag +gin-inline-limit+)
                                      (= end (+ payload 1 (* tag +gin-tid-width+))))))))
                     (#.+gin-entry-branch+ (= end (+ payload 4)))
                     (#.+gin-posting-branch+ (and (= width +gin-tid-width+) (= end (+ payload 4))))))
        (ereport "XX001" "invalid GIN entry or downlink"))
      (values payload (1+ start) width end))))

(defun gin-entry-postings (page slot)
  "Decode a checked entry leaf. Return the inline start, count and
exclusive end, or only a posting root in the fourth value."
  (multiple-value-bind (payload key width end) (gin-item page slot)
    (declare (ignore key width))
    (let ((tag (aref page payload))
          (start (1+ payload)))
      (if (= tag +gin-tree-tag+)
          (values nil nil nil (page-u32 page start))
          (values start tag end nil)))))

(defun gin-item-key (page slot)
  (multiple-value-bind (payload start width) (gin-item page slot)
    (declare (ignore width))
    (if (= (gin-page-kind page) +gin-posting-branch+)
        (gin-read-tid page start)
        (subseq page start payload))))

(defun gin-search-page (page key)
  "Return the first key at least KEY and whether it is equal."
  (let ((low 1) (high (1+ (page-lp-count page))))
    (loop while (< low high)
          for mid = (ash (+ low high) -1)
          do (multiple-value-bind (payload start width) (gin-item page mid)
               (declare (ignore payload))
               (let ((cmp (if (integerp key)
                              (- key (gin-read-tid page start))
                              (compare-octet-vector-to-span key page start width))))
                 (cond ((zerop cmp) (return-from gin-search-page (values mid t)))
                       ((plusp cmp) (setf low (1+ mid)))
                       (t (setf high mid))))))
    (values low nil)))

(defconstant +gin-max-depth+ 32)

(defun gin-writer-descent-stack (writer posting-p)
  "Reuse the path of parent block and downlink pairs. Promotion descends
a posting tree while the corresponding entry path is still live. The
next descent of the same kind always starts at its root."
  (let ((stack (if posting-p (gin-writer-posting-path writer) (gin-writer-entry-path writer))))
    (cond (stack (setf (fill-pointer stack) 0))
          (t (setf stack (make-array +gin-max-depth+ :fill-pointer 0))
             (if posting-p (setf (gin-writer-posting-path writer) stack)
                 (setf (gin-writer-entry-path writer) stack))))
    stack))

(defun gin-descend (source root key &optional scratch)
  "Return the leaf and its block. A writer also needs a parent stack
and the exclusive upper TID fence, which can be several levels above
the leaf. Entries and posting branches both store inclusive low keys."
  (let ((block root)
        (path nil)
        (upper nil)
        (leaf (if (integerp key) +gin-posting-leaf+ +gin-entry-leaf+))
        (branch (if (integerp key) +gin-posting-branch+ +gin-entry-branch+)))
    (loop repeat +gin-max-depth+
          for page = (gin-read-page source block scratch)
          for kind = (gin-page-kind page)
          do (when (= kind leaf)
               (return-from gin-descend (values page block path upper)))
             (when (integerp source) (setf scratch page))
             (unless (= kind branch) (ereport "XX001" "invalid GIN branch page"))
             (multiple-value-bind (position found) (gin-search-page page key)
               (let ((slot (if found position (1- position))))
                 (when (zerop slot) (ereport "XX001" "missing GIN downlink"))
                 (unless (integerp source)
                   (unless path (setf path (gin-writer-descent-stack source (integerp key))))
                   (vector-push (btree-tid-key block slot) path)
                   (when (and (integerp key) (< slot (page-lp-count page)))
                     (setf upper (gin-item-key page (1+ slot)))))
                 (setf block (page-u32 page (gin-item page slot))))))
    (ereport "XX001" "GIN tree depth exceeded")))
