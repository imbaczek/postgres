;;;; wal-catalog-storage-tests.lisp -- Catalog publication and transactional relation storage.

(in-package #:pg)

(rove:deftest atomic-images-sync-small-writes-and-preserve-explicit-barriers
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((target (merge-pathnames "image.dat" *pgdata*))
              (temporary (merge-pathnames "image.tmp" *pgdata*))
              (open-file (symbol-function 'port-open-file))
              (modes nil) (fail-write nil) (failed-fd nil)
              (synced nil))
         (unwind-protect
              (progn
                (setf (symbol-function 'port-open-file)
                      (lambda (path flags &rest options)
                        (let* ((stage (equal path (namestring temporary)))
                               ;; A read-only staging fd makes the actual pwrite fail.
                               (fd (apply open-file path
                                          (if (and stage fail-write)
                                              (logandc2 flags sb-posix:o-wronly)
                                              flags)
                                          options)))
                          (when stage
                            (when fail-write (setf failed-fd fd))
                            (push (= sb-posix:o-sync
                                     (logand sb-posix:o-sync (sb-posix:fcntl fd sb-posix:f-getfl)))
                                  modes))
                          fd)))
                (atomic-replace-file target temporary *pgdata* #(1 2))
                (rove:ok (equalp #(1 2) (read-bounded-regular-file target 2)))
                (setf fail-write t)
                (rove:ok (handler-case
                             (progn (atomic-replace-file target temporary *pgdata* #(9)) nil)
                           (simple-error (e) (search "positional file write failed" (princ-to-string e)))))
                (setf fail-write nil)
                (rove:ok (handler-case (progn (sb-posix:fcntl failed-fd sb-posix:f-getfl) nil)
                           (sb-posix:syscall-error (e) (= sb-posix:ebadf (sb-posix:syscall-errno e)))))
                (rove:ok (not (probe-file temporary)))
                (rove:ok (equalp #(1 2) (read-bounded-regular-file target 2)))
                (dolist (size (list +blcksz+ (1+ +blcksz+)))
                  (let ((bytes (make-array size :element-type '(unsigned-byte 8) :initial-element 13)))
                    (atomic-replace-file target temporary *pgdata* bytes)
                    (rove:ok (equalp bytes (read-bounded-regular-file target size)))))
                (atomic-replace-file target temporary *pgdata* #())
                (atomic-replace-file target temporary *pgdata* (lambda (s) (write-string "a" s)))
                (atomic-replace-file (merge-pathnames "image.slot" *pgdata*) temporary *pgdata* #(3))
                (atomic-replace-file target temporary *pgdata* #(4)
                                     :fsync-function (lambda (fd) (sb-posix:fsync fd) (setf synced t))
                                     :before-rename (lambda () (rove:ok synced))))
           (setf (symbol-function 'port-open-file) open-file))
         (rove:ok (equal (reverse modes) '(t t t nil nil nil nil nil)))))))

(rove:deftest atomic-image-replacement-owns-only-its-staging-inode
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((directory (merge-pathnames "global/nested/" *pgdata*))
              (target (merge-pathnames "image.dat" directory))
              (temporary (merge-pathnames "image.tmp" directory))
              (initial (string->bytes "published")))
         (wal-atomic-write-bytes target initial :mode #o600)
         (rove:ok (= #o600 (logand #o777 (sb-posix:stat-mode (sb-posix:stat target)))))
         ;; A stale staging name must never cause a write into the old target.
         (sb-posix:link target temporary)
         (rove:ok
          (eq :stopped
              (catch 'stop
                (atomic-replace-file
                 target temporary directory #(1 2)
                 :fsync-function
                 (lambda (fd)
                   (declare (ignore fd))
                   (rove:ok (equalp initial (read-bounded-regular-file target 32)))
                   (rove:ok (equalp #(1 2) (read-bounded-regular-file temporary 32)))
                   (throw 'stop :stopped))))))
         (rove:ok (not (probe-file temporary)))
         (rove:ok (equalp initial (read-bounded-regular-file target 32)))
         (sb-posix:symlink (namestring target) (namestring temporary))
         (rove:ok (rove:signals (wal-atomic-write-bytes target #(3)) 'sb-posix:syscall-error))
         (rove:ok (rove:signals
                   (with-atomic-output (stream target temporary directory)
                     (write-string "invalid" stream))
                   'sb-posix:syscall-error))
         (rove:ok (sb-posix:s-islnk (sb-posix:stat-mode (sb-posix:lstat temporary))))
         (rove:ok (equalp initial (read-bounded-regular-file target 32)))
         (sb-posix:unlink temporary)
         (wal-atomic-write-bytes target #())
         (rove:ok (zerop (sb-posix:stat-size (sb-posix:stat target))))))))

(rove:deftest atomic-staging-interrupt-aborts-either-writer
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((target (merge-pathnames "image.dat" *pgdata*))
             (temporary (merge-pathnames "image.tmp" *pgdata*)))
         (wal-atomic-write-bytes target (string->bytes "old"))
         (dolist (contents (list (string->bytes "new")
                                 (lambda (stream) (write-string "new" stream))))
           (let ((descriptor nil) (renamed nil))
             (rove:ok
              (eq :interrupted
                  (catch 'stop
                    (atomic-replace-file
                     target temporary *pgdata* contents
                     :fsync-function
                     (lambda (fd)
                       (setf descriptor fd)
                       (sb-thread:interrupt-thread
                        sb-thread:*current-thread* (lambda () (throw 'stop :interrupted))))
                     :after-rename (lambda () (setf renamed t))))))
             (rove:ok (not renamed))
             (rove:ok (and descriptor
                           (handler-case (progn (sb-posix:fstat descriptor) nil)
                             (sb-posix:syscall-error (e)
                               (= (sb-posix:syscall-errno e) sb-posix:ebadf)))))
             (rove:ok (not (probe-file temporary)))
             (rove:ok (string= "old" (uiop:read-file-string target)))))))))

(rove:deftest atomic-replacement-retires-its-temporary-name-at-rename
    (let* ((root (uiop:ensure-directory-pathname
                  (sb-posix:mkdtemp
                   (namestring (merge-pathnames "atomic-replace-XXXXXX" (uiop:temporary-directory))))))
           (directory (merge-pathnames "global/" root))
           (target (merge-pathnames "control.dat" directory))
           (temporary (merge-pathnames "control.tmp" directory)))
      (unwind-protect
           (progn
             ;; The first write must create the missing parent.
             (with-atomic-output (out target temporary directory)
               (write-string "old" out))
             (rove:ok (string= "old" (uiop:read-file-string target)))
             (rove:ok (not (probe-file temporary)))
             (catch 'stop-before-rename
               (with-atomic-output (out target temporary directory
                                        :before-rename (lambda () (throw 'stop-before-rename nil)))
                 (write-string "unpublished" out)))
             (rove:ok (string= "old" (uiop:read-file-string target)))
             (rove:ok (not (probe-file temporary)))
             (catch 'stop-in-hook
               (with-atomic-output
                   (out target temporary directory
                        :after-rename
                        (lambda ()
                          (with-open-file (other temporary :direction :output :if-exists :error)
                            (write-string "next" other))
                          (throw 'stop-in-hook nil)))
                 (write-string "hook" out)))
             (rove:ok (string= "hook" (uiop:read-file-string target)))
             (rove:ok (and (probe-file temporary)
                           (string= "next" (uiop:read-file-string temporary))))
             (delete-file temporary)
             (let ((result
                     (catch 'stop-after-rename
                       (with-atomic-output
                           (out target temporary directory
                                :rename-function
                                (lambda (from to)
                                  (sb-posix:rename from to)
                                  (with-open-file (other temporary :direction :output :if-exists :error)
                                    (write-string "next" other))
                                  (sb-thread:interrupt-thread
                                   sb-thread:*current-thread*
                                   (lambda () (throw 'stop-after-rename :interrupted)))))
                         (write-string "published" out)))))
               (rove:ok (eq :interrupted result)))
             (rove:ok (string= "published" (uiop:read-file-string target)))
             (rove:ok (and (probe-file temporary)
                           (string= "next" (uiop:read-file-string temporary)))))
        (uiop:delete-directory-tree root :validate t))))

(rove:deftest detached-index-reservations-survive-failure-and-restart
    (let* ((*pgdata* (uiop:ensure-directory-pathname
                      (sb-posix:mkdtemp
                       (namestring (merge-pathnames "index-oid-XXXXXX" (uiop:temporary-directory))))))
           (*catalog* (make-catalog))
           (*backend* nil)
           (*wal-ready* nil)
           (*wal-catalog-flush-generation* 0)
           (*catalog-durable-generation* 0)
           (*catalog-oldest-relfrozenxid* nil)
           (*catalog-earliest-table-freeze-deadline* nil)
           (*index-oid-reservation* nil))
      (unwind-protect
           (with-write-catalog-locks
             (let* ((first (allocate-detached-index-oid))
                    (end (catalog-next-oid (load-catalog))))
               (rove:ok (> end (1+ first)))
               (rove:ok (= end (allocate-oid)))
               (rove:ok (= (1+ first) (allocate-detached-index-oid)))
               (rove:ok (= 1 *catalog-durable-generation*))
               (rove:ok (loop for expected from (+ first 2) below end
                              always (= expected (allocate-detached-index-oid))))
               (let ((*catalog-rename-function*
                       (lambda (from to)
                         (declare (ignore from to))
                         (error "injected reservation failure"))))
                 (rove:ok (rove:signals (allocate-detached-index-oid) 'error)))
               (rove:ok (= end (catalog-next-oid (load-catalog))))
               (let ((retry (catalog-next-oid *catalog*)))
                 (rove:ok (> retry (1+ end)))
                 (rove:ok (= retry (allocate-detached-index-oid))))
               (let* ((*catalog* (load-catalog))
                      (floor (catalog-next-oid *catalog*)))
                 (rove:ok (= floor (allocate-detached-index-oid))))
               (let ((*catalog* (make-catalog :next-oid (- #xffffffff 2))))
                 (rove:ok (= (- #xffffffff 2) (allocate-detached-index-oid)))
                 (rove:ok (= #xffffffff (catalog-next-oid (load-catalog))))
                 (rove:ok (= (1- #xffffffff) (allocate-detached-index-oid)))
                 (rove:ok (rove:signals (allocate-detached-index-oid) 'pg-error)))))
        (uiop:delete-directory-tree *pgdata* :validate t))))

(rove:deftest test-truncate-replacement-without-wal
    (with-test-wal-env ()
      (let* ((directory (merge-pathnames
                         (format nil "pg-truncate-no-wal-~d-~d/" (sb-posix:getpid) (random 1000000))
                         (uiop:temporary-directory)))
             (*pgdata* directory)
             (*query-temp-directory* directory)
             (*wal-poisoned* nil)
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
               (rove:ok (buf-has-at-least-nblocks-p 7310 2))
               (let ((*wal-ready* t)
                     (*wal-page-cache* (make-hash-table :test #'equal)))
                 (setf (gethash (wal-page-key 7310 4 :main) *wal-page-cache*) t)
                 (rove:ok (buf-has-at-least-nblocks-p 7310 5))
                 (rove:ok (buf-has-at-least-nblocks-p 7310 4)
                          "a higher staged block still establishes the visible extent")
                 (rove:ok (not (buf-has-at-least-nblocks-p 7310 6))))
               (transaction-replace-relation 7310)
               (rove:ok (zerop (buf-nblocks 7310)))
               (rove:ok (not (buf-has-at-least-nblocks-p 7310 2)))
               (buf-extend 7310 replacement)
               (let ((*backend* (make-backend :xid 45)))
                 (rove:ok (= 42 (aref (buf-read 7310 0) 100)))
                 (unwind-protect
                      (progn
                        (transaction-replace-relation 7310)
                        (rove:ok (zerop (buf-nblocks 7310))))
                   (discard-transaction-replacements *backend*)))
               (rove:ok (buf-has-at-least-nblocks-p 7310 1))
               (rove:ok (not (buf-has-at-least-nblocks-p 7310 2)))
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
          (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))))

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
              (*btree-relation-locks* (make-hash-table :test #'eql))
              (*catalog-publication-buffer* nil)
              (nested-size nil)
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
                   (rove:ok (member 44 *active-xids*))
                   ;; WAL is durable but the file writer still needs its borrowed payload.
                   (setf nested-size (length *catalog-publication-buffer*))
                   (with-catalog-publication-buffer (allocate)
                     (fill (allocate nested-size) 37)))
                 nil)
                (rove:ok installed)
                (rove:ok (plusp nested-size))
                (rove:ok (string= (bytes->string (catalog-image-bytes))
                                  (uiop:read-file-string (catalog-path)))))
           (discard-transaction-replacements *backend*))))))

(rove:deftest current-wal-write-excludes-buffered-wal
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*wal-explicit-write-frontier* nil)
              (output (sb-thread:with-mutex (*wal-lock*) (wal-open-output 0)))
              (small (make-array 3 :element-type '(unsigned-byte 8))))
         (write-sequence small output)
         (incf *wal-end-lsn* (length small))
         (rove:ok (= (sql-current-wal-insert-lsn) 3))
         (rove:ok (zerop (sql-current-wal-lsn)))
         (finish-output output)
         (rove:ok (= (sql-current-wal-lsn) 3))
         (rove:ok (zerop (sql-current-wal-flush-lsn)))
         (let ((bytes (make-array 65536 :element-type '(unsigned-byte 8))))
           (write-sequence bytes output)
           (incf *wal-end-lsn* (length bytes))
           (rove:ok (<= 4 (sql-current-wal-lsn) *wal-end-lsn*))
           (rove:ok (zerop (sql-current-wal-flush-lsn))))
         (let* ((previous-end *wal-end-lsn*)
                (next-output (sb-thread:with-mutex (*wal-lock*) (wal-open-output 1))))
           (write-sequence small next-output)
           (setf *wal-end-lsn* (+ +wal-segment-size+ (length small)))
           (rove:ok (= (sql-current-wal-lsn) previous-end))
           (finish-output next-output)
           (rove:ok (= (sql-current-wal-lsn) *wal-end-lsn*)))))))

(rove:deftest standalone-catalog-segment-boundaries
    (dolist (extra '(0 1))
      (call-with-queued-clog-test
       (lambda ()
         (let* ((*wal-catalog-flush-generation* 0)
                (*wal-pending-deletes* nil)
                ;; The count, one node and the image length occupy three uint32 fields.
                (size (+ extra (- +wal-segment-size+ +wal-header-size+ 12)))
                (image (make-array size :element-type '(unsigned-byte 8) :initial-element 83))
                (node 7310)
                (seen nil)
                (applied nil)
                (last-end nil)
                (terminal nil))
           (rove:ok (probe-file (relation-file-path node)))
           (setf terminal (wal-commit-catalog image (lambda (bytes) (setf applied bytes))
                                              :relation-deletes (list node)))
           (rove:ok (= size (length applied)))
           (rove:ok (null (position 83 applied :test-not #'eql)))
           (rove:ok (not (probe-file (relation-file-path node))))
           (wal-scan (lambda (record)
                       (push (wal-record-type record) seen)
                       (setf last-end (wal-record-end record))))
           (rove:ok (= terminal *wal-durable-lsn* last-end))
           (rove:ok (equal seen
                           (if (zerop extra)
                               (list +wal-record-catalog+ +wal-record-batch-start+)
                               (list +wal-record-catalog-commit+ +wal-record-catalog-chunk+
                                     +wal-record-catalog-chunk+ +wal-record-batch-start+)))))))))

(rove:deftest test-wal-writer-commits-catalog-and-pages-together
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*backend* (make-backend :xid 44))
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
                            (prog1 (make-wal-record :version +wal-version+ :type type :xid xid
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

#+linux
(rove:deftest smgr-deferred-toast-pages-preserve-reset-and-incarnation-order
    (let* ((directory (merge-pathnames
                       (format nil "pg-deferred-toast-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*pgdata* directory)
           (*relation-streams* (make-hash-table :test #'equal))
           (*smgr-deferred-page-owner* nil)
           (*wal-control-metadata* (list :page-checksum-version 1))
           (node 7312)
           (incarnation (gensym))
           (original (page-init (make-page))))
      (ensure-directories-exist (merge-pathnames "base/" directory))
      (unwind-protect
           (progn
             (page-add-item original (make-array 20 :element-type '(unsigned-byte 8)
                                                    :initial-element 17))
             (smgr-create node)
             (dotimes (block 4)
               (wal-stamp-page original 301 node block)
               (smgr-write node block original))
             (wal-stamp-page original 301 node 0)
             (let* ((owner (smgr-begin-deferred-pages node incarnation))
                    (*smgr-deferred-write-owner* owner)
                    (pruned (copy-seq original))
                    (successor (page-init (make-page))))
               (page-mark-dead pruned 1)
               (page-compact pruned)
               (wal-stamp-page pruned 302 node 0)
               (wal-stamp-page successor 303 node 0)
               (rove:ok (null (smgr-begin-deferred-pages node incarnation)))
               (smgr-write node 0 pruned)
               (rove:ok (equalp (smgr-read node 0) original))
               (let ((held (smgr-read-wal-visible node 0 :main incarnation)))
                 (rove:ok (equalp held pruned))
                 (smgr-write-page-run node 0 :main successor 1)
                 (rove:ok (zerop (smgr-deferred-page-owner-prefix-bytes owner)))
                 (rove:ok (equalp held pruned))
                 (rove:ok (equalp (smgr-read-wal-visible node 0 :main incarnation) successor)))
               (let ((expected (make-array 4)))
                 (dotimes (block 4)
                   (let ((image (copy-seq pruned)))
                     (wal-stamp-page image (+ 304 block) node block)
                     (setf (aref expected block) image)
                     (smgr-write node block image)))
                 (rove:ok (= (hash-table-count (smgr-deferred-page-owner-images owner)) 4))
                 (smgr-settle-deferred-pages)
                 (rove:ok (zerop (smgr-deferred-page-owner-prefix-bytes owner)))
                 (rove:ok (loop for image across expected
                                for block from 0
                                always (equalp (smgr-read node block) image))))
               (rove:ok (null *smgr-deferred-page-owner*))
               (let* ((new-incarnation (gensym))
                      (new-owner (smgr-begin-deferred-pages node new-incarnation))
                      (*smgr-deferred-write-owner* new-owner))
                 (smgr-finish-deferred-pages owner)
                 (rove:ok (eq new-owner *smgr-deferred-page-owner*))
                 (smgr-write node 0 pruned)
                 (smgr-reset-fork node :main)
                 (rove:ok (null *smgr-deferred-page-owner*))
                 (rove:ok (zerop (smgr-nblocks node)))
                 (smgr-write node 0 successor)
                 (smgr-finish-deferred-pages new-owner)
                 (rove:ok (equalp (smgr-read-wal-visible node 0 :main new-incarnation) successor)))))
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
           (reset (make-wal-record :version +wal-version+ :type +wal-record-relation-reset+
                                   :xid 44 :payload payload :end 50)))
      (ensure-directories-exist (merge-pathnames "base/" directory))
      (unwind-protect
           (progn
             (setf (aref original 100) 42)
             (smgr-create 7312)
             (smgr-write 7312 0 original)
             (smgr-write 7312 1 original)
             (dolist (bad (list
                           (make-wal-record :version +wal-version+ :xid 44 :payload #(0))
                           (make-wal-record :version +wal-version+ :xid 44
                                            :payload (make-array 8 :element-type '(unsigned-byte 8)
                                                                   :initial-element 0))
                           (make-wal-record :version +wal-version+ :xid 44
                                            :payload (let ((bytes (copy-seq payload)))
                                                       (wal-set-u32 bytes 4 2) bytes))
                           (make-wal-record :version +wal-version+ :xid 0 :payload payload)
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
                      (one (make-wal-record :version +wal-version+ :type +wal-record-pages+ :end 100
                                            :payload (wal-encode-page-images (list image) 100)))
                      (two (make-wal-record :version +wal-version+ :type +wal-record-pages+ :end 200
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
                         (make-wal-record :version +wal-version+ :type +wal-record-commit+ :xid 44 :end 300
                                          :payload (wal-encode-commit-timestamp 0)))
                        nil)
                    (error (condition) (search "checksum mismatch" (princ-to-string condition))))
                  "all page records validate before a committed reset touches storage")
                 (rove:ok (= 2 (smgr-nblocks 7312)))
                 (rove:ok (= 42 (aref (smgr-read 7312 0) 100)))
                 (rove:ok (= 42 (aref (smgr-read 7312 1) 100))))))
        (smgr-close-all)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))
