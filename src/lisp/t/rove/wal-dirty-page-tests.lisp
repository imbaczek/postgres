;;;; wal-dirty-page-tests.lisp -- Dirty page scratch space, buffers, and batch lifecycle.

(in-package #:pg)

(rove:deftest test-wal-dirty-scratch-shared-and-batch-lifecycle
    (let* ((directory (merge-pathnames
                       (format nil "pg-dirty-store-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*pgdata* directory)
           (*relation-streams* (make-hash-table :test #'equal))
           (*query-temp-directory* directory)
           (*wal-temp-cleanup-domain* nil)
           (*query-temp-file-limit-bytes* 0)
           (*wal-dirty-resident-limit-pages* 0)
           (*wal-dirty-store* nil)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*wal-ready* t) (*wal-poisoned* nil)
           (*backend* (make-backend :xid 44))
           (*wal-row-page-write-p* t)
           (page (page-init (make-page))))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (smgr-create 7310)
             (setf (aref page 100) 1)
             (wal-buffer-write 7310 0 page)
             (rove:ok (= 0 (wal-dirty-store-resident *wal-dirty-store*)))
             (rove:ok (= 1 (wal-dirty-store-disk-refs *wal-dirty-store*)))
             (rove:ok (= 1 (aref (wal-buffer-read 7310 0) 100)))
             (rove:ok (equal '(44 1) (gethash (wal-page-key 7310 0) *wal-page-cache-xids*)))
             (rove:ok (handler-case
                          (with-wal-page-batch
                            (setf (aref page 100) 2)
                            (wal-buffer-write 7310 0 page)
                            (wal-buffer-write 7310 1 page)
                            (error "discard batch"))
                        (error (condition) (search "discard batch" (princ-to-string condition)))))
             (rove:ok (= 1 (aref (wal-buffer-read 7310 0) 100)))
             (rove:ok (= 1 (wal-dirty-store-disk-refs *wal-dirty-store*)))
             (setf (backend-xid *backend*) 55)
             (with-wal-page-batch
               (wal-buffer-write 7310 0 page)
               (wal-buffer-write 7310 1 page))
             (rove:ok (= 2 (aref (wal-buffer-read 7310 0) 100)))
             (rove:ok (= 2 (wal-buffer-nblocks 7310)))
             (rove:ok (equal '(44 55) (sort (remove-if (lambda (xid) (< xid 3))
                                                       (copy-list (gethash (wal-page-key 7310 0)
                                                                           *wal-page-cache-xids*))) #'<)))
             (let ((next (wal-dirty-store-next-slot *wal-dirty-store*)))
               (dotimes (i 5) (wal-buffer-write 7310 0 page))
               (rove:ok (<= (wal-dirty-store-next-slot *wal-dirty-store*) (1+ next))))
             (clear-wal-test-page-cache)
             (rove:ok (null *wal-dirty-store*))
             (rove:ok (null (uiop:directory-files directory))))
        (clear-wal-test-page-cache)
        (smgr-close-all)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest leaf-insert-base-follows-dirty-version
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (dolist (limit '(0 8))
         (let* ((*wal-dirty-resident-limit-pages* limit)
                (*query-temp-directory* *pgdata*)
                (*wal-temp-cleanup-domain* nil)
                (*wal-dirty-store* nil)
                (*wal-page-cache* (make-wal-page-map 4))
                (*wal-page-cache-xids* (make-wal-page-map 4))
                (*btree-split-generations* (make-hash-table))
                (*wal-end-lsn* 2048)
                (*wal-ready* t) (*wal-poisoned* nil)
                (*backend* (make-backend :xid 44))
                (node 7311)
                (key (wal-page-key node 1))
                (first (encode-index-key '(10) '(:int4)))
                (leaf (btree-page-build (list (list first 1 1)) nil)))
           (labels ((insert-item (n &optional (page (buf-read node 1)))
                      (btree-try-plain-insert node 1 page (encode-index-key (list n) '(:int4)) n 1))
                    (base ()
                      (wal-dirty-reference-leaf-base-lsn (wal-visible-page-reference-under-lock key))))
             (unwind-protect
                  (progn
                    (wal-stamp-page leaf 1234 node 1)
                    (with-wal-page-batch
                      (rove:ok (insert-item 20 leaf))
                      (rove:ok (= 1234 (base)))
                      (rove:ok (insert-item 15))
                      (rove:ok (= 1234 (base))))
                    (let ((route (make-btree-insert-route :rightmost-leaf 1
                                                          :last-key (encode-index-key '(20) '(:int4))))
                          (keys (vector (encode-index-key '(21) '(:int4))
                                        (encode-index-key '(22) '(:int4)))))
                      (rove:ok (= 2 (btree-append-rightmost-run node route keys 0 1 '((21 . 1) (22 . 1))))))
                    (let ((saved (gethash key *wal-page-cache*)))
                      (rove:ok (eq (zerop limit) (null (wal-dirty-reference-page saved))))
                      (rove:ok
                       (eq :discarded
                           (catch 'discard
                             (with-wal-page-batch
                               (rove:ok (insert-item 25))
                               (rove:ok (= 1234 (base)))
                               (buf-write node 1 (btree-page-build (list (list first 2 1)) nil) :main :recycle)
                               (rove:ok (zerop (base)))
                               (rove:ok (insert-item 30))
                               (rove:ok (zerop (base)))
                               (throw 'discard :discarded)))))
                      (rove:ok (eq saved (gethash key *wal-page-cache*))))
                    ;; During handoff the unstamped queued page is readable, but
                    ;; its future on-disk stamp is unknown to the next batch.
                    (let* ((*wal-pending-page-publication*
                             (%make-wal-page-publication
                              :pages *wal-page-cache* :contributors *wal-page-cache-xids*
                              :state :pending :incarnation *wal-storage-incarnation*
                              :timeline *wal-insert-timeline* :terminal-end 2000))
                           (*wal-pending-page-publication-tail* *wal-pending-page-publication*)
                           (*wal-page-cache* (make-wal-page-map 4))
                           (*wal-page-cache-xids* (make-wal-page-map 4)))
                      (catch 'discard
                        (with-wal-page-batch
                          (rove:ok (= 1234 (base)))
                          (rove:ok (insert-item 25))
                          (rove:ok (zerop (base)))
                          (throw 'discard nil))))
                    (with-wal-page-batch
                      (rove:ok (= 5 (page-lp-count (buf-read node 1))))
                      (rove:ok (insert-item 25))
                      (rove:ok (= 1234 (base)))
                      (buf-write node 1 (buf-read node 1) :main :take-ownership))
                    (rove:ok (zerop (wal-dirty-reference-leaf-base-lsn (gethash key *wal-page-cache*)))))
               (clear-wal-test-page-cache))))))))

(rove:deftest test-wal-dirty-scratch-seeded-batch-model
    ;; Fixed LCG seed makes every failed batch and overwritten slot reproducible.
    (let* ((directory (merge-pathnames
                       (format nil "pg-dirty-model-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*pgdata* directory)
           (*query-temp-directory* directory)
           (*wal-temp-cleanup-domain* nil)
           (*query-temp-file-limit-bytes* 0)
           (*wal-dirty-resident-limit-pages* 0)
           (*wal-dirty-store* nil)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*wal-ready* t) (*wal-poisoned* nil)
           (*backend* (make-backend :xid 44))
           (*wal-row-page-write-p* t)
           (model (make-array 12 :initial-element nil))
           (contributors (make-array 12 :initial-element nil))
           (seed 1299709)
           (rolled-back 0))
      (ensure-directories-exist directory)
      (unwind-protect
           (labels ((draw (bound)
                      (setf seed (mod (+ (* seed 1664525) 1013904223) 4294967296))
                      (mod (ash seed -8) bound))
                    (page-with (value)
                      (let ((page (page-init (make-page))))
                        (setf (aref page 100) value)
                        page)))
             (dotimes (batch 300)
               (let ((updates nil)
                     (abort-p (zerop (draw 4)))
                     (xid (+ 44 batch)))
                 (setf (backend-xid *backend*) xid)
                 (dotimes (i (1+ (draw 5)))
                   (push (cons (draw 12) (draw 256)) updates))
                 (setf updates (nreverse updates))
                 (catch 'rollback
                   (with-wal-page-batch
                     (dolist (update updates)
                       (wal-buffer-write 7310 (car update) (page-with (cdr update))))
                     (when abort-p (throw 'rollback nil))))
                 (if abort-p
                     (incf rolled-back)
                     (dolist (update updates)
                       (setf (aref model (car update)) (cdr update))
                       (pushnew xid (aref contributors (car update)))))
                 (dotimes (key 12)
                   (multiple-value-bind (reference present)
                       (gethash (wal-page-key 7310 key) *wal-page-cache*)
                     (declare (ignore reference))
                     (rove:ok (eql present (not (null (aref model key)))))
                     (when present
                       (rove:ok (= (aref model key) (aref (wal-buffer-read 7310 key) 100)))
                       (rove:ok (equal (cons 1 (reverse (aref contributors key)))
                                       (sort (copy-list (gethash (wal-page-key 7310 key)
                                                                 *wal-page-cache-xids*)) #'<))))))))
             (rove:ok (> rolled-back 0))
             (rove:ok (= 0 (wal-dirty-store-resident *wal-dirty-store*)))
             (rove:ok (= (hash-table-count *wal-page-cache*) (wal-dirty-store-disk-refs *wal-dirty-store*)))
             ;; At most 12 shared and five private references coexist.
             (rove:ok (<= (wal-dirty-store-next-slot *wal-dirty-store*) 17))
             (clear-wal-test-page-cache)
             (rove:ok (null *wal-dirty-store*))
             (rove:ok (null (uiop:directory-files directory))))
        (clear-wal-test-page-cache)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest wal-insert-spill-buffer-keeps-only-the-current-owned-page
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*query-temp-directory* *pgdata*)
              (*wal-temp-cleanup-domain* nil)
              (*query-temp-file-limit-bytes* 0)
              (*wal-dirty-resident-limit-pages* 0)
              (*wal-dirty-page-recycle-pool* (make-array 2 :fill-pointer 0))
              (*wal-dirty-store* nil)
              (*wal-page-cache* (make-hash-table :test #'equal))
              (*wal-page-cache-xids* (make-hash-table :test #'equal))
              (*wal-ready* t)
              (*wal-poisoned* nil)
              (*backend* (make-backend :xid 44))
              (*wal-row-page-write-p* t)
              (node 7311)
              (*wal-insert-spill-buffer* (make-wal-insert-spill-buffer :relfilenode node))
              (key (wal-page-key node 0))
              (original (symbol-function 'wal-dirty-fill-spilled-page))
              (reads 0)
              (page (page-init)))
         (unwind-protect
              (progn
                (setf (symbol-function 'wal-dirty-fill-spilled-page)
                      (lambda (key reference destination start)
                        (incf reads)
                        (funcall original key reference destination start))
                      (aref page 100) 17)
                (wal-buffer-write node 0 page :main :recycle)
                (let ((owned (wal-buffer-read node 0)))
                  (rove:ok (equalp owned page))
                  (rove:ok (not (eq owned page)))
                  (setf (aref owned 100) 29)
                  (rove:ok (= (aref (wal-buffer-read node 0) 100) 17))
                  (rove:ok (zerop reads))
                  ;; Publication reads the validated spill image even with a hit.
                  (with-wal-page-state-lock
                    (map-wal-primary-page-key-chunks
                     (list key)
                     (lambda (keys bytes)
                       (let ((payload (wal-encode-primary-page-images keys bytes nil 0)))
                         (rove:ok (equalp (subseq payload 16 (+ 16 +blcksz+)) page))))))
                  (rove:ok (= reads 1))
                  (wal-buffer-write node 1 owned :main :recycle)
                  (let ((reused (wal-buffer-read node 1)))
                    (rove:ok (eq reused page))
                    (rove:ok (= (aref reused 100) 29))
                    (setf (aref reused 100) 53)
                    (rove:ok (= (aref (wal-buffer-read node 1) 100) 29))
                    (rove:ok (= reads 1))
                    (rove:ok (= (aref (wal-buffer-read node 0) 100) 17))
                    (rove:ok (= reads 2))
                    (let ((*wal-insert-spill-buffer* nil))
                      (wal-buffer-write node 1 reused :main :recycle))
                    (rove:ok (= (aref (wal-buffer-read node 1) 100) 53))
                    (rove:ok (= reads 3)))))
           (setf (symbol-function 'wal-dirty-fill-spilled-page) original)
           (clear-wal-test-page-cache))))))

(rove:deftest spilled-wal-reads-reuse-only-the-callers-private-page
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*query-temp-directory* *pgdata*)
              (*wal-temp-cleanup-domain* nil)
              (*query-temp-file-limit-bytes* 0)
              (*wal-dirty-resident-limit-pages* 0)
              (*wal-dirty-store* nil)
              (*wal-page-cache* (make-hash-table :test #'equal))
              (*wal-page-cache-xids* (make-hash-table :test #'equal))
              (*wal-ready* t)
              (*wal-poisoned* nil)
              (*wal-insert-spill-buffer* nil)
              (*backend* (make-backend :xid 44))
              (node 7311)
              (scratch (make-page))
              (other (make-page))
              (handle (make-buf-page-handle)))
         (unwind-protect
              (progn
                (loop for value in '(17 29) for block from 0
                      do (let ((page (page-init)))
                           (setf (aref page 100) value)
                           (wal-buffer-write node block page :main :recycle)))
                (with-buf-read-page (page node 0 :main scratch handle)
                  (rove:ok (eq page scratch))
                  (rove:ok (null (buf-page-handle-clean-key handle)))
                  (with-buf-read-page (nested node 1 :main other)
                    (rove:ok (eq nested other))
                    (rove:ok (= (aref nested 100) 29)))
                  (rove:ok (= (aref page 100) 17)))
                (with-buf-read-page (page node 1 :main scratch handle)
                  (rove:ok (eq page scratch))
                  (rove:ok (= (aref page 100) 29)))
                (let ((reference (gethash (wal-page-key node 1) *wal-page-cache*)))
                  (setf (wal-dirty-reference-checksum reference)
                        (logxor 1 (wal-dirty-reference-checksum reference)))
                  (rove:ok (rove:signals
                            (with-buf-read-page (page node 1 :main scratch handle) page)
                            'wal-dirty-store-error)))
                (rove:ok (null (buf-page-handle-page handle))))
           (clear-wal-test-page-cache))))))

(rove:deftest equality-workspace-admits-clean-index-root
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*smgr-clean-limit-pages* 2)
             (*backend* (make-backend :xid 44))
             (*wal-ready* nil)
             (*wal-control-metadata* nil)
             (*wal-dirty-store* (make-wal-dirty-store))
             (*btree-equality-probe-pages* (cons nil nil))
             (node 7312))
         (unwind-protect
              (progn
                (btree-init node)
                (call-with-btree-equal-tid-probe
                 node (lambda (probe)
                        (rove:ok (null (funcall probe (encode-index-key '(1) '(:int4))
                                                (constantly t))))))
                (rove:ok (gethash (smgr-clean-tag node :main 1) *smgr-clean-pages*)))
           (smgr-close-all))))))

(defun call-with-two-leaf-index (function)
  (call-with-wal-scan-test-files
   nil 0
   (lambda ()
     (let* ((*relation-streams* (make-hash-table :test #'equal))
            (*smgr-clean-limit-pages* 4)
            (*buf-borrowed-pages* (make-hash-table :test #'eq))
            (*buf-borrow-limit-pages* 3)
            (*btree-equality-probe-pages* nil)
            (*wal-ready* nil)
            (*wal-control-metadata* nil)
            (*backend* (make-backend :xid 44))
            (node 7315)
            (left (encode-index-key '(10) '(:int4)))
            (right (encode-index-key '(20) '(:int4)))
            (meta (page-init)))
       (unwind-protect
            (progn
              (smgr-create node)
              (set-btree-page-type meta +btree-page-meta+)
              (page-set-u32 meta 24 +btree-meta-magic+)
              (page-set-u16 meta 28 1)
              (page-set-u32 meta 30 1)
              (loop for page in (list meta
                                      (btree-page-build (list (cons (empty-key) 2) (cons right 3)) t)
                                      (btree-page-build (list (list left 10 1) (list left 10 2)) nil)
                                      (btree-page-build (list (list right 20 1)) nil))
                    for block from 0 do (smgr-write node block page))
              (funcall function node left right))
         (smgr-close-all))))))

(rove:deftest recursive-equality-probe-retains-both-clean-leaves
    (call-with-two-leaf-index
     (lambda (node left right)
       (let ((visited nil))
         (call-with-btree-equal-tid-probe
          node
          (lambda (probe)
            (flet ((record-tid (block offset)
                     (push (list block offset (hash-table-count *buf-borrowed-pages*)) visited)
                     nil))
              (funcall probe left
                       (lambda (block offset)
                         (record-tid block offset)
                         (when (= offset 1) (funcall probe right #'record-tid))
                         nil)))))
         ;; Root stays pinned, the nested probe adds one leaf and releases
         ;; it before the outer predicate resumes on the original leaf.
         (rove:ok (equal (nreverse visited) '((10 1 2) (20 1 3) (10 2 2))))
         (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))))))

(rove:deftest range-leaf-reuse-excludes-live-cursors
    (call-with-two-leaf-index
     (lambda (node left right)
       (declare (ignore left right))
       (let ((*session-index-leaf-scratch* (list nil))
             (*iterator-index-scan-domain-p* t)
             (*select-index-scans* nil)
             (*sql-open-iterators* (make-sql-iterator-registry))
             (table (make-pg-class :oid 42 :name "ranges" :relfilenode 123))
             (path (make-select-scan-path
                    :kind :index-scan
                    :index (make-pg-index :oid 51 :table-oid 42 :relfilenode node :columns '(1)))))
         (flet ((start (backward-p)
                  (multiple-value-bind (iterator state)
                      (make-select-index-tid-iterator table path (make-select-index-range :backward-p backward-p))
                    (setf (select-index-tid-state-key-reader state) #'identity)
                    (rove:ok (equalp (if backward-p #(20 1) #(10 1)) (sql-iterator-next iterator)))
                    (values iterator (car (select-index-scan-leaf-scratch (select-index-tid-state-scan state)))))))
           (call-with-select-index-lease-domain
            (list node)
            (lambda ()
              (multiple-value-bind (first page) (start t)
                (close-sql-iterator first)
                (rove:ok (eq page (car *session-index-leaf-scratch*)))
                (multiple-value-bind (outer reused) (start nil)
                  (rove:ok (eq page reused))
                  (rove:ok (null (car *session-index-leaf-scratch*)))
                  (multiple-value-bind (inner other) (start t)
                    (rove:ok (not (eq reused other)))
                    (close-sql-iterator inner))
                  (rove:ok (equalp #(10 2) (sql-iterator-next outer)))
                  (rove:ok (equalp #(20 1) (sql-iterator-next outer)))
                  (rove:ok (null (sql-iterator-next outer)))
                  (rove:ok (eq page (car *session-index-leaf-scratch*)))
                  (close-sql-iterator outer)
                  (rove:ok (null *select-index-scans*)))))))))))

(rove:deftest closed-index-probe-discards-unread-tids
    (call-with-two-leaf-index
     (lambda (node left right)
       (let ((*iterator-index-scan-domain-p* t)
             (*select-index-scans* nil)
             (*sql-open-iterators* (make-sql-iterator-registry))
             (table (make-pg-class :oid 42 :name "rescan" :relfilenode 123))
             (path (make-select-scan-path
                    :kind :index-scan
                    :index (make-pg-index :oid 51 :table-oid 42 :relfilenode node :columns '(1)))))
         (call-with-select-index-lease-domain
          (list node)
          (lambda ()
            (multiple-value-bind (initial state) (make-select-index-tid-iterator table path left)
              (setf (select-index-tid-state-key-reader state) #'identity)
              (let ((reopen (make-index-probe-reopener initial state *current-snapshot*
                                                       *select-toast-demand* (constantly nil))))
                (rove:ok (equalp #(10 1) (sql-iterator-next initial)))
                (close-sql-iterator initial)
                (let ((early (funcall reopen left)))
                  (rove:ok (equalp #(10 1) (sql-iterator-next early)))
                  (let* ((scan (select-index-tid-state-scan state))
                         (cursor (select-index-scan-cursor scan)))
                    (close-sql-iterator early)
                    (rove:ok (null *select-index-scans*))
                    (rove:ok (eq scan (select-index-tid-state-spare-scan state)))
                    (rove:ok (null (select-index-scan-lease scan)))
                    (with-slots (key block stack tids lease) cursor
                      (rove:ok (not (or key block stack tids lease))))
                    (let ((next (funcall reopen right)))
                      (rove:ok (equalp #(20 1) (sql-iterator-next next)))
                      (rove:ok (eq scan (select-index-tid-state-scan state)))
                      (rove:ok (eq cursor (select-index-scan-cursor scan)))
                      (close-sql-iterator early)
                      (rove:ok (null (sql-iterator-next next)))
                      (rove:ok (null *select-index-scans*))
                      (close-sql-iterator next))
                    (let ((again (funcall reopen left)))
                      (rove:ok (equalp #(10 1) (sql-iterator-next again)))
                      (rove:ok (equalp #(10 2) (sql-iterator-next again)))
                      (rove:ok (null (sql-iterator-next again)))
                      (close-sql-iterator again))))))))))))

(rove:deftest equality-rescan-follows-read-lease
    (call-with-two-leaf-index
     (lambda (node left right)
       (let ((pending nil))
         (call-with-btree-relation-read-lease
          node
          (lambda (lease)
            (rove:ok (rove:signals (open-btree-equal-rescan (1+ node) left lease) 'simple-error))
            (rove:ok (null (btree-read-lease-rescan lease)))
            (flet ((probe (key) (open-btree-equal-rescan node key lease)))
              (rove:ok (equal (btree-cursor-next-tid (probe left)) '(10 . 1)))
              (rove:ok (eq :seen (btree-read-lease-rescan lease)))
              (let* ((cursor (probe left))
                     (cache (btree-read-lease-rescan lease)))
                (rove:ok (equal (btree-cursor-next-tid cursor) '(10 . 1)))
                (rove:ok (eql 2 (btree-rescan-plain-branch-count cache)))
                (rove:ok (null (btree-rescan-leaf cache)))
                (rove:ok (equal (btree-cursor-next-tid (probe left)) '(10 . 1)))
                (rove:ok (eql 2 (btree-rescan-block cache)))
                (rove:ok (equal (btree-cursor-next-tid (probe right)) '(20 . 1)))
                (rove:ok (eql 2 (btree-rescan-block cache)))
                (rove:ok (equal (btree-cursor-next-tid (probe right)) '(20 . 1)))
                (rove:ok (eql 3 (btree-rescan-block cache)))
                (rove:ok (gethash (smgr-clean-tag node :main 3) *smgr-clean-pages*))
                (rove:ok (equal (btree-cursor-next-tid cursor) '(10 . 2)))
                (setf pending (probe left))
                (rove:ok (equal (btree-cursor-next-tid pending) '(10 . 1)))
                (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))))))
         (rove:ok (rove:signals (btree-cursor-next-tid pending) 'simple-error))
         (with-btree-relation-lock (node)
           (smgr-write node 2 (btree-page-build (list (list left 30 1)) nil)))
         (call-with-btree-relation-read-lease
          node
          (lambda (lease)
            (dotimes (i 3)
              (rove:ok (equal (btree-cursor-next-tid (open-btree-equal-rescan node left lease))
                              '(30 . 1))))))))))

(rove:deftest multilevel-equality-pins-follow-the-lease
    (call-with-two-leaf-index
     (lambda (node left right)
       ;; Make the existing root an intermediate branch and add a leaf
       ;; mapping to the same pin slot as the first leaf.
       (let ((collision (+ 2 +btree-rescan-leaf-pins+))
             (last-key (encode-index-key '(40) '(:int4)))
             (meta (page-init))
             (*smgr-clean-limit-pages* 8))
         (set-btree-page-type meta +btree-page-meta+)
         (page-set-u32 meta 24 +btree-meta-magic+)
         (page-set-u16 meta 28 2)
         (page-set-u32 meta 30 4)
         (smgr-write node 4 (btree-page-build (list (cons (empty-key) 1)) t))
         (smgr-write node collision (btree-page-build (list (list last-key 40 1)) nil))
         (smgr-write node 1 (btree-page-build (list (cons (empty-key) 2)
                                                    (cons right 3)
                                                    (cons last-key collision)) t))
         (smgr-write node 0 meta)
         (dolist (*buf-borrow-limit-pages* '(0 2 8))
           (let ((pending nil))
             (catch 'stop-probing
               (call-with-btree-relation-read-lease
                node
                (lambda (lease)
                  (flet ((probe (key) (open-btree-equal-rescan node key lease)))
                    (rove:ok (equal (btree-cursor-next-tid (probe left)) '(10 . 1)))
                    (setf pending (probe left))
                    (rove:ok (equal (btree-cursor-next-tid pending) '(10 . 1)))
                    (dotimes (i 3)
                      (rove:ok (equal (btree-cursor-next-tid (probe right)) '(20 . 1)))
                      (rove:ok (equal (btree-cursor-next-tid (probe last-key)) '(40 . 1))))
                    (when (= *buf-borrow-limit-pages* 8)
                      ;; Warm prediction on a shared leaf before switching to a
                      ;; conflicting unpinned one. Never overwrite the shared page.
                      (dotimes (i 3)
                        (rove:ok (equal (btree-cursor-next-tid (probe left)) '(10 . 1))))
                      (rove:ok (eq (btree-rescan-leaf (btree-read-lease-rescan lease))
                                   (buf-page-handle-page (svref (btree-read-lease-pins lease) 2))))
                      ;; A repeated miss beyond the last separator can still
                      ;; use the private leaf predictor on a conflicting slot.
                      (dotimes (i 2)
                        (rove:ok (null (btree-cursor-next-tid (probe (encode-index-key '(41) '(:int4)))))))
                      (rove:ok (eql collision (btree-rescan-block (btree-read-lease-rescan lease))))
                      (rove:ok (equal (btree-cursor-next-tid (probe left)) '(10 . 1)))
                      (rove:ok (eql 2 (btree-rescan-pin-block (svref (btree-read-lease-pins lease) 2)))))
                    (rove:ok (= (min 3 (floor *buf-borrow-limit-pages* 2))
                                (hash-table-count *buf-borrowed-pages*)))
                    (rove:ok (equal (btree-cursor-next-tid pending) '(10 . 2)))
                    (throw 'stop-probing nil)))))
             (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))
             (rove:ok (rove:signals (btree-cursor-next-tid pending) 'simple-error))))
         (with-btree-relation-lock (node)
           (smgr-write node 2 (btree-page-build (list (list left 30 1)) nil)))
         (call-with-btree-relation-read-lease
          node
          (lambda (lease)
            (dotimes (i 3)
              (rove:ok (equal (btree-cursor-next-tid (open-btree-equal-rescan node left lease))
                              '(30 . 1))))))))))

(rove:deftest session-branches-follow-newer-pages
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*smgr-clean-limit-pages* 8)
              (*buf-borrowed-pages* (make-hash-table :test #'eq))
              (*backend* (make-backend :xid 44))
              (*wal-ready* nil)
              (*wal-end-lsn* 20)
              (*wal-poisoned* nil)
              (*wal-control-metadata* nil)
              (*wal-page-cache* (make-hash-table :test #'equal))
              (*wal-page-cache-xids* (make-hash-table :test #'equal))
              (*wal-clean-read-token* nil)
              (*wal-pending-page-publication* nil)
              (*wal-pending-page-publication-tail* nil)
              (*session-index-branches* :cold)
              (node 7315)
              (key (encode-index-key '(42) '(:int4)))
              (pages (make-hash-table :test #'equal)))
         (labels ((branch (child) (btree-page-build (list (cons key child)) t))
                  (lookup ()
                    (call-with-btree-relation-read-lease
                     node (lambda (lease)
                            (btree-cursor-next-tid (open-btree-equal-rescan node key lease)))))
                  (warm ()
                    (rove:ok (equal (lookup) '(11 . 1)))
                    (rove:ok (equal (lookup) '(11 . 1)))
                    (rove:ok (btree-branch-cache-p *session-index-branches*))))
           (unwind-protect
                (progn
                  (btree-init node)
                  (smgr-write node 1 (btree-page-build (list (list key 11 1)) nil))
                  (smgr-write node 2 (btree-page-build (list (list key 22 2)) nil))
                  (smgr-write node 3 (branch 1))
                  (smgr-write node 4 (branch 3))
                  (btree-write-meta node 2 4)
                  (setf *wal-ready* t
                        (gethash (wal-page-key node 3) pages) (branch 2))
                  (let ((*backend* (make-backend :xid 45 :explicit t)))
                    (rove:ok (equal (lookup) '(11 . 1)))
                    (rove:ok (equal (lookup) '(11 . 1)))
                    (rove:ok (not (btree-branch-cache-p *session-index-branches*))))
                  (warm)
                  (let ((cache *session-index-branches*)
                        (*statement-resource-usage* (make-statement-resource-usage)))
                    (rove:ok (find-if #'identity (btree-branch-cache-branches cache)))
                    (rove:ok (equal (lookup) '(11 . 1)))
                    (rove:ok (eq cache *session-index-branches*))
                    (rove:ok (>= (statement-resource-usage-clean-cache-hits *statement-resource-usage*) 3))
                    (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))
                    (let ((*wal-page-cache* pages))
                      (rove:ok (equal (lookup) '(22 . 2))))
                    (warm)
                    (sb-thread:with-mutex (*wal-lock*)
                      (let ((*wal-page-batch* pages))
                        (rove:ok (equal (lookup) '(22 . 2)))))
                    (warm)
                    (let* ((*wal-pending-page-publication*
                             (%make-wal-page-publication
                              :pages pages :contributors (make-hash-table :test #'equal)
                              :state :pending :incarnation *wal-storage-incarnation*
                              :timeline *wal-insert-timeline* :terminal-end 10))
                           (*wal-pending-page-publication-tail* *wal-pending-page-publication*))
                      (rove:ok (equal (lookup) '(22 . 2)))))
                  (warm)
                  (smgr-write node 3 (branch 2))
                  (rove:ok (equal (lookup) '(22 . 2)))
                  (smgr-write node 3 (branch 1))
                  (warm)
                  (with-btree-relation-lock (node)
                    (wal-buffer-write node 3 (branch 2)))
                  (rove:ok (null *wal-clean-read-token*))
                  (rove:ok (equal (lookup) '(22 . 2))))
             (smgr-close-all)))))))

(rove:deftest equality-root-borrow-respects-newer-pages
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*smgr-clean-limit-pages* 4)
              (*buf-borrowed-pages* (make-hash-table :test #'eq))
              (*buf-borrow-limit-pages* 1)
              (*backend* (make-backend :xid 44))
              (*wal-ready* nil)
              (*wal-end-lsn* 20)
              (*wal-poisoned* nil)
              (*wal-control-metadata* nil)
              (*wal-page-cache* (make-hash-table :test #'equal))
              (*wal-pending-page-publication* nil)
              (*wal-pending-page-publication-tail* nil)
              (node 7314)
              (key (encode-index-key '(42) '(:int4)))
              (pages (make-hash-table :test #'equal)))
         (flet ((lookup ()
                  (btree-cursor-next-tid (open-btree-equal-cursor-unlocked node key))))
           (unwind-protect
                (progn
                  (btree-init node)
                  (smgr-write node 1 (btree-page-build (list (list key 11 1)) nil))
                  (setf *wal-ready* t
                        (gethash (wal-page-key node 1) pages)
                        (btree-page-build (list (list key 22 2)) nil))
                  (with-btree-relation-lock (node)
                    (rove:ok (equal (lookup) '(11 . 1)))
                    ;; The first read warmed both pages. No second acquisition
                    ;; should be needed to start a cursor or a callback probe.
                    (let ((acquire (symbol-function 'buf-acquire-read-page))
                          (*statement-resource-usage* (make-statement-resource-usage)))
                      (unwind-protect
                           (progn
                             (setf (symbol-function 'buf-acquire-read-page)
                                   (lambda (&rest args)
                                     (declare (ignore args))
                                     (error "redundant root acquisition")))
                             (rove:ok (equal (lookup) '(11 . 1)))
                             (rove:ok (= 2 (statement-resource-usage-clean-cache-hits
                                            *statement-resource-usage*)))
                             (rove:ok
                              (eq :pinned
                                  (catch 'stop-probe
                                    (call-with-btree-equal-tid-probe-unlocked
                                     node (lambda (probe)
                                            (declare (ignore probe))
                                            (when (= 1 (hash-table-count *buf-borrowed-pages*))
                                              (throw 'stop-probe :pinned)))))))
                             (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))
                             (let ((*buf-borrow-limit-pages* 0))
                               (rove:ok (equal (lookup) '(11 . 1)))))
                        (setf (symbol-function 'buf-acquire-read-page) acquire)))
                    (let ((*wal-page-cache* pages))
                      (rove:ok (equal (lookup) '(22 . 2))))
                    (sb-thread:with-mutex (*wal-lock*)
                      (let ((*wal-page-batch* pages))
                        (rove:ok (equal (lookup) '(22 . 2)))))
                    (let* ((*wal-pending-page-publication*
                             (%make-wal-page-publication
                              :pages pages :contributors (make-hash-table :test #'equal)
                              :state :pending :incarnation *wal-storage-incarnation*
                              :timeline *wal-insert-timeline* :terminal-end 10))
                           (*wal-pending-page-publication-tail* *wal-pending-page-publication*))
                      (rove:ok (equal (lookup) '(22 . 2))))
                    (rove:ok (equal (lookup) '(11 . 1)))
                    (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))))
             (smgr-close-all)))))))

(rove:deftest cached-index-root-follows-storage-and-wal-visibility
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*smgr-clean-limit-pages* 4)
              (*backend* (make-backend :xid 44))
              (*wal-ready* nil)
              (*wal-poisoned* nil)
              (*wal-control-metadata* nil)
              (*wal-page-cache* (make-hash-table :test #'equal))
              (*wal-end-lsn* 20)
              (*wal-pending-page-publication* nil)
              (*wal-pending-page-publication-tail* nil)
              (node 7313)
              (key (wal-page-key node 0)))
         (labels ((cached () (multiple-value-list (buf-cached-index-meta node #'btree-decode-meta)))
                  (read-meta () (multiple-value-list (btree-read-meta node)))
                  (fails (state message)
                    (handler-case (progn (read-meta) nil)
                      (pg-error (c)
                        (and (string= state (pg-error-sqlstate c))
                             (search message (pg-error-message c)))))))
           (unwind-protect
                (progn
                  (btree-init node)
                  (setf *wal-ready* t)
                  (rove:ok (equal (read-meta) '(0 1)))
                  (rove:ok (null (first (cached))))
                  (with-buf-read-page (root node 1) (rove:ok root))
                  (rove:ok (equal (cached) '(0 1)))
                  (let ((*statement-resource-usage* (make-statement-resource-usage))
                        (extent (symbol-function 'buf-has-at-least-nblocks-p)))
                    (unwind-protect
                         (progn
                           (setf (symbol-function 'buf-has-at-least-nblocks-p)
                                 (lambda (&rest args)
                                   (declare (ignore args))
                                   (error "unexpected extent check for a resident index root")))
                           (rove:ok (equal (read-meta) '(0 1))))
                      (setf (symbol-function 'buf-has-at-least-nblocks-p) extent))
                    (rove:ok (= 1 (statement-resource-usage-clean-cache-hits
                                   *statement-resource-usage*))))
                  (let ((*wal-control-metadata* '(:page-checksum-version 1)))
                    (rove:ok (fails "XX001" "unstamped page")))
                  (unwind-protect
                       (progn
                         (transaction-replace-relation node)
                         (rove:ok (fails "XX001" "index storage is incomplete")))
                    (discard-transaction-replacements *backend* node))
                  (rove:ok (null (backend-relation-replacements *backend*)))
                  (let* ((new (smgr-read node 0))
                         (pages (make-hash-table :test #'equal)))
                    (page-set-u16 new 28 1)
                    (page-set-u32 new 30 2)
                    (setf (gethash key pages) new)
                    (let ((*wal-page-cache* pages))
                      (rove:ok (equal (read-meta) '(1 2))))
                    (sb-thread:with-mutex (*wal-lock*)
                      (let ((*wal-page-batch* pages))
                        (rove:ok (equal (read-meta) '(1 2)))))
                    (let* ((*wal-pending-page-publication*
                             (%make-wal-page-publication
                              :pages pages :contributors (make-hash-table :test #'equal)
                              :state :pending :incarnation *wal-storage-incarnation*
                              :timeline *wal-insert-timeline* :terminal-end 10))
                           (*wal-pending-page-publication-tail* *wal-pending-page-publication*))
                      (rove:ok (equal (read-meta) '(1 2))))
                    (let ((*smgr-deferred-page-owner*
                            (make-smgr-deferred-page-owner
                             :node node :streams *relation-streams* :pgdata *pgdata*
                             :incarnation *wal-storage-incarnation*)))
                      (setf (gethash 0 (smgr-deferred-page-owner-images *smgr-deferred-page-owner*)) new)
                      (rove:ok (equal (read-meta) '(1 2))))
                    (rove:ok (equal (cached) '(0 1)))
                    (let ((*wal-storage-incarnation* (gensym)))
                      (rove:ok (null (first (cached)))))
                    (read-meta)
                    (with-buf-read-page (root node 1) (rove:ok root))
                    (rove:ok (equal (cached) '(0 1)))
                    (smgr-write node 2 (page-init))
                    (smgr-write node 0 new)
                    (rove:ok (equal (read-meta) '(1 2)))
                    (with-buf-read-page (root node 2) (rove:ok root))
                    (rove:ok (equal (cached) '(1 2)))
                    (page-set-u32 new 24 0)
                    (smgr-write node 0 new)
                    (rove:ok (fails "XX000" "index meta page is corrupt"))
                    (page-set-u32 new 24 +btree-meta-magic+)
                    (smgr-write node 0 new)
                    (rove:ok (equal (read-meta) '(1 2)))
                    (rove:ok (equal (cached) '(1 2))))
                  (smgr-reset-fork node :main)
                  (rove:ok (fails "XX001" "index storage is incomplete")))
             (smgr-close-all)
             (btree-forget node)))))))

(rove:deftest reentrant-equality-probe-keeps-the-outer-spilled-leaf
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*query-temp-directory* *pgdata*)
              (*wal-temp-cleanup-domain* nil)
              (*query-temp-file-limit-bytes* 0)
              (*wal-dirty-resident-limit-pages* 0)
              (*wal-dirty-store* nil)
              (*wal-page-cache* (make-hash-table :test #'equal))
              (*wal-page-cache-xids* (make-hash-table :test #'equal))
              (*relation-streams* (make-hash-table :test #'equal))
              (*wal-control-metadata* nil)
              (*wal-ready* t)
              (*wal-poisoned* nil)
              (*wal-insert-spill-buffer* nil)
              (*backend* (make-backend :xid 44))
              (*btree-equality-probe-pages* (cons nil nil))
              (node 7311)
              (left (encode-index-key '(10) '(:int4)))
              (right (encode-index-key '(20) '(:int4)))
              (meta (page-init))
              (fill-page (symbol-function 'wal-dirty-fill-spilled-page))
              (branches nil)
              (outer nil)
              (nested nil))
         (unwind-protect
              (progn
                (smgr-create node)
                (set-btree-page-type meta +btree-page-meta+)
                (page-set-u32 meta 24 +btree-meta-magic+)
                (page-set-u16 meta 28 3)
                (page-set-u32 meta 30 1)
                (loop for page in (list meta
                                        (btree-page-build (list (cons (empty-key) 4)) t)
                                        (btree-page-build (list (list left 10 1) (list left 10 2)) nil)
                                        (btree-page-build (list (list right 20 1)) nil)
                                        (btree-page-build (list (cons (empty-key) 5) (cons right 6)) t)
                                        (btree-page-build (list (cons (empty-key) 2)) t)
                                        (btree-page-build (list (cons (empty-key) 3)) t))
                      for block from 0
                      do (wal-buffer-write node block page :main :recycle))
                (setf (symbol-function 'wal-dirty-fill-spilled-page)
                      (lambda (key reference destination start)
                        (when (and (eql node (first key)) (<= 4 (third key) 6))
                          (push (cons (third key) destination) branches))
                        (funcall fill-page key reference destination start)))
                (call-with-btree-equal-tid-probe
                 node
                 (lambda (probe)
                   (flet ((record-nested (block offset)
                            (push (cons block offset) nested)
                            nil))
                     (let ((hint
                             (nth-value 1
                                        (funcall probe left
                                                 (lambda (block offset)
                                                   (push (cons block offset) outer)
                                                   (when (= offset 1)
                                                     ;; The right separator selects both children.
                                                     (rove:ok (null (nth-value 1 (funcall probe right #'record-nested)))))
                                                   nil)))))
                       (rove:ok (eql hint 2))))))
                (rove:ok (equal (mapcar #'car (reverse branches)) '(4 5 4 5 6)))
                (rove:ok (= 1 (length (remove-duplicates branches :key #'cdr :test #'eq))))
                (rove:ok (equal (nreverse outer) '((10 . 1) (10 . 2))))
                (rove:ok (equal nested '((20 . 1))))
                (rove:ok (and (car *btree-equality-probe-pages*)
                              (cdr *btree-equality-probe-pages*))))
           (setf (symbol-function 'wal-dirty-fill-spilled-page) fill-page)
           (clear-wal-test-page-cache)
           (smgr-close-all))))))

(rove:deftest spilled-wal-cache-tracks-the-exact-current-reference
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*query-temp-directory* *pgdata*)
              (*wal-temp-cleanup-domain* nil)
              (*query-temp-file-limit-bytes* 0)
              (*wal-dirty-resident-limit-pages* 0)
              (*wal-dirty-store* nil)
              (*wal-page-cache* (make-hash-table :test #'equal))
              (*wal-page-cache-xids* (make-hash-table :test #'equal))
              (*relation-streams* (make-hash-table :test #'equal))
              (*wal-control-metadata* nil)
              (*wal-ready* t)
              (*wal-poisoned* nil)
              (*wal-insert-spill-buffer* nil)
              (*backend* (make-backend :xid 44))
              (node 8311)
              (clean-node 8312)
              (cache (make-buf-spill-read-cache))
              (fill (symbol-function 'wal-dirty-fill-spilled-page))
              (reads 0))
         (flet ((make-test-page (value)
                  (let ((page (page-init)))
                    (setf (aref page 100) value)
                    page))
                (verify (relfilenode expected count)
                  (with-buf-read-page (page relfilenode 0 :main cache)
                    (rove:ok (eq page (buf-spill-read-cache-page cache)))
                    (rove:ok (= (aref page 100) expected)))
                  (rove:ok (= reads count))))
           (unwind-protect
                (progn
                  (setf (symbol-function 'wal-dirty-fill-spilled-page)
                        (lambda (key reference destination start)
                          (when (eq destination (buf-spill-read-cache-page cache))
                            (incf reads))
                          (funcall fill key reference destination start)))
                  (smgr-create clean-node)
                  (smgr-write clean-node 0 (make-test-page 41))
                  (wal-buffer-write node 0 (make-test-page 17) :main :recycle)
                  (verify node 17 1)
                  (verify node 17 1)
                  (wal-buffer-write node 0 (make-test-page 29) :main :recycle)
                  (verify node 29 2)
                  (verify clean-node 41 2)
                  (verify node 29 3)
                  (let ((wrong-key (wal-page-key node 1)))
                    (unwind-protect
                         (progn
                           (setf (gethash wrong-key *wal-page-cache*)
                                 (gethash (wal-page-key node 0) *wal-page-cache*))
                           (rove:ok (rove:signals
                                     (with-buf-read-page (page node 1 :main cache) page)
                                     'wal-dirty-store-error)))
                      (remhash wrong-key *wal-page-cache*)))
                  (rove:ok (null (buf-spill-read-cache-reference cache))))
             (setf (symbol-function 'wal-dirty-fill-spilled-page) fill)
             (clear-wal-test-page-cache)
             (smgr-close-all)))))))

(rove:deftest test-wal-dirty-scratch-resident-budget
    (let* ((directory (merge-pathnames
                       (format nil "pg-dirty-budget-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*wal-temp-cleanup-domain* nil)
           (*wal-dirty-resident-limit-pages* 2)
           (*wal-dirty-store* nil)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*wal-ready* t) (*wal-poisoned* nil))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (with-wal-page-batch
               (dotimes (block 6)
                 (let ((page (page-init (make-page))))
                   (setf (aref page 100) block)
                   (wal-buffer-write 7310 block page))))
             (rove:ok (= 2 (wal-dirty-store-resident *wal-dirty-store*)))
             (rove:ok (= 4 (wal-dirty-store-disk-refs *wal-dirty-store*)))
             (dotimes (block 6)
               (let ((page (wal-buffer-read 7310 block)))
                 (rove:ok (= block (aref page 100)))
                 (setf (aref page 100) 255)
                 (rove:ok (= block (aref (wal-buffer-read 7310 block) 100))))
               (with-wal-page-state-lock
                 (rove:ok (eql (< block 2)
                               (nth-value 1 (wal-visible-page-under-lock 7310 block :main))))))
             (let* ((*wal-dirty-page-recycle-pool* (make-array 1 :fill-pointer 0))
                    (retired (make-page)))
               (vector-push retired *wal-dirty-page-recycle-pool*)
               (with-buf-read-page (read-only-page 7310 2)
                 (let ((owned (wal-buffer-read 7310 2)))
                   (rove:ok (eq owned retired))
                   (rove:ok (not (eq read-only-page owned)))
                   (rove:ok (= 2 (aref owned 100)))
                   (setf (aref owned 100) 255)
                   (rove:ok (= 2 (aref read-only-page 100)))))
               (rove:ok (= 2 (aref (wal-buffer-read 7310 2) 100))))
             (let ((*wal-page-batch-scratch* (cons nil nil)))
               (multiple-value-bind (pages contributors)
                   (with-wal-page-batch
                     (wal-buffer-write 7310 2 (wal-buffer-read 7310 2))
                     (values *wal-page-batch* *wal-page-batch-xids*))
                 (rove:ok (zerop (hash-table-count pages)))
                 (rove:ok (zerop (hash-table-count contributors)))
                 (catch 'abort-batch
                   (with-wal-page-batch
                     (rove:ok (eq pages *wal-page-batch*))
                     (rove:ok (eq contributors *wal-page-batch-xids*))
                     (let ((page (wal-buffer-read 7310 2)))
                       (setf (aref page 100) 255)
                       (wal-buffer-write 7310 2 page))
                     (throw 'abort-batch nil)))
                 (rove:ok (equal *wal-page-batch-scratch* (cons nil nil)))
                 (rove:ok (= 2 (aref (wal-buffer-read 7310 2) 100)))))
             (rove:ok (= 2 (wal-dirty-store-resident *wal-dirty-store*)))
             (clear-wal-test-page-cache)
             (rove:ok (null *wal-dirty-store*))
             (rove:ok (null (uiop:directory-files directory))))
        (clear-wal-test-page-cache)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest dirty-wal-reserves-room-for-visibility-page-replacement
    (call-with-page-publication-test
     (lambda ()
       (dotimes (block 16)
         (wal-buffer-write 7310 block (page-init (make-page))))
       (rove:ok (= 14 (wal-dirty-store-resident *wal-dirty-store*)))
       (rove:ok (= 2 (wal-dirty-store-disk-refs *wal-dirty-store*)))
       (dotimes (block 4)
         (visibilitymap-mark-visible 7310 block t)
         (rove:ok (= 15 (wal-dirty-store-resident *wal-dirty-store*)))
         (rove:ok (= 2 (wal-dirty-store-disk-refs *wal-dirty-store*))))
       (dotimes (block 4)
         (rove:ok (= 3 (visibilitymap-status 7310 block)))))
     :resident-limit 16))

(rove:deftest transaction-page-pool-bounds-retired-and-spilled-pages
    (call-with-page-publication-test
     (lambda ()
       (let* ((pool (wal-transaction-buffers-pages (make-wal-transaction-buffers)))
              (*wal-dirty-page-recycle-pool* pool))
         (dotimes (block 1020)
           (wal-buffer-write 7310 block (page-init) :main :recycle))
         ;; Fill the four reserved slots, then spill one private page.
         (dotimes (block 5)
           (wal-buffer-write 7310 block (page-init) :visibility :recycle))
         (rove:ok (= 1024 (wal-dirty-store-resident *wal-dirty-store*)))
         (rove:ok (= 1 (wal-dirty-store-disk-refs *wal-dirty-store*) (length pool)))
         (sb-thread:with-mutex (*wal-lock*) (wal-clear-page-cache))
         (rove:ok (= 1024 (length pool) (array-total-size pool)))))
     :resident-limit *wal-dirty-resident-limit-pages*))

(rove:deftest transaction-page-event-pool-respects-byte-and-entry-limits
    (dolist (size (list +blcksz+ (1+ (* 16 +blcksz+))))
      (let* ((pool (cons 0 nil))
             (events (loop repeat 65 collect
                                     (make-array size :element-type '(unsigned-byte 8))))
             (expected (if (= size +blcksz+) 64 63)))
        (wal-recycle-page-events pool events :transaction-p t)
        (rove:ok (= (car pool) (* expected size)))
        (rove:ok (equal (cdr pool) (subseq (reverse events) 0 expected)))
        (rove:ok (eq (car (last events)) (wal-take-recycled-page-event pool size)))
        (rove:ok (= (car pool) (* (1- expected) size))))))

(rove:deftest maintenance-page-event-pool-evicts-old-buffers
    (let* ((pool (cons 0 nil))
           (old (make-array (* 2 1024 1024) :element-type '(unsigned-byte 8)))
           (kept (make-array (* 1024 1024) :element-type '(unsigned-byte 8)))
           (new (make-array (* 3 1024 1024) :element-type '(unsigned-byte 8))))
      (wal-recycle-page-events pool (list old kept new))
      (rove:ok (= (car pool) (* 4 1024 1024)))
      (rove:ok (null (wal-take-recycled-page-event pool (length old))))
      (rove:ok (eq new (wal-take-recycled-page-event pool (length new))))
      (rove:ok (null (wal-take-recycled-page-event pool (length new))))
      (rove:ok (eq kept (wal-take-recycled-page-event pool (length kept))))
      (rove:ok (equal pool '(0))))
  (let* ((pool (cons 0 nil))
         (events (loop repeat 9 collect
                                (make-array +blcksz+ :element-type '(unsigned-byte 8)))))
    (wal-recycle-page-events pool events)
    (rove:ok (= (car pool) (* 8 +blcksz+)))
    (rove:ok (not (member (first events) (cdr pool))))
    (rove:ok (eq (car (last events)) (wal-take-recycled-page-event pool +blcksz+)))))

(rove:deftest test-buffer-read-reuses-handle-after-error
    (let ((*wal-dirty-resident-limit-pages* 8)
          (*wal-dirty-store* nil)
          (*wal-page-cache* (make-hash-table :test #'equal))
          (*wal-page-cache-xids* (make-hash-table :test #'equal))
          (*wal-ready* t)
          (*wal-poisoned* nil)
          (*buf-borrowed-pages* (make-hash-table :test #'eq))
          (handle (make-buf-page-handle))
          (page (page-init (make-page))))
      (unwind-protect
           (progn
             (setf (aref page 100) 7)
             (wal-buffer-write 7310 0 page)
             (rove:ok (handler-case
                          (with-buf-read-page (borrowed 7310 0 :main nil handle)
                            (when borrowed (error "interrupt test borrow")))
                        (simple-error (error)
                          (equal (simple-condition-format-control error) "interrupt test borrow"))))
             (rove:ok (null (buf-page-handle-page handle)))
             (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))
             (with-buf-read-page (borrowed 7310 0 :main nil handle)
               (rove:ok (= (aref borrowed 100) 7))
               (rove:ok (handler-case
                            (with-buf-read-page (nested 7310 0 :main nil handle)
                              (declare (ignore nested))
                              nil)
                          (error () t)))
               (rove:ok (eq borrowed (buf-page-handle-page handle)))
               (rove:ok (eql 1 (gethash borrowed *buf-borrowed-pages*))))
             (rove:ok (zerop (hash-table-count *buf-borrowed-pages*))))
        (buf-release-page handle)
        (clear-wal-test-page-cache))))

(rove:deftest test-buffer-borrow-retired-version
    (let ((*wal-dirty-resident-limit-pages* 8)
          (*wal-dirty-store* nil)
          (*wal-page-cache* (make-hash-table :test #'equal))
          (*wal-page-cache-xids* (make-hash-table :test #'equal))
          (*wal-ready* t)
          (*wal-poisoned* nil)
          (*buf-borrowed-pages* (make-hash-table :test #'eq))
          (*buf-borrow-limit-pages* 1)
          (old (make-buf-page-handle))
          (new (make-buf-page-handle))
          (node 7310)
          (page (page-init (make-page))))
      (unwind-protect
           (progn
             (setf (aref page 100) 1)
             (wal-buffer-write node 0 page)
             (let ((resident (wal-dirty-reference-page
                              (gethash (wal-page-key node 0) *wal-page-cache*))))
               (rove:ok (not (eq page resident)) "legacy writes retain the caller's vector")
               (rove:ok (eq resident (buf-acquire-read-page old node 0)))
               (rove:ok (eq resident (buf-acquire-read-page new node 0)))
               (buf-release-page new)
               (setf (aref page 100) 2)
               (buf-write node 0 page :main :take-ownership)
               (rove:ok (eq page (wal-dirty-reference-page
                                  (gethash (wal-page-key node 0) *wal-page-cache*))))
               (rove:ok (= 2 (aref (buf-acquire-read-page new node 0) 100)))
               (rove:ok (null (buf-page-handle-borrow-registry new)))
               (rove:ok (= 1 (aref resident 100)))
               (buf-release-page new)
               (clear-wal-test-page-cache)
               (rove:ok (null *wal-dirty-store*))
               (rove:ok (= 1 (hash-table-count *buf-borrowed-pages*)))
               (let ((iterator (make-sql-iterator (lambda () nil)
                                                  (lambda () (error "close interrupted"))
                                                  (lambda () (buf-release-page old)))))
                 (rove:ok (handler-case (progn (close-sql-iterator iterator) nil)
                            (error () t))))
               (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))))
        (buf-release-page old)
        (buf-release-page new)
        (clear-wal-test-page-cache))))

(rove:deftest visibilitymap-workspace-preserves-borrowed-version
    (let ((*wal-dirty-resident-limit-pages* 8)
          (*wal-dirty-store* nil)
          (*wal-page-cache* (make-hash-table :test #'equal))
          (*wal-page-cache-xids* (make-hash-table :test #'equal))
          (*wal-ready* t)
          (*wal-poisoned* nil)
          (*buf-borrowed-pages* (make-hash-table :test #'eq))
          (*buf-borrow-limit-pages* 2)
          (old (make-buf-page-handle))
          (node 7312)
          (workspace (make-page)))
      (unwind-protect
           (progn
             (buf-write node 0 (page-init (make-page)) :visibility :take-ownership)
             (visibilitymap-set-status node 0 1 workspace)
             (let ((prior (buf-acquire-read-page old node 0 :visibility)))
               (visibilitymap-set-status node 1 3 workspace)
               (setf (aref workspace +size-of-page-header+) 0)
               (rove:ok (= 1 (aref prior +size-of-page-header+)))
               (rove:ok (= 1 (visibilitymap-status node 0)))
               (rove:ok (= 3 (visibilitymap-status node 1)))))
        (buf-release-page old)
        (clear-wal-test-page-cache))))

(rove:deftest test-buffer-borrow-suspended-seq-scan
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-dirty-store* nil)
              (*wal-page-cache* (make-hash-table :test #'equal))
              (*wal-page-cache-xids* (make-hash-table :test #'equal))
              (*wal-ready* t)
              (*wal-poisoned* nil)
              (*buf-borrowed-pages* (make-hash-table :test #'eq))
              (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
              (columns (vector (make-pg-column :name "s" :type :varchar :typmod -1 :attnum 1)))
              (table (make-pg-class :oid 42 :name "borrow-test" :relfilenode 123 :columns columns))
              (relations (list (list :table table)))
              (plan '(:seq-scan 0 42))
              (old (page-init (make-page)))
              (new (page-init (make-page))))
         (smgr-create 123)
         (unwind-protect
              (progn
                (dolist (value '("first" "second"))
                  (page-add-item old (form-heap-tuple (vector value) columns +frozen-xid+ 0 0 0 0)))
                (page-add-item new (form-heap-tuple #("new") columns +frozen-xid+ 0 0 0 0))
                (buf-write 123 0 old :main :take-ownership)
                (let ((scan (make-select-scan-iterator plan relations)))
                  (unwind-protect
                       (progn
                         (rove:ok (equal "first" (aref (sql-iterator-next scan) 0)))
                         (rove:ok (= 1 (gethash old *buf-borrowed-pages*)))
                         (buf-write 123 0 new :main :take-ownership)
                         (let ((later (make-select-scan-iterator plan relations)))
                           (unwind-protect
                                (rove:ok (equal "new" (aref (sql-iterator-next later) 0)))
                             (close-sql-iterator later)))
                         (rove:ok (equal "second" (aref (sql-iterator-next scan) 0))))
                    (close-sql-iterator scan)))
                (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))
                (let ((scan (make-select-scan-iterator plan relations)))
                  (rove:ok
                   (handler-case
                       (unwind-protect
                            (progn
                              (sql-iterator-next scan)
                              (rove:ok (= 1 (gethash new *buf-borrowed-pages*)))
                              (sb-thread:interrupt-thread
                               sb-thread:*current-thread*
                               (lambda () (ereport "57014" "cancel suspended scan")))
                              nil)
                         (close-sql-iterator scan))
                     (pg-error (condition)
                       (string= "57014" (pg-error-sqlstate condition))))))
                (rove:ok (zerop (hash-table-count *buf-borrowed-pages*))))
           (clear-wal-test-page-cache)
           (smgr-close-all))))))

(rove:deftest test-suspended-seq-scan-retains-terminal-status-cache
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-ready* nil)
              (*wal-control-metadata* nil)
              (*next-xid* 10)
              (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1))
              (columns (vector (make-pg-column :name "n" :type :int4 :attnum 1)))
              (table (make-pg-class :oid 42 :name "scan-cache-test" :relfilenode 123 :columns columns))
              (relations (list (list :table table)))
              (plan '(:seq-scan 0 42))
              (read-status (symbol-function 'clog-get))
              (reads nil))
         (unwind-protect
              (progn
                (smgr-create 123)
                (dotimes (block 2)
                  (let ((page (page-init (make-page))))
                    (page-add-item page (form-heap-tuple (vector block) columns 6 0 0 0 0))
                    (smgr-write 123 block page)))
                (setf (symbol-function 'clog-get)
                      (lambda (xid)
                        (push xid reads)
                        +clog-committed+))
                (let ((scan (make-select-scan-iterator plan relations)))
                  (unwind-protect
                       (progn
                         (multiple-value-bind (row present-p) (sql-iterator-next scan)
                           (rove:ok (and present-p (eql (aref row 0) 0))))
                         (let ((*current-snapshot*
                                 (make-snapshot-struct :xmin 3 :xmax 10 :xip '(6) :curcid 1)))
                           (multiple-value-bind (row present-p) (sql-iterator-next scan)
                             (rove:ok (and present-p (eql (aref row 0) 1)))))
                         (rove:ok (not (nth-value 1 (sql-iterator-next scan))))
                         (rove:ok (equal reads '(6))))
                    (close-sql-iterator scan))))
           (setf (symbol-function 'clog-get) read-status)
           (smgr-close-all))))))

(rove:deftest count-heap-pages-respects-snapshot
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-ready* nil)
              (*wal-control-metadata* nil)
              (*next-xid* 10)
              (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 10 :xip '(6) :curcid 1))
              (columns (vector (make-pg-column :name "n" :type :int4 :attnum 1)))
              (table (make-pg-class :oid 42 :name "t" :relfilenode 123 :columns columns))
              (relations (list (list :table table))))
         (flet ((scan (instrumented)
                  (let* ((*query-plan-instrumentation-p* instrumented)
                         (input (make-count-input-iterator '(:seq-scan 0 42) relations)))
                    (unwind-protect
                         (loop for (row present) = (multiple-value-list (sql-iterator-next input))
                               while present collect row)
                      (close-sql-iterator input)))))
           (unwind-protect
                (progn
                  (smgr-create 123)
                  (loop for visible in '(2 0 1) for block from 0
                        for page = (page-init (make-page))
                        do (page-add-item page (form-heap-tuple #(99) columns 6 0 0 0 0))
                           (dotimes (i visible)
                             (page-add-item page (form-heap-tuple (vector i) columns +frozen-xid+ 0 0 0 0)))
                           (smgr-write 123 block page))
                  (rove:ok (equal (scan nil) '(2 1)))
                  (rove:ok (equalp (scan t) '(#(0) #(1) #(0)))))
             (smgr-close-all)))))))

(rove:deftest analyze-streams-large-heaps-with-owned-samples
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*smgr-clean-limit-pages* 2)
              (*wal-ready* nil)
              (*wal-control-metadata* nil)
              (*next-xid* 10)
              (read-status (symbol-function 'clog-get))
              (reads nil)
              (node 7315)
              (columns (vector (make-pg-column :name "v" :type :int4 :attnum 1)))
              (table (make-pg-class :relfilenode node :columns columns))
              (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1)))
         (unwind-protect
              (progn
                (smgr-create node)
                (dotimes (block 4)
                  (let ((page (page-init (make-page))))
                    (page-add-item page (form-heap-tuple (vector block) columns 6 0 0 0 0))
                    ;; Sharing the first row's xmin cannot make a rolled-back
                    ;; insertion, deleted tuple or future insertion visible.
                    (let ((invalid (form-heap-tuple #(90) columns 6 0 0 0 0)))
                      (page-set-u16 invalid +heap-tuple-infomask-off+
                                    (logior +heap-xmin-invalid+ (page-u16 invalid +heap-tuple-infomask-off+)))
                      (page-add-item page invalid))
                    (page-add-item page (form-heap-tuple #(91) columns 6 6 0 0 0))
                    (page-add-item page (form-heap-tuple #(92) columns 10 0 0 0 0))
                    (smgr-write node block page)))
                (with-buf-read-page (warm node 0)
                  (rove:ok warm))
                (setf (symbol-function 'clog-get)
                      (lambda (xid)
                        (push xid reads)
                        +clog-committed+))
                (multiple-value-bind (rows sample bytes blocks order)
                    (analyze-sample-visible-rows table node snapshot)
                  (declare (ignore bytes))
                  (rove:ok (= rows blocks 4))
                  (rove:ok (equalp order #(0 1 2 3)))
                  (rove:ok (equal '(0 1 2 3)
                                  (loop for tuple across sample
                                        collect (analyze-physical-column-value table tuple 0 snapshot)))
                           "samples survive reuse of the scan buffer"))
                (rove:ok (equal reads '(6)) "one terminal status read across all four pages")
                (rove:ok (= 1 (hash-table-count *smgr-clean-pages*)))
                (rove:ok (gethash (smgr-clean-tag node :main 0) *smgr-clean-pages*)
                         "the scan keeps the existing demand page"))
           (setf (symbol-function 'clog-get) read-status)
           (smgr-close-all))))))

(cl-spec:defproperty clean-tags-preserve-relation-and-fork
    ((node (range integer 0 1073741823)) (block (range integer 0 4294967295)))
  (:about smgr-clean-tag)
  (:trials (:normal 100))
  (let* ((*smgr-clean-limit-pages* 5)
         (*smgr-clean-pages* (make-hash-table :test #'equal))
         (*smgr-clean-slots* (make-array 5 :initial-element nil))
         (*smgr-clean-next-slot* 0)
         (tags (list (smgr-clean-tag node :main block)
                     (smgr-clean-tag node :main (logxor block 1))
                     (smgr-clean-tag node :visibility block)
                     (smgr-clean-tag (logxor node 1) :main block)
                     (smgr-clean-tag (+ node (ash 1 30)) :main block))))
    (loop for tag in tags for slot from 0
          do (smgr-store-clean-page-locked tag slot (make-page)))
    (and (= 5 (hash-table-count *smgr-clean-pages*))
         (progn
           (smgr-invalidate-clean-relation-locked node :main)
           (and (= 3 (hash-table-count *smgr-clean-pages*))
                (eql 2 (gethash (third tags) *smgr-clean-pages*))))
         (progn
           (smgr-invalidate-clean-relation-locked node)
           (and (= 2 (hash-table-count *smgr-clean-pages*))
                (eql 3 (gethash (fourth tags) *smgr-clean-pages*))
                (eql 4 (gethash (fifth tags) *smgr-clean-pages*))
                (every #'null (subseq *smgr-clean-slots* 0 3))))
         (progn
           (smgr-invalidate-clean-relation-locked (+ node (ash 1 30)) :main)
           (and (= 1 (hash-table-count *smgr-clean-pages*))
                (null (aref *smgr-clean-slots* 4))
                (eql 3 (gethash (fourth tags) *smgr-clean-pages*)))))))

(rove:deftest clean-tag-identity-contract
    (unit-check-property 'clean-tags-preserve-relation-and-fork)
  (rove:ok (typep (smgr-clean-tag #x3fffffff :main #xffffffff) 'fixnum))
  (rove:ok (not (equal (smgr-clean-tag 0 :main 0)
                       (smgr-clean-tag 0 :main #x100000000)))))

(rove:deftest clean-cache-reserves-space-for-demand-reads
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-ready* nil)
              (*wal-control-metadata* nil)
              (node 7314)
              (input (page-init (make-page)))
              (scan-limit (smgr-bulk-page-limit))
              (limit (smgr-written-page-limit))
              (scratch (make-sequential-scan-page (1+ scan-limit))))
         (unwind-protect
              (progn
                (smgr-create node)
                (dotimes (block (1+ limit))
                  (smgr-write node block input))
                (rove:ok (null (make-sequential-scan-page scan-limit)))
                (rove:ok scratch)
                (rove:ok (smgr-clean-room-p scan-limit *wal-storage-incarnation*))
                (rove:ok (not (smgr-clean-room-p (1+ scan-limit) *wal-storage-incarnation*)))
                (flet ((warm (start end)
                         (loop for block from start below end
                               do (with-buf-read-page (page node block)
                                    (unless page (error "missing fixture block ~D" block)))))
                       (admit (block)
                         (smgr-admit-written-clean-page
                          (wal-page-key node block) (make-page) input 0 *wal-storage-incarnation*)))
                  (warm 0 (1- scan-limit))
                  (rove:ok (admit (1- scan-limit)))
                  (rove:ok (not (admit scan-limit)))
                  (warm scan-limit (1- limit)))
                (rove:ok (smgr-clean-room-p 1 *wal-storage-incarnation*))
                (let* ((key (wal-page-key node (1- limit) :main))
                       (leaf (set-btree-page-type (page-init (make-page)) +btree-page-leaf+))
                       (image (concatenate '(vector (unsigned-byte 8)) #(0 0 0) leaf)))
                  (smgr-write node (1- limit) leaf)
                  (rove:ok (smgr-admit-written-clean-page
                            key (make-page) image 3 *wal-storage-incarnation*))
                  (with-buf-read-page (page node (1- limit))
                    (rove:ok (equalp leaf page)))
                  (rove:ok (not (smgr-admit-written-clean-page
                                 (wal-page-key node limit :main) (make-page) image 3
                                 *wal-storage-incarnation*))))
                (rove:ok (not (smgr-clean-room-p 1 *wal-storage-incarnation*)))
                (with-buf-read-page (page node limit :main scratch)
                  (rove:ok (eq scratch page) "a streaming miss uses the scan buffer"))
                (rove:ok (= limit (hash-table-count *smgr-clean-pages*)))
                (with-buf-read-page (page node limit)
                  (rove:ok (= (1+ limit) (hash-table-count *smgr-clean-pages*)))
                  (with-buf-read-page (hit node limit :main scratch)
                    (rove:ok (eq page hit) "the same scan borrows a demand-cached page")))
                (rove:ok (gethash (smgr-clean-tag node :main 0) *smgr-clean-pages*)
                         "the first block survives demand reads beyond the write limit"))
           (smgr-close-all))))))

(rove:deftest test-buffer-clean-cache-invalidation
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*smgr-clean-limit-pages* 1)
             (*wal-ready* nil)
             (*wal-control-metadata* nil)
             (node 123)
             (input (page-init (make-page))))
         (unwind-protect
              (progn
                (smgr-create node)
                (setf (aref input 100) 1)
                (smgr-write node 0 input)
                (smgr-write node 1 input)
                (with-buf-read-page (old node 0)
                  (with-buf-read-page (warm node 0)
                    (rove:ok (eq old warm)))
                  (with-buf-read-page (other node 1)
                    (rove:ok (= 1 (aref other 100)))
                    (rove:ok (= 1 (hash-table-count *smgr-clean-pages*))))
                  (with-buf-read-page (warm node 0)
                    (rove:ok (eq old warm) "a miss cannot evict a pinned entry"))
                  (setf (aref input 100) 2)
                  (smgr-write node 0 input)
                  (with-buf-read-page (updated node 0)
                    (rove:ok (= 2 (aref updated 100)))
                    (rove:ok (= 1 (aref old 100)))
                    (rove:ok (not (eq updated (smgr-read node 0))))
                    (smgr-reset-fork node :main)
                    (with-buf-read-page (missing node 0)
                      (rove:ok (null missing)))
                    (rove:ok (= 2 (aref updated 100)))))
                (smgr-write node 0 input)
                (with-buf-read-page (before-drop node 0)
                  (smgr-forget node :delete t)
                  (smgr-create node)
                  (with-buf-read-page (missing node 0)
                    (rove:ok (null missing)))
                  (setf (aref input 100) 3)
                  (smgr-write node 0 input)
                  (with-buf-read-page (after-drop node 0)
                    (rove:ok (= 2 (aref before-drop 100)))
                    (rove:ok (= 3 (aref after-drop 100)))))
                (let ((*smgr-clean-limit-pages* 2))
                  (loop for block from 1 to 3 do (smgr-write node block input))
                  (dotimes (block 4)
                    (with-buf-read-page (page node block) (rove:ok page)))
                  (rove:ok (gethash (smgr-clean-tag node :main 2) *smgr-clean-pages*))
                  (rove:ok (gethash (smgr-clean-tag node :main 3) *smgr-clean-pages*))
                  (with-buf-read-page (before-fault node 3)
                    (let ((write-page (symbol-function 'write-page)))
                      (unwind-protect
                           (progn
                             (setf (symbol-function 'write-page)
                                   (lambda (stream block page)
                                     (file-position stream (+ (* block +blcksz+) 100))
                                     (write-byte (aref page 100) stream)
                                     (finish-output stream)
                                     (error "injected partial page write")))
                             (setf (aref input 100) 4)
                             (rove:ok (handler-case (progn (smgr-write node 3 input) nil)
                                        (error () t))))
                        (setf (symbol-function 'write-page) write-page)))
                    (with-buf-read-page (after-fault node 3)
                      (rove:ok (= 3 (aref before-fault 100)))
                      (rove:ok (= 4 (aref after-fault 100)))
                      (rove:ok (gethash (smgr-clean-tag node :main 2) *smgr-clean-pages*))))))
           (smgr-close-all))))))

(rove:deftest test-buffer-clean-cache-recycles-only-unborrowed-pages
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*smgr-clean-limit-pages* 1)
             (*wal-ready* nil)
             (*wal-control-metadata* nil)
             (node 123)
             (input (page-init (make-page))))
         (unwind-protect
              (progn
                (smgr-create node)
                (setf (aref input 100) 1)
                (smgr-write node 0 input)
                (setf (aref input 100) 2)
                (smgr-write node 1 input)
                (smgr-write node 2 (make-page))
                (let (victim owned)
                  (with-buf-read-page (first node 0)
                    (setf victim first)
                    (with-buf-read-page (uncached node 1)
                      (rove:ok (not (eq uncached first)))
                      (rove:ok (= 2 (aref uncached 100)))
                      (rove:ok (= 1 (aref first 100)))))
                  (with-buf-read-page (missing-vm node 0 :visibility)
                    (rove:ok (null missing-vm)))
                  (with-buf-read-page (warm node 0)
                    (rove:ok (eq warm victim)))
                  (let ((*buf-borrow-limit-pages* 0))
                    (multiple-value-bind (page copy-p validated-p)
                        (buf-read-clean-page (make-buf-page-handle) node 0 :main)
                      (rove:ok (and validated-p (not copy-p) (not (eq page victim))))
                      (setf owned page)))
                  (with-buf-read-page (second node 1)
                    (rove:ok (eq second victim))
                    (rove:ok (= 2 (aref second 100)))
                    (rove:ok (= 1 (aref owned 100))))
                  (rove:ok (handler-case
                               (with-buf-read-page (invalid node 2)
                                 (declare (ignore invalid))
                                 nil)
                             (pg-error (condition)
                               (string= "XX001" (pg-error-sqlstate condition)))))
                  (rove:ok (zerop (hash-table-count *smgr-clean-pages*)))
                  (with-buf-read-page (reloaded node 1)
                    (rove:ok (= 2 (aref reloaded 100))))))
           (smgr-close-all))))))

(rove:deftest test-buffer-clean-cache-reuses-short-read-spare
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*smgr-clean-limit-pages* 2)
             (*smgr-clean-read-spare* nil)
             (*wal-ready* nil)
             (*wal-control-metadata* nil)
             (node 124)
             (input (page-init (make-page))))
         (unwind-protect
              (progn
                (smgr-create node)
                (smgr-write node 0 input)
                (smgr-reset-fork node :visibility)
                (with-buf-read-page (main node 0)
                  (with-buf-read-page (missing node 0 :visibility)
                    (rove:ok (null missing)))
                  (let ((spare *smgr-clean-read-spare*))
                    (rove:ok (and spare (not (eq spare main))))
                    (with-buf-read-page (still-missing node 0 :visibility)
                      (rove:ok (null still-missing)))
                    (rove:ok (eq spare *smgr-clean-read-spare*))
                    (setf (aref input 100) 42)
                    (smgr-write node 0 input :visibility)
                    (with-buf-read-page (visible node 0 :visibility)
                      (rove:ok (eq spare visible))
                      (rove:ok (= 42 (aref visible 100)))
                      (rove:ok (null *smgr-clean-read-spare*))
                      (rove:ok (zerop (aref main 100))))
                    (with-buf-read-page (warm node 0 :visibility)
                      (rove:ok (eq spare warm))))))
           (smgr-close-all))))))

#+linux
(rove:deftest dml-visibility-probe-sees-staged-and-persisted-forks-after-a-miss
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-ready* t)
              (*wal-poisoned* nil)
              (*wal-control-metadata* nil)
              (*wal-page-cache* (make-hash-table :test #'equal))
              (*wal-page-cache-xids* (make-hash-table :test #'equal))
              (*wal-dirty-store* nil)
              (node 123)
              (*smgr-visibility-probe* (make-smgr-visibility-probe node)))
         (unwind-protect
              (progn
                (smgr-create node)
                (rove:ok (smgr-visibility-probe-p *smgr-visibility-probe*))
                (rove:ok (zerop (visibilitymap-status node 0)))
                (visibilitymap-set-status node 0 3)
                (visibilitymap-set-status node 1 3)
                (rove:ok (not (probe-file (relation-file-path node :visibility))))
                (visibilitymap-clear node 0)
                (rove:ok (eql (visibilitymap-status node 0) 0))
                (rove:ok (eql (visibilitymap-status node 1) 3))
                (clear-wal-test-page-cache)
                (let ((*wal-ready* nil))
                  (visibilitymap-set-status node 0 3)
                  (visibilitymap-set-status node 1 3)
                  (smgr-forget node)
                  (rove:ok (null (gethash (list node :visibility) *relation-streams*)))
                  ;; Cascading writes can visit a second relation whose
                  ;; visibility fork exists while the statement target's does not.
                  (let ((*smgr-visibility-probe* (make-smgr-visibility-probe (1+ node))))
                    (rove:ok (eql (visibilitymap-status node 0) 3)))
                  (smgr-forget node)
                  (visibilitymap-clear node 0)
                  (rove:ok (eql (visibilitymap-status node 0) 0))
                  (rove:ok (eql (visibilitymap-status node 1) 3))))
           (clear-wal-test-page-cache)
           (smgr-close-all))))))

(rove:deftest index-tid-detachment-keeps-original-leaf
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*backend* (make-backend :xid 44))
             (node 7311)
             (rows 900))
         (unwind-protect
              (progn
                (btree-init node)
                (dotimes (i rows)
                  (btree-insert node (encode-index-key (list i) '(:int4)) i 1))
                (call-with-btree-relation-read-lease
                 node
                 (lambda (lease)
                   (dolist (backward '(nil t))
                     (let* ((cursor (open-btree-scan-cursor-unlocked node nil nil :backward-p backward))
                            (scan (make-select-index-scan :cursor cursor :lease lease
                                                          :borrowed-lease-p t))
                            (live-scratch (select-index-scan-leaf-scratch scan))
                            (first-tid (select-index-cursor-next-tid cursor live-scratch))
                            (frame (first (btree-scan-cursor-stack cursor)))
                            (page (btree-scan-frame-page frame))
                            (saved (copy-seq page))
                            (scratch (list nil))
                            (first-scratch-page nil)
                            (clone (clone-select-index-cursor cursor))
                            (expected (loop for i from 1 below rows
                                            collect (if backward (- rows i 1) i))))
                       (rove:ok (eql (car first-tid) (if backward (1- rows) 0)))
                       (rove:ok (eq page (car live-scratch)))
                       (rove:ok (equal expected
                                       (loop for tid = (btree-scan-next-tid clone scratch)
                                             while tid
                                             unless first-scratch-page
                                               do (setf first-scratch-page (car scratch))
                                             collect (car tid))))
                       (rove:ok first-scratch-page "the clone crossed a leaf boundary")
                       (rove:ok (eq first-scratch-page (car scratch))
                                "subsequent leaves reuse the first scratch image")
                       (rove:ok (equalp saved page) "the original leaf image is still intact")
                       (with-query-temp-files
                         (let ((seal (symbol-function 'query-row-spool-seal))
                               (failed-path nil))
                           (unwind-protect
                                (progn
                                  (setf (symbol-function 'query-row-spool-seal)
                                        (lambda (spool)
                                          (setf failed-path (query-row-spool-pathname spool))
                                          (rove:ok (and failed-path (probe-file failed-path)))
                                          (error "Injected detach seal failure")))
                                  (rove:ok (rove:signals (detach-select-index-scan scan) 'error))
                                  (rove:ok (and failed-path (not (probe-file failed-path)))))
                             (setf (symbol-function 'query-row-spool-seal) seal)))
                         (rove:ok (null *query-temp-files*))
                         (rove:ok (null (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))))
                       (rove:ok (and (eq cursor (select-index-scan-cursor scan))
                                     (eq live-scratch (select-index-scan-leaf-scratch scan))
                                     (eq lease (select-index-scan-lease scan))
                                     (btree-read-lease-active-p lease)
                                     (null (select-index-scan-spool scan))
                                     (equalp saved page)))
                       (with-query-temp-files
                         (let ((managed (make-select-index-scan
                                         :cursor (clone-select-index-cursor cursor)
                                         :lease lease :borrowed-lease-p t))
                               (replayed nil))
                           (detach-select-index-scan managed (* 64 1024))
                           (let ((spool (select-index-scan-spool managed)))
                             (unwind-protect
                                  (progn
                                    (rove:ok (null (query-row-spool-pathname spool)))
                                    (rove:ok (btree-read-lease-active-p lease))
                                    (stream-select-index-cursor
                                     managed (lambda (tid) (push (car tid) replayed) nil))
                                    (rove:ok (equal expected (nreverse replayed))))
                               (close-query-row-spool spool)))))
                       (rove:ok (equal expected
                                       (loop for tid = (select-index-cursor-next-tid cursor live-scratch)
                                             while tid collect (car tid))))
                       (rove:ok (and (eq page (car live-scratch))
                                     (not (equalp saved page)))))))))
           (smgr-close-all)
           (btree-forget node))))))

(rove:deftest btree-packed-split-preserves-postings-and-defers-compactable-leaves
    (flet ((key (number) (encode-index-key (list number) '(:int4))))
      (let* ((posting-key (key 0))
             (posting (make-btree-leaf-posting
                       :key posting-key :count 3
                       :entries (loop for block from 1 to 3 collect (list posting-key block 1))))
             (entries (cons posting (loop for i from 1 to 406 collect (list (key i) i 1))))
             (page (btree-page-build entries nil))
             (original (copy-seq page))
             (incoming (list (key 407) 407 1)))
        (multiple-value-bind (left right separator)
            (btree-packed-leaf-split page (first incoming) 407 1 t)
          (multiple-value-bind (expected-left expected-right)
              (btree-split-entries (append entries (list incoming)) nil t)
            (rove:ok (equalp left (btree-page-build expected-left nil)))
            (rove:ok (equalp right (btree-page-build expected-right nil)))
            (rove:ok (equalp separator (btree-leaf-entry-key (first expected-right))))))
        (rove:ok (equalp page original))
        (rove:ok (null (btree-packed-leaf-split page posting-key 2 2 nil))))
      (let* ((entries (loop for i from 1 to 408 collect (list (key (max 2 i)) i 1)))
             (page (btree-page-build entries nil)))
        (rove:ok (null (btree-packed-leaf-split page (key 409) 409 1 t))))
      (let* ((entries (loop for i from 1 to 408 collect (list (key i) i 1)))
             (page (btree-page-build entries nil)))
        (multiple-value-bind (first-start first-flags first-size) (page-get-lp page 1)
          (multiple-value-bind (second-start second-flags second-size) (page-get-lp page 2)
            (page-set-lp page 1 second-start second-flags second-size)
            (page-set-lp page 2 first-start first-flags first-size)))
        (rove:ok (null (btree-packed-leaf-split page (key 409) 409 1 t))))
      (let* ((entries (list (list (key 1) 1 1)))
             (page (btree-page-build entries nil)))
        (page-set-u16 page +pd-upper-off+ (page-lower page))
        (rove:ok (null (btree-insert-plain-leaf page (key 2) 2 1)))
        (rove:ok (null (btree-packed-leaf-split page (key 2) 2 1 t))))))

(rove:deftest btree-insertion-biases-only-global-rightmost-appends
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*backend* (make-backend :xid 44))
             (node 7312)
             (split (symbol-function 'btree-split-index))
             (leaf-splits nil))
         (unwind-protect
              (flet ((insert-key (key tid)
                       (btree-insert node (encode-index-key (list key) '(:int4)) tid 1)))
                (setf (symbol-function 'btree-split-index)
                      (lambda (sizes capacity total rightmost-append-p)
                        ;; This fixture only splits leaves.
                        (push rightmost-append-p leaf-splits)
                        (funcall split sizes capacity total rightmost-append-p)))
                (btree-init node)
                (dotimes (i 1500)
                  (insert-key (* i 1000) i))
                (rove:ok (and leaf-splits (every #'identity leaf-splits)))
                (multiple-value-bind (level root) (btree-read-meta node)
                  (rove:ok (= level 1))
                  (let* ((leftmost (cdar (btree-insert-branch-entries node root)))
                         (last-base (with-buf-read-page (page node leftmost)
                                      (second (car (last (btree-page-entries page nil)))))))
                    ;; Fill the gap before the next leaf's separator in ascending order.
                    (setf leaf-splits nil)
                    (loop for i from 1 to 500
                          do (insert-key (+ (* last-base 1000) i) (+ 1499 i)))
                    (rove:ok (and leaf-splits (notany #'identity leaf-splits)))
                    ;; Insert below the maximum key of the rightmost leaf.
                    (setf leaf-splits nil)
                    (loop for i from 500 downto 1
                          do (insert-key (+ 1498000 i) (+ 1999 i)))
                    (rove:ok (and leaf-splits (notany #'identity leaf-splits)))
                    (call-with-btree-relation-read-lock
                     node
                     (lambda ()
                       (let ((cursor (open-btree-scan-cursor-unlocked node nil nil)))
                         (rove:ok
                          (equal (append (loop for i from 0 to last-base collect i)
                                         (loop for i from 1500 below 2000 collect i)
                                         (loop for i from (1+ last-base) to 1498 collect i)
                                         (loop for i from 2000 below 2500 collect i)
                                         (list 1499))
                                 (loop for tid = (btree-scan-next-tid cursor)
                                       while tid collect (car tid))))))))))
           (setf (symbol-function 'btree-split-index) split)
           (smgr-close-all)
           (btree-forget node))))))

(rove:deftest btree-append-to-interior-subtree-keeps-split-balanced
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*backend* (make-backend :xid 44))
             (node 7313))
         (unwind-protect
              (flet ((key (n) (encode-index-key (list n) '(:int4))))
                (btree-init node)
                (loop for block from 1 to 4
                      do (buf-write node block
                                    (btree-page-build
                                     (loop for offset from 1 to 408
                                           collect (list (key (+ (* (1- block) 1000) offset))
                                                         block offset))
                                     nil)))
                (loop for block from 5
                      for keys in '((1 1001) (2001 3001) (1 2001))
                      for children in '((1 2) (3 4) (5 6))
                      do (buf-write node block
                                    (btree-page-build (mapcar (lambda (n child)
                                                                (cons (key n) child))
                                                              keys children)
                                                      t)))
                (btree-write-meta node 2 7)
                ;; The last child of the root's first subtree is an interior leaf.
                (btree-insert node (key 1409) 2 409)
                (rove:ok (= 204 (page-lp-count (buf-read node 2))))
                (rove:ok (= 205 (page-lp-count (buf-read node 8))))
                (rove:ok (equal '((2 . 409)) (btree-search node (key 1409)))))
           (smgr-close-all)
           (btree-forget node))))))

(rove:deftest btree-insertion-compacts-duplicate-keys-before-splitting
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*backend* (make-backend :xid 44))
             (node 7314)
             (key (encode-index-key '(42) '(:int4))))
         (unwind-protect
              (progn
                (btree-init node)
                (loop for i from 1 to 600 do (btree-insert node key (* 2 i) 1))
                (multiple-value-bind (level root) (btree-read-meta node)
                  (rove:ok (zerop level))
                  (with-buf-read-page (page node root)
                    (rove:ok (< (page-lp-count page) 220))))
                (btree-insert node key 199 1)
                (rove:ok (equal '((198 . 1) (199 . 1) (200 . 1))
                                (subseq (btree-search node key) 98 101)))
                (loop for i from 601 to 1800 do (btree-insert node key (* 2 i) 1))
                (rove:ok (= 1 (btree-read-meta node)))
                (let ((expected (loop for i from 2 to 3600
                                      when (or (evenp i) (= i 199))
                                        collect (cons i 1))))
                  (rove:ok (equal expected (btree-search node key)))
                  (call-with-btree-relation-read-lock
                   node
                   (lambda ()
                     (let* ((cursor (open-btree-scan-cursor-unlocked node nil nil :backward-p t))
                            (scratch (list nil))
                            (prefix (loop for tid = (btree-scan-next-tid cursor scratch)
                                          while tid collect tid
                                          until (plusp (btree-scan-frame-posting-remaining
                                                        (first (btree-scan-cursor-stack cursor)))))))
                       (rove:ok (btree-scan-cursor-stack cursor))
                       (when (btree-scan-cursor-stack cursor)
                         (let* ((page (car scratch))
                                (saved (copy-seq page))
                                (clone (clone-select-index-cursor cursor))
                                (clone-scratch (list nil))
                                (tail (loop for tid = (btree-scan-next-tid clone clone-scratch)
                                            while tid collect tid)))
                           (rove:ok (car clone-scratch) "the clone crossed a leaf boundary")
                           (rove:ok (equalp saved page))
                           (rove:ok (equal (reverse expected) (append prefix tail)))
                           (rove:ok (equal tail
                                           (loop for tid = (btree-scan-next-tid cursor scratch)
                                                 while tid collect tid))))))))))
           (smgr-close-all)
           (btree-forget node))))))

(rove:deftest qualified-page-run-validates-before-writing
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*smgr-clean-limit-pages* 4)
             (*wal-ready* nil)
             (*wal-control-metadata* (list :page-checksum-version 1))
             (node 123))
         (labels ((image (block value)
                    (let ((page (page-init (make-page))))
                      (setf (aref page 100) value)
                      (wal-stamp-page page 42 node block)))
                  (run (block first second)
                    (concatenate '(vector (unsigned-byte 8))
                                 (image block first) (image (1+ block) second))))
           (unwind-protect
                (progn
                  (smgr-create node)
                  (smgr-write node 0 (image 0 1))
                  (smgr-write node 1 (image 1 2))
                  (with-buf-read-page (old-first node 0)
                    (with-buf-read-page (old-second node 1)
                      (smgr-write-page-run node 0 :main (run 0 3 4) 2)
                      (with-buf-read-page (new-first node 0)
                        (with-buf-read-page (new-second node 1)
                          (rove:ok (equalp new-first (image 0 3)))
                          (rove:ok (equalp new-second (image 1 4)))))
                      (rove:ok (= (aref old-first 100) 1))
                      (rove:ok (= (aref old-second 100) 2))))
                  (let ((corrupt (run 0 5 6)))
                    (setf (aref corrupt (+ +blcksz+ 100)) 7)
                    (rove:ok (rove:signals (smgr-write-page-run node 0 :main corrupt 2) 'error))
                    (rove:ok (equalp (smgr-read node 0) (image 0 3)))
                    (rove:ok (equalp (smgr-read node 1) (image 1 4))))
                  (smgr-write-page-run node 1 :main (run 1 8 9) 2)
                  (rove:ok (= (smgr-nblocks node) 3))
                  (rove:ok (equalp (smgr-read node 2) (image 2 9)))
                  (rove:ok (rove:signals (smgr-write-page-run node 4 :main (run 4 5 6) 2) 'error))
                  (rove:ok (= (smgr-nblocks node) 3)))
             (clear-wal-test-page-cache)
             (smgr-close-all)))))))

(rove:deftest positional-page-vector-validates-nonadjacent-source-spans
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*port-positional-relation-io-p* t)
             (*wal-ready* nil)
             (*wal-control-metadata* (list :page-checksum-version 1))
             (node 123))
         (unwind-protect
              (labels ((image (block value)
                         (let ((page (page-init (make-page))))
                           (setf (aref page 100) value)
                           (wal-stamp-page page 42 node block))))
                (let* ((gap 37)
                       (later (+ +blcksz+ gap))
                       (bytes (make-array (+ later +blcksz+) :element-type '(unsigned-byte 8)))
                       (offsets (list later 0)))
                  (smgr-create node)
                  (replace bytes (image 1 4))
                  (replace bytes (image 0 3) :start1 later)
                  (smgr-write-page-run node 0 :main bytes 2 offsets)
                  (rove:ok (equalp (smgr-read node 0) (image 0 3)))
                  (rove:ok (equalp (smgr-read node 1) (image 1 4)))
                  (replace bytes (image 0 5) :start1 later)
                  (let* ((*wal-control-metadata* nil)
                         (generation *smgr-page-generation*)
                         (adjustable (make-array (length bytes) :element-type '(unsigned-byte 8)
                                                                :adjustable t)))
                    (dolist (input (list (list adjustable offsets)
                                         (list bytes (list later (length bytes)))
                                         (list bytes (list later 1/2))
                                         (list bytes (make-list (1+ +port-relation-write-vector-limit+)
                                                                :initial-element 0))))
                      (destructuring-bind (source positions) input
                        (rove:ok (rove:signals
                                  (smgr-write-page-run node 0 :main source (length positions) positions)
                                  'error))
                        (rove:ok (= *smgr-page-generation* generation)))))
                  (setf (aref bytes 100) 6)
                  (rove:ok (rove:signals (smgr-write-page-run node 0 :main bytes 2 offsets) 'error))
                  (rove:ok (equalp (smgr-read node 0) (image 0 3)))
                  (rove:ok (equalp (smgr-read node 1) (image 1 4)))))
           (clear-wal-test-page-cache)
           (smgr-close-all))))))

(rove:deftest positional-page-vector-retries-short-writes
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (native (symbol-function '%port-relation-pwritev))
             (bytes (make-array (* 2 +blcksz+) :element-type '(unsigned-byte 8)))
             (calls nil)
             (node 123))
         (fill bytes 19 :end +blcksz+)
         (fill bytes 43 :start +blcksz+)
         (unwind-protect
              (progn
                (smgr-create node)
                (setf (symbol-function '%port-relation-pwritev)
                      (lambda (fd address count offset)
                        (push (list count offset) calls)
                        (case (length calls)
                          (1 (sb-alien:set-errno sb-posix:eintr) -1)
                          ;; Stop 17 bytes into each page in turn. The second
                          ;; partial write consumes the tail of the first page.
                          ((2 3)
                           (let* ((n (1- (length calls)))
                                  (entry (sb-alien:deref
                                          (sb-alien:sap-alien address (* port-relation-iovec))
                                          (1- n)))
                                  (length (sb-alien:slot entry 'length)))
                             (unwind-protect
                                  (progn
                                    (setf (sb-alien:slot entry 'length) 17)
                                    (funcall native fd address n offset))
                               (setf (sb-alien:slot entry 'length) length))))
                          (otherwise (funcall native fd address count offset)))))
                (let ((stream (sb-thread:with-mutex (*smgr-lock*)
                                (smgr-write-open-locked node :main))))
                  (rove:ok (file-position stream 7))
                  (port-write-relation-vector stream 0 bytes (list +blcksz+ 0))
                  (rove:ok (= (file-position stream) 7))
                  (rove:ok (equal (nreverse calls)
                                  `((2 0) (2 0) (2 17) (1 ,(+ +blcksz+ 17)))))
                  (file-position stream 0)
                  (let ((actual (make-array (* 2 +blcksz+) :element-type '(unsigned-byte 8))))
                    (rove:ok (= (read-sequence actual stream) (length actual)))
                    (rove:ok (every (lambda (byte) (= byte 43)) (subseq actual 0 +blcksz+)))
                    (rove:ok (every (lambda (byte) (= byte 19)) (subseq actual +blcksz+))))))
           (setf (symbol-function '%port-relation-pwritev) native)
           (smgr-close-all))))))

(rove:deftest qualified-write-rejects-gap-after-fork-reset
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*wal-control-metadata* (list :page-checksum-version 1))
             (node 123))
         (flet ((image (block)
                  (wal-stamp-page (page-init (make-page)) 42 node block)))
           (unwind-protect
                (progn
                  (smgr-create node)
                  (smgr-write node 0 (image 0))
                  (smgr-write node 1 (image 1))
                  (smgr-reset-fork node :main)
                  (rove:ok (rove:signals (smgr-write node 1 (image 1)) 'error))
                  (rove:ok (zerop (smgr-nblocks node)))
                  (smgr-write node 0 (image 0))
                  (rove:ok (= (smgr-nblocks node) 1)))
             (smgr-close-all)))))))

(rove:deftest positional-relation-io-preserves-offset-and-short-read-semantics
    (let* ((*port-positional-relation-io-p* t)
           (path (merge-pathnames (format nil "pg-positional-~d-~d"
                                          (sb-posix:getpid) (random 10000000))
                                  (uiop:temporary-directory)))
           (page (make-array +blcksz+ :element-type '(unsigned-byte 8) :initial-element 67))
           (backing (make-array (1+ +blcksz+) :element-type '(unsigned-byte 8)))
           (scratch (make-array +blcksz+ :element-type '(unsigned-byte 8)
                                         :displaced-to backing :displaced-index-offset 1)))
      (unwind-protect
           (with-open-stream (stream (open-relation-file path :create t))
             (file-position stream 7)
             (write-page stream 0 page)
             (port-write-relation-span stream 1 page 120)
             (rove:ok (= (file-position stream) 7))
             (rove:ok (= (relation-nblocks stream) 1))
             (rove:ok (eq scratch (read-page stream 0 scratch)))
             (rove:ok (equalp scratch page))
             (fill scratch 0)
             (rove:ok (null (read-page stream 1 scratch)))
             (rove:ok (= (aref scratch 119) 67))
             (rove:ok (zerop (aref scratch 120)))
             (rove:ok (= (file-position stream) 7))
             (fsync-stream stream))
        (when (probe-file path) (delete-file path)))))

(rove:deftest reusable-clean-page-stays-out-of-cache
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*wal-control-metadata* nil)
             (node 123)
             (input (page-init (make-page)))
             (scratch (make-page))
             (handle (make-buf-page-handle)))
         (unwind-protect
              (progn
                (smgr-create node)
                (setf (aref input 100) 1)
                (smgr-write node 0 input)
                (setf (aref input 100) 2)
                (smgr-write node 1 input)
                (rove:ok (eq scratch (buf-acquire-read-page handle node 0 :main scratch)))
                (rove:ok (= 1 (aref scratch 100)))
                (buf-release-page handle)
                (rove:ok (not (gethash (smgr-clean-tag node :main 0) *smgr-clean-pages*)))
                (with-buf-read-page (cached node 0)
                  (rove:ok (eq cached (buf-acquire-read-page handle node 0 :main scratch)))
                  (buf-release-page handle)
                  (rove:ok (eq scratch (buf-acquire-read-page handle node 1 :main scratch)))
                  (rove:ok (= 2 (aref scratch 100)))
                  (rove:ok (= 1 (aref cached 100)))))
           (buf-release-page handle)
           (smgr-close-all))))))

(rove:deftest clean-scratch-source-invalidates-on-physical-write
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*wal-control-metadata* nil)
             (*wal-page-cache* (make-hash-table :test #'equal))
             (node 124)
             (page (page-init (make-page)))
             (scratch (make-page))
             (handle (make-buf-page-handle)))
         (unwind-protect
              (progn
                (smgr-create node)
                (smgr-write node 0 page)
                (let ((*wal-ready* t))
                  (with-buf-read-page (source node 0 :main scratch handle)
                    (with-write-lock
                      (with-wal-page-state-lock
                        (rove:ok (buf-clean-source-current-p handle source node 0 :main))
                        (rove:ok (not (buf-clean-source-current-p handle source node 1 :main)))
                        (setf (aref page 100) 1)
                        (smgr-write node 0 page)
                        (rove:ok (not (buf-clean-source-current-p handle source node 0 :main)))))))
                (rove:ok (null (buf-page-handle-clean-generation handle))))
           (smgr-close-all))))))

(rove:deftest relation-read-window-refreshes-after-write-and-short-read
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*wal-control-metadata* nil)
             (node 125)
             (page (page-init (make-page)))
             (scratch (make-page)))
         (unwind-protect
              (let ((*smgr-read-window* (make-smgr-read-window scratch 4)))
                (smgr-create node)
                (smgr-write node 0 page)
                (setf (aref page 100) 1)
                (smgr-write node 1 page)
                (with-buf-read-page (first node 0 :main scratch)
                  (rove:ok (eq scratch first))
                  (rove:ok (zerop (aref first 100)))
                  (rove:ok (= 2 (smgr-read-window-end *smgr-read-window*))))
                (with-buf-read-page (next node 1 :main scratch)
                  (rove:ok (= 1 (aref next 100)))
                  (rove:ok (zerop (smgr-read-window-start *smgr-read-window*))))
                (setf (aref page 100) 2)
                (smgr-write node 1 page)
                ;; Simulate an incomplete final page on disk before refilling.
                (sb-thread:with-mutex (*smgr-lock*)
                  (let ((stream (smgr-open-locked node)))
                    (file-position stream :end)
                    (write-byte 7 stream)
                    (finish-output stream)))
                (with-buf-read-page (second node 1 :main scratch)
                  (rove:ok (eq scratch second))
                  (rove:ok (= 2 (aref second 100))))
                (let ((read-span (symbol-function 'port-read-relation-span)))
                  (unwind-protect
                       (progn
                         (setf (symbol-function 'port-read-relation-span)
                               (lambda (stream block bytes size)
                                 (declare (ignore stream block size))
                                 (setf (aref bytes 100) 99)
                                 (error "interrupted read")))
                         (rove:ok (rove:signals
                                   (with-buf-read-page (missing node 2 :main scratch) missing)
                                   'error)))
                    (setf (symbol-function 'port-read-relation-span) read-span)))
                (with-buf-read-page (reloaded node 1 :main scratch)
                  (rove:ok (= 2 (aref reloaded 100))))
                (with-buf-read-page (missing node 2 :main scratch)
                  (rove:ok (null missing))))
           (smgr-close-all))))))

(rove:deftest sequential-read-window-allocates-only-for-adjacent-clean-reads
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*wal-control-metadata* nil)
             (node 126)
             (page (page-init (make-page)))
             (scratch (make-page)))
         (unwind-protect
              (let ((*smgr-read-window* (make-smgr-read-window scratch 5 t)))
                (smgr-create node)
                (dotimes (block 5)
                  (setf (aref page 100) block)
                  (smgr-write node block page))
                (dolist (block '(0 2))
                  (with-buf-read-page (value node block :main scratch)
                    (rove:ok (= (aref value 100) block)))
                  (rove:ok (null (smgr-read-window-bytes *smgr-read-window*))))
                (with-buf-read-page (value node 3 :main scratch)
                  (rove:ok (= (aref value 100) 3)))
                (rove:ok (= (smgr-read-window-start *smgr-read-window*) 3))
                (rove:ok (= (smgr-read-window-end *smgr-read-window*) 5))
                (with-buf-read-page (value node 4 :main scratch)
                  (rove:ok (= (aref value 100) 4)))
                (rove:ok (= (smgr-read-window-start *smgr-read-window*) 3)))
           (smgr-close-all))))))

(rove:deftest relation-reads-preserve-buffered-writer-position
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*port-positional-relation-io-p* nil)
             (page (make-page))
             (scratch (make-page)))
         (ensure-directories-exist (relation-file-path 7318))
         (with-open-stream (stream (open-relation-file (relation-file-path 7318) :create t))
           (write-page stream 0 (fill page 17))
           (port-write-relation-span stream 1 (fill page 33) 123)
           (let ((position (file-position stream)))
             (rove:ok (= position (+ +blcksz+ 123)))
             (rove:ok (eq scratch (read-page stream 0 scratch)))
             (rove:ok (every (lambda (byte) (= byte 17)) scratch))
             (rove:ok (null (read-page stream 1 scratch)))
             (rove:ok (= 33 (aref scratch 122)))
             (rove:ok (= 17 (aref scratch 123)))
             (rove:ok (= position (file-position stream))))
           (write-page stream 0 page)
           (rove:ok (equalp page (read-page stream 0))))))))

(rove:deftest test-wal-dirty-scratch-corruption-fails-stop
    (let* ((directory (merge-pathnames
                       (format nil "pg-dirty-corrupt-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*wal-temp-cleanup-domain* nil)
           (*wal-dirty-resident-limit-pages* 0)
           (*wal-dirty-store* nil)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*wal-ready* t) (*wal-poisoned* nil)
           (old-fail (symbol-function 'wal-fail-stop))
           (old-read (symbol-function 'smgr-read))
           (fallback nil))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-fail-stop) (lambda (condition) (error condition))
                   (symbol-function 'smgr-read)
                   (lambda (&rest args) (declare (ignore args)) (setf fallback t) nil))
             (wal-buffer-write 7310 0 (page-init (make-page)))
             (let ((file (logical-spool-stream (wal-dirty-store-spool *wal-dirty-store*))))
               (file-position file 100)
               (write-byte 99 file)
               (finish-output file))
             (rove:ok (handler-case
                          (progn (wal-buffer-read 7310 0) nil)
                        (wal-dirty-store-error (condition)
                          (search "checksum mismatch" (princ-to-string condition)))))
             (rove:ok *wal-poisoned*)
             (rove:ok (not fallback))
             (clear-wal-test-page-cache)
             (rove:ok (null *wal-dirty-store*))
             (rove:ok (null (uiop:directory-files directory))))
        (setf (symbol-function 'wal-fail-stop) old-fail
              (symbol-function 'smgr-read) old-read)
        (clear-wal-test-page-cache)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-dirty-scratch-write-and-batch-failures-preserve-shared
    (let* ((directory (merge-pathnames
                       (format nil "pg-dirty-failure-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*wal-temp-cleanup-domain* nil)
           (*wal-dirty-resident-limit-pages* 1)
           (*wal-dirty-store* nil)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*wal-ready* t) (*wal-poisoned* nil)
           (*backend* (make-backend :xid 44))
           (*wal-row-page-write-p* t)
           (old-fail (symbol-function 'wal-fail-stop))
           (old-ensure (symbol-function 'wal-dirty-ensure-spool))
           (old-pause (symbol-function 'wal-test-pause))
           (page (page-init (make-page)))
           (key (wal-page-key 7310 0)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-fail-stop) (lambda (condition) (error condition)))
             (setf (aref page 100) 1)
             (wal-buffer-write 7310 0 page)
             (setf (aref page 100) 2
                   (symbol-function 'wal-dirty-ensure-spool)
                   (lambda (store) (declare (ignore store)) (error "injected scratch failure")))
             (rove:ok (handler-case (progn (wal-buffer-write 7310 0 page) nil)
                        (wal-dirty-store-error (condition)
                          (search "injected scratch failure" (princ-to-string condition)))))
             (rove:ok *wal-poisoned*)
             (rove:ok (= 1 (aref (wal-test-read-dirty-reference key (gethash key *wal-page-cache*)) 100)))
             (rove:ok (equal '(44 1) (gethash key *wal-page-cache-xids*)))
             (setf (symbol-function 'wal-dirty-ensure-spool) old-ensure
                   *wal-poisoned* nil)
             (let ((staged 0))
               (setf (symbol-function 'wal-test-pause)
                     (lambda (point)
                       (when (and (eq point :after-page-stage) (= (incf staged) 2))
                         (error 'wal-dirty-store-error
                                :cause (make-condition 'simple-error
                                                       :format-control "injected batch staging failure"))))))
             (rove:ok (handler-case
                          (with-wal-page-batch
                            (wal-buffer-write 7310 0 page)
                            (wal-buffer-write 7310 1 page))
                        (wal-dirty-store-error (condition)
                          (search "injected batch staging failure" (princ-to-string condition)))))
             (rove:ok *wal-poisoned*)
             (rove:ok (= 1 (hash-table-count *wal-page-cache*)))
             (rove:ok (= 1 (aref (wal-test-read-dirty-reference key (gethash key *wal-page-cache*)) 100)))
             (rove:ok (= 1 (wal-dirty-store-resident *wal-dirty-store*)))
             (rove:ok (zerop (wal-dirty-store-disk-refs *wal-dirty-store*))))
        (setf (symbol-function 'wal-fail-stop) old-fail
              (symbol-function 'wal-dirty-ensure-spool) old-ensure
              (symbol-function 'wal-test-pause) old-pause)
        (clear-wal-test-page-cache)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-dirty-batch-publication-error-fails-stop-with-owned-pages
    (let* ((directory (merge-pathnames
                       (format nil "pg-dirty-publish-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*wal-temp-cleanup-domain* nil)
           (*wal-dirty-resident-limit-pages* 0)
           (*wal-dirty-store* nil)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*wal-ready* t) (*wal-poisoned* nil)
           (old-fail (symbol-function 'wal-fail-stop))
           (old-release (symbol-function 'wal-dirty-release-reference))
           (page (page-init (make-page)))
           (key (wal-page-key 7310 0))
           (previous nil))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-fail-stop) (lambda (condition) (error condition)))
             (setf (aref page 100) 1)
             (wal-buffer-write 7310 0 page)
             (setf previous (gethash key *wal-page-cache*)
                   (aref page 100) 2
                   (symbol-function 'wal-dirty-release-reference)
                   (lambda (reference)
                     (if (eq reference previous)
                         (error "injected published-reference failure")
                         (funcall old-release reference))))
             (rove:ok
              (handler-case
                  (with-wal-page-batch
                    (wal-buffer-write 7310 0 page)
                    (wal-buffer-write 7310 1 page))
                (wal-dirty-store-error (condition)
                  (search "injected published-reference failure" (princ-to-string condition)))))
             (rove:ok *wal-poisoned*)
             (rove:ok (= 2 (hash-table-count *wal-page-cache*)))
             (rove:ok (= 3 (wal-dirty-store-disk-refs *wal-dirty-store*)))
             (dolist (block '(0 1))
               (rove:ok (not (member (wal-dirty-reference-slot
                                      (gethash (wal-page-key 7310 block) *wal-page-cache*))
                                     (wal-dirty-store-free-slots *wal-dirty-store*)))))
             (rove:ok (= 2 (aref (wal-test-read-dirty-reference key (gethash key *wal-page-cache*)) 100)))
             (rove:ok (= 2 (aref (wal-test-read-dirty-reference
                                  (wal-page-key 7310 1)
                                  (gethash (wal-page-key 7310 1) *wal-page-cache*)) 100))))
        (setf (symbol-function 'wal-fail-stop) old-fail
              (symbol-function 'wal-dirty-release-reference) old-release)
        (when previous (wal-dirty-release-reference previous))
        (clear-wal-test-page-cache)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-dirty-scratch-cross-thread-contributors
    (let* ((directory (merge-pathnames
                       (format nil "pg-dirty-threads-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (names '(*wal-temp-cleanup-domain* *query-temp-directory* *wal-dirty-resident-limit-pages* *wal-dirty-store*
                    *wal-page-cache* *wal-page-cache-xids* *wal-ready* *wal-poisoned*))
           (saved (mapcar (lambda (name) (cons name (symbol-value name))) names))
           (key (wal-page-key 7310 0)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             ;; Child threads use the same global WAL cache and scratch owner.
             (setf *wal-temp-cleanup-domain* nil
                   *query-temp-directory* directory
                   *wal-dirty-resident-limit-pages* 0
                   *wal-dirty-store* nil
                   *wal-page-cache* (make-hash-table :test #'equal)
                   *wal-page-cache-xids* (make-hash-table :test #'equal)
                   *wal-ready* t *wal-poisoned* nil)
             (let* ((gate (sb-thread:make-semaphore :count 0))
                    (threads
                      (loop for xid in '(44 55)
                            collect
                            (let ((id xid))
                              (sb-thread:make-thread
                               (lambda ()
                                 (let ((*backend* (make-backend :xid id))
                                       (*wal-row-page-write-p* t)
                                       (page (page-init (make-page))))
                                   (setf (aref page 100) id)
                                   (sb-thread:wait-on-semaphore gate)
                                   (wal-buffer-write 7310 0 page))))))))
               (sb-thread:signal-semaphore gate 2)
               (dolist (thread threads) (sb-thread:join-thread thread)))
             (rove:ok (member (aref (wal-buffer-read 7310 0) 100) '(44 55)))
             (rove:ok (equal '(44 55) (sort (remove-if (lambda (xid) (< xid 3))
                                                       (copy-list (gethash key *wal-page-cache-xids*))) #'<)))
             (rove:ok (= 1 (wal-dirty-store-disk-refs *wal-dirty-store*)))
             (clear-wal-test-page-cache)
             (rove:ok (null (uiop:directory-files directory))))
        (clear-wal-test-page-cache)
        (dolist (entry saved) (setf (symbol-value (car entry)) (cdr entry)))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))
