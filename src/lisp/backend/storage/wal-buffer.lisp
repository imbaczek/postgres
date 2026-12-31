;;;; Staged page ownership, contributors, read visibility and atomic page batches.

(in-package #:pg)

(declaim (ftype function wal-note-page-xid-under-lock))

(defvar *wal-page-cache-extents* nil
  "Active dirty map and its per-relation fork lengths, built under the primary WAL lock.
Only new keys can extend a fork. Removal and owner handoff discard the index.")

(defun wal-index-page-extent (extents key)
  "Record the high block of one active page. Sparse writes can skip blocks."
  (destructuring-bind (node fork block) key
    (let ((entry (assoc fork (gethash node extents))))
      (cond ((null entry) (push (cons fork (1+ block)) (gethash node extents)))
            ((>= block (cdr entry)) (setf (cdr entry) (1+ block)))))))

(defun wal-note-cache-insertion (map key old)
  (when (and (null old) (eq map (car *wal-page-cache-extents*))
             (wal-transaction-buffers-under-lock))
    (wal-index-page-extent (cdr *wal-page-cache-extents*) key)))

(defun wal-active-fork-extent (node fork)
  "Return the active dirty extent or NIL to scan a small or private map.
Keep the disk count independent, as in smgrnblocks. A private page batch can
abort and pending owners can retire, so neither belongs in this index."
  (when (and (>= (hash-table-count *wal-page-cache*) 64)
             (wal-transaction-buffers-under-lock))
    (unless (eq *wal-page-cache* (car *wal-page-cache-extents*))
      (let ((extents (make-hash-table)))
        (maphash (lambda (key reference)
                   (declare (ignore reference))
                   (wal-index-page-extent extents key))
                 *wal-page-cache*)
        (setf *wal-page-cache-extents* (cons *wal-page-cache* extents))))
    (or (cdr (assoc fork (gethash node (cdr *wal-page-cache-extents*)))) 0)))

(defun wal-dirty-install-page (key page &optional recycling-mode (certified-zero-gap 0) redo-source)
  "Publish a complete reference and transfer its ownership without interruption."
  (sb-sys:without-interrupts
    (wal-revoke-clean-token-under-lock)
    (handler-case
        (let* ((reference (wal-dirty-new-reference key page recycling-mode certified-zero-gap redo-source))
               (map (if *wal-page-batch* *wal-page-batch* *wal-page-cache*))
               (old (gethash key map))
               (installed nil))
          (unwind-protect
               (progn
                 (note-wal-page-change key)
                 (wal-note-page-xid-under-lock key)
                 (setf (gethash key map) reference
                       installed t)
                 (wal-note-cache-insertion map key old)
                 (wal-dirty-release-reference old))
            (unless installed (wal-dirty-release-reference reference))))
      (wal-dirty-store-error (condition) (error condition))
      (error (condition) (error 'wal-dirty-store-error :cause condition))))
  (values))

(defun wal-remove-dirty-pages (pages contributors relfilenodes)
  "Retire the selected relations, or the whole map for NIL.
MAPHASH permits removal of its current entry. Retire each reference before
resetting the empty map so later scans of a reused SBCL hash table do not
walk the vacant slots left by a bulk build."
  (when (eq pages (car *wal-page-cache-extents*))
    (setf *wal-page-cache-extents* nil))
  (when (plusp (hash-table-count pages))
    (maphash (lambda (key reference)
               (when (or (null relfilenodes) (member (first key) relfilenodes :test #'eql))
                 (sb-sys:without-interrupts
                   (handler-case
                       (progn
                         (note-wal-page-change key)
                         (remhash key pages)
                         (when (hash-table-p contributors) (remhash key contributors))
                         (wal-dirty-release-reference reference))
                     (error (condition) (error 'wal-dirty-store-error :cause condition))))))
             pages)
    (when (zerop (hash-table-count pages))
      (sb-sys:without-interrupts
        (handler-case (clrhash pages)
          (error (condition) (error 'wal-dirty-store-error :cause condition))))))
  (values))

(defun wal-clean-token-under-lock ()
  "Issue one identity per clean interval for both heap and index reads.
The first dirty install revokes it, even in a batch that later rolls back."
  (when (and *wal-ready* (not *wal-page-batch*) (not (recovery-in-progress-p))
             (zerop (hash-table-count *wal-page-cache*))
             (not *wal-pending-page-publication*) (not *wal-pending-page-publication-tail*))
    (unless (eq *wal-page-cache* (car *wal-clean-read-token*))
      (let ((token (list *wal-page-cache* t)))
        (sb-thread:barrier (:write))
        (setf *wal-clean-read-token* token)))
    *wal-clean-read-token*))

(defun wal-visible-page-reference-under-lock (key)
  (or (and *wal-page-batch* (gethash key *wal-page-batch*))
      (gethash key *wal-page-cache*)
      (wal-pending-page-reference key)))

(defun wal-visible-page-under-lock (relfilenode block fork &optional reuse-retired-page-p)
  "Read the newest private, shared or pending page, falling back to disk.
Caller holds *WAL-LOCK*. The second value is true when the page is shared.
REUSE-RETIRED-PAGE-P allows an owned read of a spilled page to reuse a retired vector."
  (let* ((key (wal-page-key relfilenode block fork))
         (reference (wal-visible-page-reference-under-lock key))
         (buffer *wal-insert-spill-buffer*))
    ;; Lookup and spill validation borrow the key without retaining it.
    (declare (dynamic-extent key))
    (cond
      ((and reference reuse-retired-page-p buffer
            (eq reference (wal-insert-spill-buffer-reference buffer))
            (equal key (wal-dirty-reference-key reference)))
       ;; Publication still reads and validates the spill slot.
       (values (wal-copy-reusable-dirty-page (wal-insert-spill-buffer-page buffer)) nil))
      (reference
       (values (wal-dirty-read-reference key reference reuse-retired-page-p)
               (or (not (wal-dirty-reference-p reference))
                   (not (null (wal-dirty-reference-page reference))))))
      (t
       (let* ((buffers (and reuse-retired-page-p (wal-transaction-buffers-under-lock)))
              (primary (when buffers (wal-transaction-buffers-pages buffers)))
              ;; Only the primary WAL lock may draw from either pool here.
              ;; Preserve local scratch for dirty copies and spill reads until
              ;; the primary pool runs out. Return unused pages to their source.
              (pool (if (and primary (plusp (fill-pointer primary)))
                        primary
                        (and buffers *wal-dirty-page-recycle-pool*)))
              (scratch (wal-take-recycled-dirty-page pool))
              (page (smgr-read-wal-visible relfilenode block fork *wal-storage-incarnation* scratch)))
         (when (and scratch (not (eq page scratch))) (vector-push scratch pool))
         (values page nil))))))

(defun wal-page-write-contributors (xids dirty)
  "Extend the immutable contributor list for the current page write.
Return the same list when it already covers the writer and all required
markers, so a private byte edit can preserve the page's bookkeeping."
  (let ((xid (and *backend* (backend-xid *backend*))))
    (when (and dirty (not (member 1 xids :test #'eql))) (pushnew 0 xids :test #'eql))
    (pushnew 1 xids :test #'eql)
    (unless (and *wal-row-page-write-p* xid (>= xid 3) (>= (logand xid #xffffffff) 3))
      (pushnew 0 xids :test #'eql))
    (when xid (pushnew xid xids :test #'eql))
    xids))

(defun wal-note-page-xid-under-lock (key)
  "Carry contributors from the visible dirty page into the new version.
The zero marker remains sticky for uncertified writes; XIDs are full XIDs."
  (multiple-value-bind (dirty prior)
      (cond ((and *wal-page-batch* (nth-value 1 (gethash key *wal-page-batch*)))
             (values t (gethash key *wal-page-batch-xids*)))
            ((nth-value 1 (gethash key *wal-page-cache*))
             (values t (gethash key *wal-page-cache-xids*)))
            (t (multiple-value-bind (reference present contributors)
                   (wal-pending-page-reference key)
                 (declare (ignore reference))
                 (values present contributors))))
    (setf (gethash key (if *wal-page-batch* *wal-page-batch-xids* *wal-page-cache-xids*))
          (wal-page-write-contributors prior dirty)))
  (values))

(defun wal-merge-page-xids (source destination)
  ;; Union includes marker 0, so a tainted batch stays tainted.
  (when source
    (maphash (lambda (key xids)
               (dolist (xid xids)
                 (pushnew xid (gethash key destination) :test #'eql)))
             source))
  (values))

(defmacro with-wal-page-state-lock (&body body)
  "Use the current page batch, or lock and fail-stop a damaged dirty store."
  `(if *wal-page-batch*
       (progn ,@body)
       (handler-case
           (with-observed-mutex (:wal-page (briefly-wait-for-mutex *wal-lock*))
             (handler-case (progn (wal-check-healthy) ,@body)
               (wal-dirty-store-error (condition)
                 (setf *wal-poisoned* t)
                 (error condition))))
         (wal-dirty-store-error (condition) (wal-fail-stop condition)))))

(defun wal-buffer-read (relfilenode block &optional (fork :main))
  (if (not *wal-ready*)
      (smgr-read relfilenode block fork)
      (with-wal-page-state-lock
        (multiple-value-bind (page shared-p)
            (wal-visible-page-under-lock relfilenode block fork t)
          (if shared-p
              (let ((buffers (and *wal-pending-page-publication* (wal-transaction-buffers-under-lock))))
                ;; Preserve maintenance scratch priority. Queued versions
                ;; can exhaust local pages before their predecessors retire.
                (wal-copy-reusable-dirty-page page (when buffers (wal-transaction-buffers-pages buffers))))
              page)))))

(defun wal-dirty-reference-insert-base-lsn (reference)
  (let ((hint (wal-dirty-reference-redo-source reference)))
    (if (integerp hint) hint 0)))

(defun wal-insert-base-lsn-under-lock (key page)
  "Return the stamped ancestor of a page read and extended in this batch.
Dirty staging clears the stamp, so follow the exact private or shared
version on a later insertion. A queued publication has its own new stamp
in the WAL record only. Discard the hint at that boundary."
  (let ((lsn (page-u64 page +pd-lsn-off+)))
    (if (plusp lsn)
        lsn
        (let ((prior (or (gethash key *wal-page-batch*) (gethash key *wal-page-cache*))))
          (if (wal-dirty-reference-p prior)
              (wal-dirty-reference-insert-base-lsn prior)
              0)))))

(defun wal-buffer-write (relfilenode block page &optional (fork :main) owned-p reusable-p (certified-zero-gap 0) heap-claim)
  (unless *wal-ready*
    (return-from wal-buffer-write (smgr-write relfilenode block page fork)))
  (let* ((key (wal-page-key relfilenode block fork))
         (insert-p (or (eq owned-p :insert-leaf) (eq owned-p :insert-heap)))
         (base (cond ((and insert-p *wal-page-batch* (eq fork :main))
                      (wal-insert-base-lsn-under-lock key page))
                     ((and heap-claim (eq fork :main) *wal-row-page-write-p*) heap-claim)))
         (dirty (wal-prepare-dirty-page page (or owned-p reusable-p))))
    (with-wal-page-state-lock
      (wal-dirty-install-page key dirty
                              (or reusable-p (and (or insert-p (eq owned-p :recycle)) :recycle))
                              certified-zero-gap base)))
  (wal-test-pause :after-page-stage)
  (values))

(defun wal-dirty-cache-handoff-ready-p (pages contributors replacement-pages replacement-contributors)
  "Check map identity and empty replacements before publishing a terminal owner."
  (and (eq *wal-page-cache* pages)
       (eq *wal-page-cache-xids* contributors)
       (hash-table-p replacement-pages) (zerop (hash-table-count replacement-pages))
       (hash-table-p replacement-contributors) (zerop (hash-table-count replacement-contributors))))

(defun wal-install-dirty-cache-replacement-under-lock (pages contributors)
  "Install the prevalidated replacements during the masked publication handoff."
  (wal-revoke-clean-token-under-lock)
  (setf *wal-page-cache-extents* nil
        *wal-page-cache* pages
        *wal-page-cache-xids* contributors
        *wal-pending-btree-split* nil)
  (values))

(defun wal-visible-nblocks-under-lock (relfilenode fork &optional (nblocks (smgr-nblocks relfilenode fork)))
  "Return the block count, including dirty pages, for this exact relation and fork."
  (flet ((count-map (map)
           (when map
             (maphash (lambda (key page)
                        (declare (ignore page))
                        (when (and (eql (first key) relfilenode)
                                   (eq (second key) fork))
                          (setf nblocks (max nblocks (1+ (third key))))))
                      map))))
    (declare (dynamic-extent #'count-map))
    (pg.wal-publication:wal-map-pending-publication-pages #'count-map)
    (let ((active (wal-active-fork-extent relfilenode fork)))
      (if active
          (setf nblocks (max nblocks active))
          (count-map *wal-page-cache*)))
    (count-map *wal-page-batch*))
  nblocks)

(defun wal-buffer-nblocks (relfilenode &optional (fork :main))
  (if (not *wal-ready*)
      (smgr-nblocks relfilenode fork)
      (with-wal-page-state-lock
        (wal-visible-nblocks-under-lock relfilenode fork))))

(defun wal-buffer-has-at-least-nblocks-p (relfilenode minimum fork)
  "Check a lower bound on the visible extent before walking dirty maps."
  (if (not *wal-ready*)
      (>= (smgr-nblocks relfilenode fork) minimum)
      (with-wal-page-state-lock
        (let ((nblocks (smgr-nblocks relfilenode fork)))
          (or (>= nblocks minimum)
              (not (null (wal-visible-page-reference-under-lock
                          (wal-page-key relfilenode (1- minimum) fork))))
              (>= (wal-visible-nblocks-under-lock relfilenode fork nblocks) minimum))))))

(defun wal-buffer-extend (relfilenode page &optional (fork :main) owned-p)
  (if (not *wal-ready*)
      (smgr-extend relfilenode page fork)
      (with-wal-page-state-lock
        (let* ((block (wal-visible-nblocks-under-lock relfilenode fork))
               (key (wal-page-key relfilenode block fork))
               (dirty (wal-prepare-dirty-page page owned-p)))
          (wal-dirty-install-page key dirty)
          (unless *wal-page-batch* (wal-test-pause :after-page-stage))
          block))))

(defmacro with-wal-page-batch (&body body)
  "Stage related page edits privately and publish them together on success.
Only the outer batch runs :ON-PUBLISH, after installing references and before
releasing predecessors, under the WAL lock with interrupts masked. The form
must be non-signalling. Nested callers must stage a complete replacement."
  (let ((publication (when (eq (first body) :on-publish)
                       (prog1 (second body) (setf body (cddr body)))))
        (scratch (gensym "BATCH-SCRATCH-"))
        (pages (gensym "BATCH-PAGES-"))
        (contributors (gensym "BATCH-CONTRIBUTORS-"))
        (published (gensym "BATCH-PUBLISHED-")))
    `(if *wal-page-batch*
         (progn ,@body)
         (handler-case
             (with-observed-mutex (:wal-page *wal-lock*)
               (handler-case
                   (let* ((,scratch *wal-page-batch-scratch*)
                          (,pages (or (car ,scratch) (make-wal-page-map 4)))
                          (,contributors (or (cdr ,scratch) (make-wal-page-map 4))))
                     (wal-check-healthy)
                     (when ,scratch
                       (setf (car ,scratch) nil (cdr ,scratch) nil))
                     (multiple-value-prog1
                         (let ((*wal-page-batch* ,pages)
                               (*wal-page-batch-xids* ,contributors)
                               (*wal-page-batch-split* nil)
                               (,published nil))
                           (unwind-protect
                                (multiple-value-prog1
                                    (progn ,@body)
                                  (sb-sys:without-interrupts
                                    (handler-case
                                        (let ((replaced nil))
                                          ;; Staging retained the prevailing contributors and
                                          ;; added this write's XID under the same WAL lock.
                                          (maphash
                                           (lambda (key reference)
                                             (let ((old (gethash key *wal-page-cache*)))
                                               (when old (push old replaced))
                                               ;; An exceptional exit after this point fences WAL;
                                               ;; keep both old and new handles owned until shutdown.
                                               (setf ,published t
                                                     (gethash key *wal-page-cache*) reference)
                                               (wal-note-cache-insertion *wal-page-cache* key old)
                                               (multiple-value-bind (xids present) (gethash key *wal-page-batch-xids*)
                                                 (when present (setf (gethash key *wal-page-cache-xids*) xids)))))
                                           *wal-page-batch*)
                                          ,@(when publication (list publication))
                                          (clrhash *wal-page-batch*)
                                          (dolist (old replaced) (wal-dirty-release-reference old))
                                          (when *wal-page-batch-split*
                                            (setf *wal-pending-btree-split* t)))
                                      (error (condition)
                                        (setf *wal-poisoned* t)
                                        (error 'wal-dirty-store-error :cause condition)))))
                             (sb-sys:without-interrupts
                               (handler-case
                                   (progn
                                     (unless ,published
                                       (maphash (lambda (key reference)
                                                  (declare (ignore key))
                                                  (wal-dirty-release-reference reference))
                                                *wal-page-batch*))
                                     (wal-dirty-close-empty-store))
                                 (wal-dirty-store-error (condition) (error condition))
                                 (error (condition)
                                   (error 'wal-dirty-store-error :cause condition))))))
                       ;; Reuse only small maps after publication and cleanup succeeded.
                       (when (and ,scratch
                                  (<= (max (hash-table-size ,pages)
                                           (hash-table-size ,contributors))
                                      64))
                         (clrhash ,contributors)
                         (setf (car ,scratch) ,pages (cdr ,scratch) ,contributors))))
                 (wal-dirty-store-error (condition)
                   (setf *wal-poisoned* t)
                   (error condition))))
           (wal-dirty-store-error (condition) (wal-fail-stop condition))))))

(defun wal-mark-btree-split ()
  (when *wal-page-batch*
    (setf *wal-page-batch-split* t))
  (values))

(defun wal-forget-relation (relfilenode)
  (when *wal-ready*
    (with-wal-page-state-lock
      (wal-require-no-pending-page-publication)
      (wal-clear-page-cache (list relfilenode))))
  (values))

(defun wal-discard-relation-pages-under-lock (relfilenodes)
  (when relfilenodes
    (wal-remove-dirty-pages *wal-page-cache* *wal-page-cache-xids* relfilenodes)
    (when *wal-page-batch*
      (wal-remove-dirty-pages *wal-page-batch* *wal-page-batch-xids* relfilenodes)))
  (values))

(defun wal-clear-page-cache (&optional excluded-relfilenodes)
  (wal-remove-dirty-pages *wal-page-cache* *wal-page-cache-xids* excluded-relfilenodes)
  (wal-dirty-close-empty-store)
  (values))

(defun wal-discard-relation-pages (relfilenodes)
  "Forget staged images for unpublished detached relations in RELFILENODES."
  (with-wal-page-state-lock
    (wal-discard-relation-pages-under-lock relfilenodes)
    (wal-dirty-close-empty-store))
  (values))
