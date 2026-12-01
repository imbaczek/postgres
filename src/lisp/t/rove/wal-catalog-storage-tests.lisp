;;;; wal-catalog-storage-tests.lisp -- Catalog publication and transactional relation storage.

(in-package #:pg)

(rove:deftest test-truncate-replacement-without-wal
    (let* ((directory (merge-pathnames
                       (format nil "pg-truncate-no-wal-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*pgdata* directory)
           (*query-temp-directory* directory)
           (*wal-ready* nil)
           (*wal-poisoned* nil)
           (*wal-dirty-store* nil)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*relation-streams* (make-hash-table :test #'equal))
           (*transaction-relation-replacements* (make-hash-table :test #'eq))
           (*backend* (make-backend :xid 44))
           (original (page-init (make-page)))
           (replacement (page-init (make-page)))
           (completed nil))
      (ensure-directories-exist (merge-pathnames "base/" directory))
      (unwind-protect
           (progn
             (setf (aref original 100) 42
                   (aref replacement 100) 99)
             (smgr-create 7310)
             (smgr-write 7310 0 original)
             (smgr-write 7310 1 original)
             (transaction-replace-relation 7310)
             (rove:ok (zerop (buf-nblocks 7310)))
             (buf-extend 7310 replacement)
             (rove:ok (= 99 (aref (buf-read 7310 0) 100)))
             (rove:ok (= 42 (aref (smgr-read 7310 0) 100))
                      "private writes do not erase the abort image")
             (discard-transaction-replacements *backend*)
             (rove:ok (= 42 (aref (buf-read 7310 0) 100))
                      "aborting a no-WAL replacement retains original storage")
             (transaction-replace-relation 7310)
             (buf-extend 7310 replacement)
             (wal-commit-transaction
              44
              (lambda (end)
                (rove:ok (null end))
                (rove:ok (= 99 (aref (smgr-read 7310 0) 100))
                         "replacement reaches storage before commit completion")
                (discard-transaction-replacements *backend*)
                (setf completed t)))
             (rove:ok completed)
             (smgr-forget 7310)
             (rove:ok (= 99 (aref (buf-read 7310 0) 100))
                      "committed replacement survives closing cached relation streams")
             (rove:ok (and (= 1 (smgr-nblocks 7310)) (null (buf-read 7310 1)))
                      "old physical tail is removed after commit")
             (let ((*wal-ready* t)
                   (*wal-row-page-write-p* t))
               (transaction-replace-relation 7310)
               (buf-extend 7310 replacement)
               (with-wal-critical
                 (publish-transaction-replacements-under-wal-lock *backend*))
               (rove:ok (member 0 (gethash (wal-page-key 7310 0) *wal-page-cache-xids*))
                        "destructive replacement cannot inherit row-replay certification")
               (discard-transaction-replacements *backend*)
               (wal-clear-page-cache)))
        (discard-transaction-replacements *backend*)
        (wal-clear-page-cache)
        (smgr-close-all)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-catalog-provisional-storage-is-private-and-selectively-discarded
    (let* ((directory (merge-pathnames (format nil "pg-catalog-private-~d-~a/"
                                               (sb-posix:getpid) (gensym))
                                       (uiop:temporary-directory)))
           (*pgdata* directory)
           (*query-temp-directory* directory)
           (*wal-ready* nil)
           (*wal-poisoned* nil)
           (*wal-dirty-store* nil)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*relation-streams* (make-hash-table :test #'equal))
           (*transaction-relation-replacements* (make-hash-table :test #'eq))
           (*btree-relation-locks* (make-hash-table :test #'eql))
           (*backend* (make-backend :xid 44 :catalog-transaction
                                    (make-catalog-transaction (make-database :oid 1))))
           (transaction (backend-catalog-transaction *backend*))
           (other (make-backend))
           (heap 7311)
           (index 7312))
      (ensure-directories-exist (merge-pathnames "base/" directory))
      (unwind-protect
           (progn
             (catalog-transaction-create-storage heap :heap)
             (buf-extend heap (page-init (make-page)))
             (catalog-transaction-stage transaction :table "heap"
                                        (make-pg-class :oid heap :relfilenode heap :name "heap" :columns #()))
             (catalog-transaction-create-storage index :btree)
             (catalog-transaction-stage transaction :index "idx"
                                        (make-pg-index :oid index :relfilenode index :name "idx"
                                                       :table-oid heap))
             (rove:ok (= (buf-nblocks heap) 1))
             (rove:ok (= (buf-nblocks index) 2))
             (let ((*backend* other))
               (rove:ok (null (current-relation-replacement heap :main)))
               (rove:ok (null (current-relation-replacement index :main)))
               (rove:ok (not (probe-file (relation-file-path heap)))))
             (rove:ok (not (probe-file (relation-file-path index))))
             (catalog-transaction-stage transaction :index "idx" nil)
             (rove:ok (null (current-relation-replacement index :visibility)))
             (rove:ok (null (current-relation-replacement index :main)))
             (rove:ok (not (probe-file (relation-file-path index))))
             (rove:ok (not (member index (backend-dirty-relations *backend*))))
             (rove:ok (= (buf-nblocks heap) 1)
                      "dropping provisional storage retains the transaction's other writes")
             (discard-transaction-replacements *backend*)
             (rove:ok (not (probe-file (relation-file-path heap)))))
        (discard-transaction-replacements *backend*)
        (smgr-close-all)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-live-catalog-commit-publishes-before-reply-wait
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*catalog* (make-catalog :cluster-identity "test"))
              (*catalog-durable-generation* 0)
              (*catalog-oldest-relfrozenxid* nil)
              (*wal-catalog-flush-generation* 0)
              (database (make-database :oid 100 :name "test"))
              (table (make-pg-class :oid 7318 :name "heap" :relfilenode 7318 :columns #()))
              (index (make-pg-index :oid 7319 :name "idx" :relfilenode 7319 :table-oid 7318))
              (transaction (make-catalog-transaction database))
              (*backend* (make-backend :xid 44 :database "test" :catalog-transaction transaction))
              (*active-xids* (list 44 45))
              (*transaction-relation-replacements* (make-hash-table :test #'eq))
              (*btree-relation-locks* (make-hash-table :test #'eql))
              (installed nil))
         (setf (gethash "test" (catalog-databases *catalog*)) database
               (gethash "heap" (database-tables database)) table)
         (ensure-directories-exist (catalog-path))
         (unwind-protect
              (progn
                (smgr-create 7318)
                (catalog-transaction-create-storage 7319 :btree)
                (catalog-transaction-stage transaction :index "idx" index)
                (commit-backend-wal
                 *backend* 44
                 (lambda (end)
                   (let ((*backend* (make-backend :database "test")))
                     (rove:ok (eq table (lookup-table "heap")))
                     (rove:ok (eq index (lookup-index "idx")))
                     (rove:ok (equal (list index) (table-indexes table)))
                     (sb-thread:with-mutex (*xid-lock*)
                       (rove:ok (equal '(45) (snapshot-xip (make-snapshot-under-xid-lock 0)))))
                     (rove:ok (= end *wal-durable-lsn*))
                     (rove:ok (= 1 *catalog-durable-generation*))
                     (setf installed t)))
                 nil nil :flush
                 (lambda (end)
                   (declare (ignore end))
                   (rove:ok (null (gethash "idx" (database-indexes database))))
                   (rove:ok (member 44 *active-xids*)))
                 nil)
                (rove:ok installed))
           (discard-transaction-replacements *backend*))))))

(rove:deftest test-wal-writer-commits-catalog-and-pages-together
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*backend* (make-backend :xid 44))
              (*transaction-relation-replacements* (make-hash-table :test #'eq))
              (*wal-catalog-flush-generation* 0)
              (old-node 7318)
              (new-node 7319)
              (catalog (wal-encode-catalog-payload (string->bytes "new") (list old-node)))
              (types nil)
              (callback-end nil))
         (ensure-directories-exist (catalog-path))
         (unwind-protect
              (progn
                (smgr-create old-node)
                (buf-extend old-node (page-init (make-page)))
                (transaction-replace-relation new-node)
                (buf-extend new-node (page-init (make-page)))
                (let ((end (wal-commit-transaction 44 (lambda (end) (setf callback-end end))
                                                   :source-id nil :local-durability :async
                                                   :terminal-durable-function
                                                   (lambda (end)
                                                     (rove:ok (= end *wal-durable-lsn*))
                                                     (rove:ok (not (probe-file (relation-file-path new-node))))
                                                     (rove:ok (probe-file (relation-file-path old-node))))
                                                   :catalog-payload catalog :catalog-create-nodes (list new-node))))
                  (rove:ok (= end callback-end *wal-durable-lsn*))
                  (rove:ok (= +clog-committed+ (clog-get 44)))
                  (rove:ok (equal "new" (uiop:read-file-string (catalog-path))))
                  (rove:ok (not (probe-file (relation-file-path old-node))))
                  (rove:ok (not (probe-file (relation-file-path old-node :visibility))))
                  (rove:ok (= 1 (smgr-nblocks new-node)))
                  (wal-scan (lambda (record)
                              (push (wal-record-type record) types)
                              (when (= (wal-record-end record) end)
                                (rove:ok (= 44 (wal-record-xid record)))
                                (rove:ok (integerp (wal-record-commit-timestamp record))))))
                  (rove:ok (equal (subseq types 0 3)
                                  (list +wal-record-catalog-transaction-commit+
                                        +wal-record-catalog-chunk+ +wal-record-pages+)))))
           (discard-transaction-replacements *backend*))))))

(rove:deftest test-logical-scans-require-a-complete-catalog-transaction-prefix
    (let* ((catalog (wal-encode-catalog-payload (string->bytes "new") nil))
           (marker (make-wal-record :type +wal-record-batch-start+ :xid 0 :start 0 :payload #()))
           (chunk (make-wal-record :type +wal-record-catalog-chunk+ :xid 0
                                   :payload (wal-encode-catalog-chunk-payload catalog 0 1)))
           (terminal (make-wal-record :type +wal-record-catalog-transaction-commit+ :xid 44
                                      :end 200 :payload (wal-encode-catalog-transaction-commit 95 catalog)))
           (reader (make-logical-reader-state :database-oid 1))
           (progress (make-logical-slot-startup-progress nil))
           (*wal-recovery-reservation-batch-clean-p* nil))
      (labels ((accept-startup (record) (logical-slot-startup-accept-record progress record :ordinary))
               (rejects-p (function)
                 (handler-case (progn (funcall function) nil)
                   (error () t))))
        (wal-logical-reader-start-batch reader)
        (accept-startup marker)
        (rove:ok (rejects-p (lambda () (wal-logical-reader-finish-batch reader terminal))))
        (rove:ok (rejects-p (lambda () (accept-startup terminal))))
        (wal-logical-reader-note-catalog-chunk reader chunk)
        (accept-startup chunk)
        (wal-logical-reader-finish-batch reader terminal)
        (accept-startup terminal)
        (rove:ok (not (logical-reader-state-batch-open-p reader)))
        (rove:ok (null (logical-slot-startup-progress-batch-start progress))))))

(rove:deftest test-wal-catalog-transaction-applies-only-at-commit
    (call-with-pending-clog-test
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*query-temp-directory* *pgdata*)
              (*wal-checkpoint-lsn* 0)
              (old-node 7318)
              (new-node 7319)
              (xid 44)
              (cursor 0)
              (catalog (wal-encode-catalog-payload (string->bytes "new") (list old-node)))
              (terminal (wal-encode-catalog-transaction-commit -19 catalog)))
         (ensure-directories-exist (merge-pathnames "base/" *pgdata*))
         (ensure-directories-exist (catalog-path))
         (unwind-protect
              (progn
                (smgr-create old-node)
                (wal-apply-catalog-image nil (string->bytes "old"))
                (with-wal-replay-staging ()
                  (flet ((replay (type xid payload)
                           (let ((end (+ cursor +wal-header-size+ (length payload))))
                             (wal-replay-record (make-wal-record :version +wal-version+ :type type
                                                                 :xid xid :start cursor :end end
                                                                 :payload payload))
                             (setf cursor end))))
                    (replay +wal-record-batch-start+ 0 #())
                    (replay +wal-record-relation-reset+ xid (wal-encode-relation-reset new-node :main))
                    (let* ((image (make-wal-page-image :relfilenode new-node :block 0
                                                       :page (page-init (make-page))))
                           (length (wal-page-payload-length (list image))))
                      (replay +wal-record-pages+ 0
                              (wal-encode-page-images (list image) (+ cursor +wal-header-size+ length))))
                    (replay +wal-record-catalog-chunk+ 0 (wal-encode-catalog-chunk-payload catalog 0 1))
                    (rove:ok (equal "old" (uiop:read-file-string (catalog-path))))
                    (rove:ok (probe-file (relation-file-path old-node)))
                    (rove:ok (not (probe-file (relation-file-path new-node))))
                    (rove:ok (= +clog-in-progress+ (clog-get xid)))
                    (rove:ok (handler-case
                                 (progn (replay +wal-record-catalog-transaction-commit+ 45 terminal) nil)
                               (error () t))
                             "a mismatched reset must fail before applying the batch")
                    (replay +wal-record-catalog-transaction-commit+ xid terminal)
                    (rove:ok (equal "new" (uiop:read-file-string (catalog-path))))
                    (rove:ok (not (probe-file (relation-file-path old-node))))
                    (rove:ok (= 1 (smgr-nblocks new-node)))
                    (rove:ok (= +clog-committed+ (clog-get xid)))
                    (rove:ok (equal (list 1 (length catalog) -19)
                                    (multiple-value-list (wal-decode-catalog-transaction-commit terminal)))))))
           (smgr-close-all))))))

(rove:deftest test-wal-relation-reset-batches
    (let* ((directory (merge-pathnames
                       (format nil "pg-reset-redo-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*pgdata* directory)
           (*query-temp-directory* directory)
           (*relation-streams* (make-hash-table :test #'equal))
           (original (page-init (make-page)))
           (replacement (page-init (make-page)))
           (clog-set (symbol-function 'clog-set))
           (committed nil))
      (ensure-directories-exist (merge-pathnames "base/" directory))
      (setf (aref original 100) 42 (aref replacement 100) 99)
      (unwind-protect
           (progn
             (setf (symbol-function 'clog-set)
                   (lambda (xid status)
                     (push (list xid status (smgr-nblocks 7311)
                                 (aref (smgr-read 7311 0) 100))
                           committed)))
             (smgr-create 7311)
             (dolist (spool-p '(nil t))
               (smgr-reset-fork 7311 :main)
               (smgr-write 7311 0 original)
               (smgr-write 7311 1 original)
               (let ((*wal-recovery-page-spool-enabled* spool-p)
                     (*wal-checkpoint-lsn* 0)
                     (cursor 0))
                 (with-wal-replay-staging ()
                   (flet ((record (type xid payload)
                            (prog1 (make-wal-record :version 8 :type type :xid xid
                                                    :start cursor
                                                    :end (+ cursor +wal-header-size+ (length payload))
                                                    :payload payload)
                              (incf cursor (+ +wal-header-size+ (length payload))))))
                     (wal-replay-record (record +wal-record-batch-start+ 0 #()))
                     (wal-replay-record (record +wal-record-relation-reset+ 44
                                                (wal-encode-relation-reset 7311 :main)))
                     (rove:ok (= 2 (smgr-nblocks 7311)) "an unterminated reset changes no storage")
                     (rove:ok (handler-case
                                  (progn (wal-check-batch-logical-terminal :other nil *wal-recovery-relation-resets* nil nil) nil)
                                (error () t))
                              "a reset cannot attach to a maintenance or catalog terminal")
                     (rove:ok (handler-case
                                  (progn (wal-check-batch-logical-terminal :commit 45 *wal-recovery-relation-resets* nil nil) nil)
                                (error () t))
                              "a reset belongs to its exact committing transaction")
                     ;; A new batch discards a reset left by a crashed transaction.
                     (wal-replay-record (record +wal-record-batch-start+ 0 #()))
                     (wal-replay-record (record +wal-record-commit+ 45
                                                (wal-encode-commit-timestamp 0)))
                     (rove:ok (= 2 (smgr-nblocks 7311)) "a new batch drops incomplete reset work")
                     (wal-replay-record (record +wal-record-batch-start+ 0 #()))
                     (wal-replay-record (record +wal-record-relation-reset+ 44
                                                (wal-encode-relation-reset 7311 :main)))
                     (let* ((image (make-wal-page-image :relfilenode 7311 :block 0
                                                        :page (copy-seq replacement)))
                            (length (wal-page-payload-length (list image)))
                            (payload (wal-encode-page-images
                                      (list image) (+ cursor +wal-header-size+ length))))
                       (wal-replay-record (record +wal-record-pages+ 0 payload)))
                     (rove:ok (handler-case
                                  (progn
                                    (wal-recovery-stage-relation-reset
                                     (record +wal-record-relation-reset+ 44
                                             (wal-encode-relation-reset 7311 :visibility)))
                                    nil)
                                (error () t))
                              "reset records cannot follow page images")
                     (wal-replay-record (record +wal-record-commit+ 44
                                                (wal-encode-commit-timestamp 0)))
                     (rove:ok (= 1 (smgr-nblocks 7311)))
                     (rove:ok (= 99 (aref (smgr-read 7311 0) 100)))
                     (rove:ok (null (smgr-read 7311 1)))
                     (smgr-fsync-all)
                     (smgr-forget 7311)
                     (rove:ok (= 1 (smgr-nblocks 7311)) "reset survives closing buffered streams")))))
             (rove:ok (equal (reverse committed)
                             '((45 1 2 42) (44 1 1 99)
                               (45 1 2 42) (44 1 1 99)))
                      "commit status follows storage effects in either staging mode"))
        (setf (symbol-function 'clog-set) clog-set)
        (smgr-close-all)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-relation-reset-rejects-invalid-storage-work
    (let* ((directory (merge-pathnames
                       (format nil "pg-reset-invalid-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*pgdata* directory) (*query-temp-directory* directory)
           (*relation-streams* (make-hash-table :test #'equal))
           (*wal-recovery-page-spool-enabled* t)
           (*logical-capture-memory-bytes* 0)
           (*wal-checkpoint-lsn* 0)
           (original (page-init (make-page)))
           (payload (wal-encode-relation-reset 7312 :main))
           (start (make-wal-record :type +wal-record-batch-start+ :xid 0 :payload #() :end 10))
           (reset (make-wal-record :version 8 :type +wal-record-relation-reset+
                                   :xid 44 :payload payload :end 50)))
      (ensure-directories-exist (merge-pathnames "base/" directory))
      (unwind-protect
           (progn
             (setf (aref original 100) 42)
             (smgr-create 7312)
             (smgr-write 7312 0 original)
             (smgr-write 7312 1 original)
             (dolist (bad (list
                           (make-wal-record :version 8 :xid 44 :payload #(0))
                           (make-wal-record :version 8 :xid 44
                                            :payload (make-array 8 :element-type '(unsigned-byte 8)
                                                                   :initial-element 0))
                           (make-wal-record :version 8 :xid 44
                                            :payload (let ((bytes (copy-seq payload)))
                                                       (wal-set-u32 bytes 4 2) bytes))
                           (make-wal-record :version 8 :xid 0 :payload payload)
                           (make-wal-record :version 7 :xid 44 :payload payload)))
               (rove:ok (handler-case (progn (wal-decode-relation-reset bad) nil) (error () t))))
             (with-wal-replay-staging ()
               (wal-replay-record start)
               (wal-replay-record reset)
               (rove:ok (handler-case (progn (wal-replay-record reset) nil) (error () t))
                        "duplicate resets do not create ambiguous storage work"))
             (with-wal-replay-staging ()
               (wal-replay-record start)
               (wal-replay-record reset)
               (let* ((image (make-wal-page-image :relfilenode 7312 :block 0
                                                  :page (page-init (make-page))))
                      (one (make-wal-record :version 8 :type +wal-record-pages+ :end 100
                                            :payload (wal-encode-page-images (list image) 100)))
                      (two (make-wal-record :version 8 :type +wal-record-pages+ :end 200
                                            :payload (wal-encode-page-images (list image) 200))))
                 (wal-replay-record one)
                 (wal-replay-record two)
                 (let ((file (logical-spool-stream *wal-recovery-page-spool*))
                       (offset (+ 8 12 (length (wal-record-payload one)) 8 12 20)))
                   (finish-output file)
                   (file-position file offset)
                   (write-byte 99 file)
                   (finish-output file))
                 (rove:ok
                  (handler-case
                      (progn
                        (wal-replay-record
                         (make-wal-record :version 8 :type +wal-record-commit+ :xid 44 :end 300
                                          :payload (wal-encode-commit-timestamp 0)))
                        nil)
                    (error (condition) (search "checksum mismatch" (princ-to-string condition))))
                  "all page records validate before a committed reset touches storage")
                 (rove:ok (= 2 (smgr-nblocks 7312)))
                 (rove:ok (= 42 (aref (smgr-read 7312 0) 100)))
                 (rove:ok (= 42 (aref (smgr-read 7312 1) 100))))))
        (smgr-close-all)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))
