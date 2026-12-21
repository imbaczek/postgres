;;;; wal-spool-recovery-tests.lisp -- Page spool corruption, recovery, and cleanup.

(in-package #:pg)

(rove:deftest test-wal-primary-spool-corruption-fails-stop-before-and-after-commit
    (let* ((directory (merge-pathnames
                       (format nil "pg-primary-corrupt-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*pgdata* (merge-pathnames "data/" directory))
           (*clog-stream* nil) (*clog-pending-commits* (make-hash-table :test #'eql))
           (*wal-pending-page-publication-tail* nil)
           (*physical-recovery-failed-p* nil)
           (*wal-transaction-spool-memory-bytes* 0)
           (*wal-ready* t)
           (*wal-end-lsn* 100)
           (*wal-durable-lsn* 100)
           (*wal-pending-page-publication* nil)
           (*wal-output-stream* nil)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*wal-replication-slots* (make-hash-table :test #'equal))
           (*wal-xid-first-lsn* (make-hash-table :test #'eql))
           (*active-xids* nil)
           (names '(wal-append-running-xacts-under-lock wal-append-batch-start
                    wal-next-record-start wal-append-record wal-flush
                    wal-slot-record-xid-commit-under-wal-lock logical-spool-map-events
                    smgr-write wal-fail-stop))
           (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
           (old-map (symbol-function 'logical-spool-map-events)))
      (ensure-directories-exist *pgdata*)
      (clog-init :initialize t)
      (setf (gethash (wal-page-key 7310 0) *wal-page-cache*) (page-init (make-page)))
      (unwind-protect
           (dolist (corrupt-pass '(1 2))
             (let ((*wal-poisoned* nil) (position 100) (calls 0) (records nil)
                                        (flushed nil) (callback nil) (writes 0))
               (setf (symbol-function 'wal-append-running-xacts-under-lock)
                     (lambda (xid) (declare (ignore xid)))
                     (symbol-function 'wal-append-batch-start) (lambda () 100)
                     (symbol-function 'wal-next-record-start)
                     (lambda (length) (declare (ignore length)) position)
                     (symbol-function 'wal-append-record)
                     (lambda (type xid payload &optional (payload-start 0) (payload-end (length payload)) owned-prefix-p)
                       (declare (ignore xid owned-prefix-p))
                       (push type records)
                       (setf *wal-end-lsn*
                             (incf position (+ +wal-header-size+ (- payload-end payload-start)))))
                     (symbol-function 'wal-flush)
                     (lambda () (setf flushed t *wal-durable-lsn* *wal-end-lsn*))
                     (symbol-function 'wal-slot-record-xid-commit-under-wal-lock)
                     (lambda (xid lsn) (declare (ignore xid lsn)))
                     (symbol-function 'smgr-write)
                     (lambda (node block page &optional fork)
                       (declare (ignore node block page fork)) (incf writes))
                     (symbol-function 'wal-fail-stop) (lambda (condition) (error condition))
                     (symbol-function 'logical-spool-map-events)
                     (lambda (spool function &rest options)
                       (incf calls)
                       (when (= calls corrupt-pass)
                         (let ((file (logical-spool-stream spool)))
                           (file-position file (+ 8 +wal-primary-page-spool-prefix-size+ 20))
                           (write-byte 99 file)
                           (finish-output file)))
                       (apply old-map spool function options)))
               (rove:ok (handler-case
                            (progn (wal-commit-transaction 44 (lambda (end) (declare (ignore end)) (setf callback t)) :source-id :fixture-source) nil)
                          (error (condition) (search "checksum mismatch" (princ-to-string condition)))))
               (rove:ok *wal-poisoned*)
               (rove:ok (zerop writes))
               (rove:ok (= (if (= corrupt-pass 1) 1 0)
                           (hash-table-count *wal-page-cache*)))
               (rove:ok (if (= corrupt-pass 2)
                            (and *wal-pending-page-publication*
                                 (= 1 (hash-table-count
                                       (wal-page-publication-pages *wal-pending-page-publication*)))
                                 (not (logical-spool-closed-p
                                       (wal-page-publication-spool *wal-pending-page-publication*))))
                            (null *wal-pending-page-publication*)))
               (rove:ok (eql (= corrupt-pass 2) flushed))
               (rove:ok (eql (= corrupt-pass 2) callback))
               (rove:ok (eql (= corrupt-pass 2)
                             (not (null (member +wal-record-commit+ records)))))
               (rove:ok (eql (= corrupt-pass 1)
                             (null (uiop:directory-files directory))))))
        (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry)))
        (dispose-page-publication-test-owner *wal-pending-page-publication*)
        (when *clog-stream* (close *clog-stream*))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-recovery-page-spool-preflight-and-order
    (let* ((directory (merge-pathnames
                       (format nil "pg-redo-spool-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*query-temp-file-limit-bytes* 0)
           (*logical-capture-memory-bytes* 0)
           (*wal-recovery-page-spool-enabled* t)
           (*wal-checkpoint-lsn* 0)
           (original (symbol-function 'wal-apply-page-images))
           (writes nil)
           (terminal nil)
           (first (make-wal-page-image :relfilenode 7310 :block 3 :page (page-init (make-page))))
           (second (make-wal-page-image :relfilenode 7310 :block 3
                                        :page (let ((page (page-init (make-page))))
                                                (setf (aref page 100) 42) page)))
           (one (make-wal-record :type +wal-record-pages+ :version +wal-version+ :end 100
                                 :payload (wal-encode-page-images (list first) 100)))
           (two (make-wal-record :type +wal-record-pages+ :version +wal-version+ :end 200
                                 :payload (wal-encode-page-images (list second) 200)))
           (start (make-wal-record :type +wal-record-batch-start+ :xid 0 :payload #() :end 10)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-apply-page-images)
                   (lambda (images &key split-p fault-on-first-write)
                     (declare (ignore split-p fault-on-first-write))
                     (dolist (image images)
                       (push (list (wal-page-image-block image)
                                   (aref (wal-page-image-page image) 100)) writes))))
             (with-wal-replay-staging ()
               (wal-replay-record start)
               (wal-replay-record one)
               (wal-replay-record two)
               (rove:ok (null *wal-recovery-page-images*))
               (rove:ok (= 1 (length (uiop:directory-files directory))))
               (wal-replay-finish-batch (lambda () (lambda () (setf terminal t))))
               (rove:ok (equal (nreverse writes) '((3 0) (3 42))))
               (rove:ok terminal)
               (rove:ok (null (uiop:directory-files directory))))
             (setf writes nil terminal nil)
             (with-wal-replay-staging ()
               (wal-replay-record start)
               (wal-replay-record one)
               (wal-replay-record two)
               (let* ((spool *wal-recovery-page-spool*)
                      (file (logical-spool-stream spool))
                      (offset (+ 8 12 (length (wal-record-payload one)) 8 12 20)))
                 (finish-output file)
                 (file-position file offset)
                 (write-byte 99 file)
                 (finish-output file))
               (rove:ok
                (handler-case
                    (progn
                      (wal-replay-finish-batch (lambda () (lambda () (setf terminal t))))
                      nil)
                  (error (condition) (search "checksum mismatch" (princ-to-string condition)))))
               (rove:ok (null writes))
               (rove:ok (null terminal)))
             (rove:ok (null (uiop:directory-files directory))))
        (setf (symbol-function 'wal-apply-page-images) original)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-recovery-page-spool-failure-cleanup
    (let* ((directory (merge-pathnames
                       (format nil "pg-redo-fault-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (*wal-recovery-page-spool-enabled* t)
           (*wal-checkpoint-lsn* 0)
           (original (symbol-function 'wal-apply-page-images))
           (writes nil)
           (image (make-wal-page-image :relfilenode 7310 :block 3 :page (page-init (make-page))))
           (payload (wal-encode-page-images (list image) 100))
           (page (make-wal-record :type +wal-record-pages+ :version +wal-version+ :end 100
                                  :payload payload))
           (bad (make-wal-record :type +wal-record-pages+ :version +wal-version+ :end 200
                                 :payload payload))
           (start (make-wal-record :type +wal-record-batch-start+ :xid 0 :payload #() :end 10)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-apply-page-images)
                   (lambda (images &key split-p fault-on-first-write)
                     (declare (ignore images split-p fault-on-first-write))
                     (setf writes t)))
             (with-wal-replay-staging ()
               (wal-replay-record start)
               (wal-replay-record page)
               (rove:ok (handler-case
                            (progn (wal-replay-finish-batch (lambda () (error "invalid terminal"))) nil)
                          (error (condition) (search "invalid terminal" (princ-to-string condition)))))
               (rove:ok (null writes)))
             (rove:ok (null (uiop:directory-files directory)))
             (with-wal-replay-staging ()
               (wal-replay-record start)
               (wal-replay-record page)
               (rove:ok (handler-case (progn (wal-replay-record bad) nil) (error () t)))
               (rove:ok (null writes)))
             (rove:ok (null (uiop:directory-files directory)))
             (with-wal-replay-staging ()
               (wal-replay-record start)
               (wal-replay-record page)
               (wal-replay-record start)
               (rove:ok (null (uiop:directory-files directory)))
               (wal-replay-finish-batch (lambda () #'values))
               (rove:ok (null writes)))
             (rove:ok (null (uiop:directory-files directory))))
        (setf (symbol-function 'wal-apply-page-images) original)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-recovery-page-spool-replay-fault-cleanup
    (let* ((directory (merge-pathnames
                       (format nil "pg-redo-replay-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (*wal-recovery-page-spool-enabled* t)
           (*wal-checkpoint-lsn* 0)
           (old-map (symbol-function 'logical-spool-map-events))
           (old-apply (symbol-function 'wal-apply-page-images))
           (calls 0) (writes nil) (terminal nil)
           (image (make-wal-page-image :relfilenode 7310 :block 3 :page (page-init (make-page))))
           (page (make-wal-record :type +wal-record-pages+ :version +wal-version+ :end 100
                                  :payload (wal-encode-page-images (list image) 100)))
           (start (make-wal-record :type +wal-record-batch-start+ :xid 0 :payload #() :end 10)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-spool-map-events)
                   (lambda (spool function &rest options)
                     (incf calls)
                     (when (= calls 2) (error "injected replay failure"))
                     (apply old-map spool function options))
                   (symbol-function 'wal-apply-page-images)
                   (lambda (images &key split-p fault-on-first-write)
                     (declare (ignore images split-p fault-on-first-write))
                     (setf writes t)))
             (rove:ok
              (handler-case
                  (with-wal-replay-staging ()
                    (wal-replay-record start)
                    (wal-replay-record page)
                    (wal-replay-finish-batch (lambda () (lambda () (setf terminal t))))
                    nil)
                (error (condition) (search "injected replay failure" (princ-to-string condition)))))
             (rove:ok (= calls 2))
             (rove:ok (null writes))
             (rove:ok (null terminal))
             (rove:ok (null (uiop:directory-files directory))))
        (setf (symbol-function 'logical-spool-map-events) old-map
              (symbol-function 'wal-apply-page-images) old-apply)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-recovery-page-spool-cleanup-failure
    (let* ((directory (merge-pathnames
                       (format nil "pg-redo-cleanup-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*query-temp-pending-cleanups* nil)
           (*logical-capture-memory-bytes* 0)
           (*wal-recovery-page-spool-enabled* t)
           (*wal-checkpoint-lsn* 0)
           (unlink (symbol-function 'unlink-query-temp-file))
           (apply-pages (symbol-function 'wal-apply-page-images))
           (image (make-wal-page-image :relfilenode 7310 :block 3 :page (page-init (make-page))))
           (page (make-wal-record :type +wal-record-pages+ :version +wal-version+ :end 100
                                  :payload (wal-encode-page-images (list image) 100)))
           (start (make-wal-record :type +wal-record-batch-start+ :xid 0 :payload #() :end 10)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-apply-page-images)
                   (lambda (images &key split-p fault-on-first-write)
                     (declare (ignore images split-p fault-on-first-write))))
             (rove:ok
              (handler-case
                  (with-wal-replay-staging ()
                    (wal-replay-record start)
                    (wal-replay-record page)
                    (logical-spool-seal *wal-recovery-page-spool*)
                    (call-with-logical-spool-owner
                     *wal-recovery-page-spool*
                     (lambda ()
                       (finish-query-temp-stream
                        (logical-spool-stream *wal-recovery-page-spool*) t)))
                    (setf (symbol-function 'unlink-query-temp-file)
                          (lambda (path) (declare (ignore path)) (error "injected unlink failure")))
                    (wal-recovery-close-page-spool)
                    nil)
                (error (condition) (search "recovery page spool cleanup failed"
                                           (princ-to-string condition)))))
             (rove:ok (= 1 (getf (query-temp-pending-cleanup-status) :records)))
             (rove:ok (= 1 (length (uiop:directory-files directory))))
             (setf (symbol-function 'unlink-query-temp-file) unlink)
             (retry-pending-query-temp-cleanup)
             (rove:ok (zerop (getf (query-temp-pending-cleanup-status) :records)))
             (rove:ok (null (uiop:directory-files directory))))
        (setf (symbol-function 'unlink-query-temp-file) unlink
              (symbol-function 'wal-apply-page-images) apply-pages)
        (retry-pending-query-temp-cleanup)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-recovery-page-spool-private-namespace-cleanup
    (let* ((directory (merge-pathnames
                       (format nil "pg-redo-namespace-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*pgdata* directory)
           (*query-temp-directory* nil)
           (*query-temp-instance-directory* nil)
           (*query-temp-root-directory* nil)
           (*logical-capture-memory-bytes* 0)
           (*wal-recovery-page-spool-enabled* t)
           (*wal-checkpoint-lsn* 0)
           (apply-pages (symbol-function 'wal-apply-page-images))
           (image (make-wal-page-image :relfilenode 7310 :block 3 :page (page-init (make-page))))
           (page (make-wal-record :type +wal-record-pages+ :version +wal-version+ :end 100
                                  :payload (wal-encode-page-images (list image) 100)))
           (start (make-wal-record :type +wal-record-batch-start+ :xid 0 :payload #() :end 10)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-apply-page-images)
                   (lambda (images &key split-p fault-on-first-write)
                     (declare (ignore images split-p fault-on-first-write))))
             (with-wal-replay-staging ()
               (wal-replay-record start)
               (wal-replay-record page)
               (wal-replay-finish-batch (lambda () #'values))
               (rove:ok (null *wal-recovery-page-spool*)))
             (rove:ok (zerop (getf (query-temp-pending-cleanup-status) :records))))
        (setf (symbol-function 'wal-apply-page-images) apply-pages)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-recovery-page-cleanup-error-still-closes-logical-spool
    (let* ((directory (merge-pathnames
                       (format nil "pg-redo-mixed-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (*wal-recovery-page-spool-enabled* t)
           (*wal-checkpoint-lsn* 0)
           (original (symbol-function 'close-logical-spool))
           (page-spool nil)
           (image (make-wal-page-image :relfilenode 7310 :block 3 :page (page-init (make-page))))
           (page (make-wal-record :type +wal-record-pages+ :version +wal-version+ :end 100
                                  :payload (wal-encode-page-images (list image) 100)))
           (start (make-wal-record :type +wal-record-batch-start+ :xid 0 :payload #() :end 10))
           (event (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values #(1 2 "value"))))
           (part (make-wal-record :type +wal-record-logical-changes+ :xid 88 :end 150
                                  :payload (logical-encode-fragment
                                            0 2 (make-logical-fragment
                                                 :event event :start 0 :end (floor (length event) 2))))))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (rove:ok
              (handler-case
                  (with-wal-replay-staging ()
                    (wal-replay-record start)
                    (wal-replay-record page)
                    (wal-replay-record part)
                    (setf page-spool *wal-recovery-page-spool*)
                    (rove:ok (= 2 (length (uiop:directory-files directory))))
                    (setf (symbol-function 'close-logical-spool)
                          (lambda (spool)
                            (if (eq spool page-spool)
                                (error "injected page close failure")
                                (funcall original spool))))
                    nil)
                (error (condition) (search "injected page close failure" (princ-to-string condition)))))
             (rove:ok (= 1 (length (uiop:directory-files directory)))))
        (setf (symbol-function 'close-logical-spool) original)
        (when page-spool (close-logical-spool page-spool))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-recovery-page-late-corruption-restarts-cleanly
    (let* ((directory (merge-pathnames
                       (format nil "pg-redo-retry-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (*wal-recovery-page-spool-enabled* t)
           (*wal-checkpoint-lsn* 0)
           (old-map (symbol-function 'logical-spool-map-events))
           (old-apply (symbol-function 'wal-apply-page-images))
           (calls 0) (writes nil) (terminal nil)
           (first (make-wal-page-image :relfilenode 7310 :block 3 :page (page-init (make-page))))
           (second (make-wal-page-image :relfilenode 7310 :block 4 :page (page-init (make-page))))
           (one (make-wal-record :type +wal-record-pages+ :version +wal-version+ :end 100
                                 :payload (wal-encode-page-images (list first) 100)))
           (two (make-wal-record :type +wal-record-pages+ :version +wal-version+ :end 200
                                 :payload (wal-encode-page-images (list second) 200)))
           (start (make-wal-record :type +wal-record-batch-start+ :xid 0 :payload #() :end 10)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-apply-page-images)
                   (lambda (images &key split-p fault-on-first-write)
                     (declare (ignore split-p fault-on-first-write))
                     (dolist (image images) (push (wal-page-image-block image) writes)))
                   (symbol-function 'logical-spool-map-events)
                   (lambda (spool function &rest options)
                     (incf calls)
                     (when (= calls 2)
                       (let ((file (logical-spool-stream spool)))
                         (file-position file (+ 8 12 (length (wal-record-payload one)) 8 12 20))
                         (write-byte 99 file)
                         (finish-output file)))
                     (apply old-map spool function options)))
             (rove:ok
              (handler-case
                  (with-wal-replay-staging ()
                    (wal-replay-record start)
                    (wal-replay-record one)
                    (wal-replay-record two)
                    (wal-replay-finish-batch (lambda () (lambda () (setf terminal t))))
                    nil)
                (error (condition) (search "checksum mismatch" (princ-to-string condition)))))
             (rove:ok (equal writes '(3)))
             (rove:ok (null terminal))
             (rove:ok (null (uiop:directory-files directory)))
             (setf (symbol-function 'logical-spool-map-events) old-map
                   writes nil)
             (with-wal-replay-staging ()
               (wal-replay-record start)
               (wal-replay-record one)
               (wal-replay-record two)
               (wal-replay-finish-batch (lambda () (lambda () (setf terminal t)))))
             (rove:ok (equal (nreverse writes) '(3 4)))
             (rove:ok terminal)
             (rove:ok (null (uiop:directory-files directory))))
        (setf (symbol-function 'logical-spool-map-events) old-map
              (symbol-function 'wal-apply-page-images) old-apply)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-with-wal-critical-validation-errors-do-not-poison
    (let ((*wal-poisoned* nil))
      (rove:ok (handler-case
                   (progn
                     (with-wal-critical
                       (wal-invalid-input "invalid test input"))
                     nil)
                 (wal-input-validation-error () t))
               "WAL input validation errors propagate through the critical macro")
      (rove:ok (not *wal-poisoned*)
               "WAL input validation errors do not poison the critical section")
      (rove:ok (eq :healthy
                   (with-wal-critical :healthy))
               "the critical macro releases its lock after an input validation error")))

(rove:deftest wal-critical-fences-validation-after-poisoning
    (let* ((*wal-poisoned* nil)
           (original (handler-case (wal-invalid-input "publication validation after I/O")
                       (wal-input-validation-error (condition) condition)))
           (stop (symbol-function 'wal-fail-stop))
           (fenced nil) (outside nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-fail-stop)
                   (lambda (condition)
                     (setf fenced condition
                           outside (not (sb-thread:holding-mutex-p *wal-lock*)))
                     (error condition)))
             (rove:ok (eq original
                          (handler-case
                              (with-wal-critical
                                (setf *wal-poisoned* t)
                                (error original))
                            (wal-input-validation-error (condition) condition))))
             (rove:ok (eq original fenced))
             (rove:ok outside)
             (rove:ok *wal-poisoned*))
        (setf (symbol-function 'wal-fail-stop) stop))))

(rove:deftest test-wal-drop-missing-slot-does-not-poison-wal
    (let ((*wal-ready* t)
          (*wal-poisoned* nil)
          (*wal-replication-slots* (make-hash-table :test #'equal)))
      (rove:ok (handler-case
                   (progn (wal-drop-replication-slot "missing_slot") nil)
                 (error () t))
               "dropping a missing slot reports an error")
      (rove:ok (not *wal-poisoned*)
               "a missing slot does not poison WAL or request fail-stop shutdown")))
