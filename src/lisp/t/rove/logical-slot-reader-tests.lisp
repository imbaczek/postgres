;;;; logical-slot-reader-tests.lisp -- Retained scan pins and scoped logical readers.

(in-package #:pg)

(rove:deftest test-retained-slot-scan-pins-fixed-horizon
    (let* ((directory (merge-pathnames (format nil "pg-retained-scan-~d-~d/" (sb-posix:getpid) (random 1000000))
                                       (uiop:temporary-directory)))
           (*pgdata* directory)
           (*wal-snapshot-retention-pins* (make-hash-table :test #'eq))
           (*wal-replication-slots* (make-hash-table :test #'equal))
           (*wal-poisoned* nil)
           (owner (list :owner)) (*wal-logical-slot-owner* owner)
           (slot (make-wal-replication-slot :name "scan" :database-oid 7 :restart-lsn 0
                                            :consistent-lsn 0 :confirmed-flush-lsn 0 :active-owner owner))
           (first (wal-encode-record +wal-record-batch-start+ 0 0 #()))
           (end (length first))
           (*wal-durable-lsn* end)
           (second (wal-encode-record +wal-record-commit+ 88 end (wal-encode-commit-timestamp 0))))
      (setf (gethash "scan" *wal-replication-slots*) slot)
      (ensure-directories-exist (wal-segment-path 0))
      (unwind-protect
           (progn
             (with-open-file (out (wal-segment-path 0) :direction :output :element-type '(unsigned-byte 8)
                                                       :if-exists :supersede :if-does-not-exist :create)
               (write-sequence first out))
             (call-with-wal-retained-slot-scan
              "scan" nil nil
              (lambda (scan)
                (rove:ok (= 1 (hash-table-count *wal-snapshot-retention-pins*)))
                (with-open-file (out (wal-segment-path 0) :direction :output :element-type '(unsigned-byte 8)
                                                          :if-exists :append)
                  (write-sequence second out))
                (let ((record (wal-retained-slot-scan-next scan)))
                  (rove:ok (= (wal-record-type record) +wal-record-batch-start+))
                  (rove:ok (= (wal-retained-slot-scan-cursor scan) end)))
                (rove:ok (null (wal-retained-slot-scan-next scan)))))
             (rove:ok (zerop (hash-table-count *wal-snapshot-retention-pins*))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-retained-slot-scan-decodes-outside-wal-lock
    (let* ((directory (merge-pathnames (format nil "pg-retained-unlock-~d-~d/" (sb-posix:getpid) (random 1000000))
                                       (uiop:temporary-directory)))
           (*pgdata* directory) (*wal-snapshot-retention-pins* (make-hash-table :test #'eq))
           (*wal-replication-slots* (make-hash-table :test #'equal)) (*wal-poisoned* nil)
           (owner (list :owner)) (*wal-logical-slot-owner* owner)
           (slot (make-wal-replication-slot :name "scan" :database-oid 7 :restart-lsn 0
                                            :consistent-lsn 0 :confirmed-flush-lsn 0 :active-owner owner))
           (first (wal-encode-record +wal-record-batch-start+ 0 0 #()))
           (end (length first)) (*wal-durable-lsn* end)
           (next (wal-encode-record +wal-record-commit+ 88 end (wal-encode-commit-timestamp 0)))
           (path (wal-segment-path 0)) (lock *wal-lock*)
           (original (symbol-function 'wal-decode-record)) (acquired nil) (thread nil))
      (setf (gethash "scan" *wal-replication-slots*) slot)
      (ensure-directories-exist path)
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                       :if-exists :supersede :if-does-not-exist :create)
               (write-sequence first out))
             (setf (symbol-function 'wal-decode-record)
                   (lambda (bytes lsn)
                     (progn
                       (setf thread (sb-thread:make-thread
                                     (lambda ()
                                       (sb-thread:with-mutex (lock)
                                         (setf acquired t)
                                         (with-open-file (out path :direction :output
                                                                   :element-type '(unsigned-byte 8)
                                                                   :if-exists :append)
                                           (write-sequence next out))))))
                       (sb-ext:with-timeout 5 (sb-thread:join-thread thread))
                       (setf thread nil))
                     (funcall original bytes lsn)))
             (call-with-wal-retained-slot-scan
              "scan" nil nil
              (lambda (scan)
                (rove:ok (wal-retained-slot-scan-next scan))
                (rove:ok acquired)
                (rove:ok (null (wal-retained-slot-scan-next scan)))))
             (rove:ok (zerop (hash-table-count *wal-snapshot-retention-pins*))))
        (unwind-protect
             (when thread
               (ignore-errors (sb-thread:terminate-thread thread))
               (ignore-errors (sb-thread:join-thread thread)))
          (setf (symbol-function 'wal-decode-record) original))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-retained-slot-scan-revalidates-and-releases-pin
    (let* ((*wal-snapshot-retention-pins* (make-hash-table :test #'eq))
           (*wal-replication-slots* (make-hash-table :test #'equal))
           (*wal-poisoned* nil) (*wal-durable-lsn* 0)
           (owner (list :owner)) (*wal-logical-slot-owner* owner)
           (slot (make-wal-replication-slot :name "scan" :database-oid 7 :restart-lsn 0
                                            :consistent-lsn 0 :confirmed-flush-lsn 0 :active-owner owner)))
      (setf (gethash "scan" *wal-replication-slots*) slot)
      (rove:ok (eq :escaped (catch 'leave
                              (call-with-wal-retained-slot-scan "scan" nil nil
                                                                (lambda (scan) (declare (ignore scan)) (throw 'leave :escaped))))))
      (rove:ok (zerop (hash-table-count *wal-snapshot-retention-pins*)))
      (dolist (action '(:lost :replace :owner))
        (setf (wal-replication-slot-wal-status slot) :reserved
              (wal-replication-slot-active-owner slot) owner
              (gethash "scan" *wal-replication-slots*) slot)
        (call-with-wal-retained-slot-scan
         "scan" nil nil
         (lambda (scan)
           (ecase action
             (:lost (setf (wal-replication-slot-wal-status slot) :lost))
             (:replace (setf (gethash "scan" *wal-replication-slots*) (copy-wal-replication-slot slot)))
             (:owner (setf (wal-replication-slot-active-owner slot) (list :new-owner))))
           (rove:ok (handler-case (progn (wal-retained-slot-scan-next scan) nil) (error () t)))))
        (rove:ok (zerop (hash-table-count *wal-snapshot-retention-pins*))))))

(rove:deftest test-retained-slot-scan-corruption-never-repairs
    (let* ((directory (merge-pathnames (format nil "pg-retained-corrupt-~d-~d/" (sb-posix:getpid) (random 1000000))
                                       (uiop:temporary-directory)))
           (*pgdata* directory) (*wal-snapshot-retention-pins* (make-hash-table :test #'eq))
           (*wal-replication-slots* (make-hash-table :test #'equal)) (*wal-poisoned* nil)
           (owner (list :owner)) (*wal-logical-slot-owner* owner)
           (slot (make-wal-replication-slot :name "scan" :database-oid 7 :restart-lsn 0
                                            :consistent-lsn 0 :confirmed-flush-lsn 0 :active-owner owner))
           (bytes (wal-encode-record +wal-record-batch-start+ 0 0 #()))
           (*wal-durable-lsn* (length bytes)))
      (ensure-directories-exist (wal-segment-path 0))
      (setf (gethash "scan" *wal-replication-slots*) slot)
      (unwind-protect
           (dolist (mode '(:crc :short :horizon))
             (let ((data (copy-seq bytes)))
               (when (eq mode :crc) (setf (aref data 28) (logxor 1 (aref data 28))))
               (with-open-file (out (wal-segment-path 0) :direction :output :element-type '(unsigned-byte 8)
                                                         :if-exists :supersede :if-does-not-exist :create)
                 (write-sequence data out :end (if (eq mode :short) (1- (length data)) (length data))))
               (let ((before (with-open-file (in (wal-segment-path 0) :element-type '(unsigned-byte 8))
                               (file-length in))))
                 (rove:ok (handler-case
                              (progn (call-with-wal-retained-slot-scan
                                      "scan" nil (if (eq mode :horizon) (1- (length bytes)) nil)
                                      (lambda (scan) (wal-retained-slot-scan-next scan))) nil)
                            (error () t)))
                 (rove:ok (= before (with-open-file (in (wal-segment-path 0) :element-type '(unsigned-byte 8))
                                      (file-length in))))
                 (rove:ok (zerop (hash-table-count *wal-snapshot-retention-pins*))))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-retained-slot-scan-rotation-and-missing-segment
    (let* ((directory (merge-pathnames (format nil "pg-retained-rotate-~d-~d/" (sb-posix:getpid) (random 1000000))
                                       (uiop:temporary-directory)))
           (*pgdata* directory) (*wal-snapshot-retention-pins* (make-hash-table :test #'eq))
           (*wal-replication-slots* (make-hash-table :test #'equal)) (*wal-poisoned* nil)
           (owner (list :owner)) (*wal-logical-slot-owner* owner)
           (slot (make-wal-replication-slot :name "scan" :database-oid 7 :restart-lsn 0
                                            :consistent-lsn 0 :confirmed-flush-lsn 0 :active-owner owner))
           (first (wal-encode-record +wal-record-batch-start+ 0 0
                                     (make-array (- +wal-segment-size+ +wal-header-size+ 8)
                                                 :element-type '(unsigned-byte 8) :initial-element 0)))
           (second (wal-encode-record +wal-record-commit+ 88 +wal-segment-size+ (wal-encode-commit-timestamp 0)))
           (*wal-durable-lsn* (+ +wal-segment-size+ (length second))))
      (ensure-directories-exist (wal-segment-path 0))
      (setf (gethash "scan" *wal-replication-slots*) slot)
      (unwind-protect
           (progn
             (loop for path in (list (wal-segment-path 0) (wal-segment-path 1))
                   for bytes in (list first second) do
                     (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                               :if-exists :supersede :if-does-not-exist :create)
                       (write-sequence bytes out)))
             (call-with-wal-retained-slot-scan
              "scan" nil nil
              (lambda (scan)
                (rove:ok (= (wal-record-start (wal-retained-slot-scan-next scan)) 0))
                (rove:ok (= (wal-record-start (wal-retained-slot-scan-next scan)) +wal-segment-size+))
                (rove:ok (null (wal-retained-slot-scan-next scan)))))
             (with-open-file (out (wal-segment-path 0) :direction :output :element-type '(unsigned-byte 8)
                                                       :if-exists :supersede)
               (write-sequence (wal-encode-record +wal-record-batch-start+ 0 0 #()) out))
             (rove:ok (handler-case
                          (progn (call-with-wal-retained-slot-scan
                                  "scan" nil nil
                                  (lambda (scan) (wal-retained-slot-scan-next scan)
                                    (wal-retained-slot-scan-next scan))) nil)
                        (error () t)))
             (delete-file (wal-segment-path 1))
             (rove:ok (handler-case
                          (progn (call-with-wal-retained-slot-scan
                                  "scan" nil nil
                                  (lambda (scan) (wal-retained-slot-scan-next scan)
                                    (wal-retained-slot-scan-next scan))) nil)
                        (error () t)))
             (rove:ok (zerop (hash-table-count *wal-snapshot-retention-pins*))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-retained-slot-scan-pin-survives-loss-and-checkpoint
    (let* ((directory (merge-pathnames (format nil "pg-retained-pin-~d-~d/" (sb-posix:getpid) (random 1000000))
                                       (uiop:temporary-directory)))
           (*pgdata* directory) (*wal-snapshot-retention-pins* (make-hash-table :test #'eq))
           (*wal-replication-slots* (make-hash-table :test #'equal))
           (*wal-xid-first-lsn* (make-hash-table :test #'eql)) (*wal-poisoned* nil)
           (*wal-output-stream* nil) (*wal-output-segment* nil) (*max-slot-wal-keep-bytes* nil)
           (*startup-installed-configuration*
             (let ((native (make-hash-table :test #'equal))
                   (*physical-follow-desired* nil)
                   (*physical-recovery-state* nil))
               (setf (gethash "max-slot-wal-keep-bytes" native) "-1")
               (let ((*startup-installed-configuration* nil))
                 (startup-prepare-installation
                  (startup-default-settings directory) native (make-hash-table :test #'equal)
                  nil))))
           (owner (list :owner)) (*wal-logical-slot-owner* owner)
           (slot (make-wal-replication-slot :name "scan" :database-oid 7 :restart-lsn 0
                                            :consistent-lsn 0 :confirmed-flush-lsn 0 :active-owner owner))
           (*wal-durable-lsn* (* 2 +wal-segment-size+)))
      (ensure-directories-exist (wal-segment-path 0))
      (setf (gethash "scan" *wal-replication-slots*) slot)
      (unwind-protect
           (progn
             (dolist (segment '(0 1))
               (with-open-file (out (wal-segment-path segment) :direction :output :element-type '(unsigned-byte 8)
                                                               :if-exists :supersede :if-does-not-exist :create)
                 (write-byte 0 out)))
             (call-with-wal-retained-slot-scan
              "scan" nil nil
              (lambda (scan)
                (setf (wal-replication-slot-wal-status slot) :lost)
                (sb-thread:with-mutex (*wal-lock*)
                  (wal-remove-checkpointed-segments-under-wal-lock (* 2 +wal-segment-size+)))
                (rove:ok (probe-file (wal-segment-path 0)))
                (rove:ok (handler-case (progn (wal-retained-slot-scan-next scan) nil) (error () t)))))
             (rove:ok (zerop (hash-table-count *wal-snapshot-retention-pins*)))
             (sb-thread:with-mutex (*wal-lock*)
               (wal-remove-checkpointed-segments-under-wal-lock (* 2 +wal-segment-size+)))
             (rove:ok (not (probe-file (wal-segment-path 0)))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-retained-slot-scan-final-validation-rejects-loss
    (let* ((*wal-snapshot-retention-pins* (make-hash-table :test #'eq))
           (*wal-replication-slots* (make-hash-table :test #'equal))
           (*wal-poisoned* nil) (*wal-durable-lsn* 100)
           (*wal-logical-slot-read-progress* nil)
           (owner (list :owner)) (*wal-logical-slot-owner* owner)
           (slot (make-wal-replication-slot :name "scan" :database-oid 7 :restart-lsn 0
                                            :consistent-lsn 0 :confirmed-flush-lsn 0 :active-owner owner))
           (original (symbol-function 'wal-logical-slot-read-transactions-from-scan)))
      (setf (gethash "scan" *wal-replication-slots*) slot)
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-logical-slot-read-transactions-from-scan)
                   (lambda (&rest args) (declare (ignore args))
                     (setf (wal-replication-slot-wal-status slot) :lost)
                     (values (list :candidate) 100)))
             (rove:ok (handler-case (progn (wal-logical-slot-read-transactions "scan") nil)
                        (error () t)))
             (rove:ok (null *wal-logical-slot-read-progress*))
             (rove:ok (zerop (hash-table-count *wal-snapshot-retention-pins*))))
        (setf (symbol-function 'wal-logical-slot-read-transactions-from-scan) original))))

(rove:deftest test-logical-reader-reports-exhaustion-separately-from-progress
    (let* ((directory (merge-pathnames (format nil "pg-scan-exhaustion-~d-~d/"
                                               (sb-posix:getpid) (random 1000000))
                                       (uiop:temporary-directory)))
           (*pgdata* directory)
           (*wal-snapshot-retention-pins* (make-hash-table :test #'eq))
           (*wal-replication-slots* (make-hash-table :test #'equal))
           (*wal-poisoned* nil)
           (owner (list :owner))
           (*wal-logical-slot-owner* owner)
           (*wal-logical-slot-read-progress* nil)
           (*wal-durable-lsn* 128)
           (slot (make-wal-replication-slot :name "scan" :database-oid 7
                                            :restart-lsn 0 :consistent-lsn 0
                                            :confirmed-flush-lsn 0 :active-owner owner)))
      (setf (gethash "scan" *wal-replication-slots*) slot)
      (ensure-directories-exist (wal-segment-path 0))
      (unwind-protect
           (progn
             (with-open-file (out (wal-segment-path 0) :direction :output
                                                       :element-type '(unsigned-byte 8) :if-exists :supersede)
               (loop for start from 0 below 128 by 32
                     for type = (if (zerop (mod start 64))
                                    +wal-record-batch-start+ +wal-record-maintenance+)
                     do (write-sequence (wal-encode-record type 0 start #()) out)))
             (multiple-value-bind (transactions progress exhausted)
                 (wal-logical-slot-read-transactions "scan" :max-scan-bytes 1)
               (rove:ok (null transactions))
               (rove:ok (= 64 progress))
               (rove:ok (not exhausted)))
             (multiple-value-bind (transactions progress exhausted)
                 (wal-logical-slot-read-transactions "scan")
               (rove:ok (null transactions))
               (rove:ok (= 128 progress))
               (rove:ok exhausted))
             (multiple-value-bind (transactions progress exhausted)
                 (wal-logical-slot-read-transactions "scan" :from-lsn 128)
               (rove:ok (null transactions))
               (rove:ok (= 128 progress))
               (rove:ok exhausted)))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-unscoped-logical-reader-remains-bounded
    (let* ((state (make-logical-reader-state :database-oid 7
                                             :change-bytes (1+ +max-unscoped-logical-materialization-bytes+)))
           (change (logical-test-change :insert 7 701 :new-values #(1 2 "value"))))
      (rove:ok (handler-case (progn (logical-reader-store-change state change) nil)
                 (error () t)))
      (rove:ok (null (logical-reader-state-changes state)))
      (call-with-logical-reader-spools
       (lambda ()
         (logical-reader-store-change state change)
         (rove:ok (= 1 (logical-spool-count (logical-reader-state-spool state))))))))

(rove:deftest test-logical-recovery-spool-lifetime
    (let* ((directory (merge-pathnames
                       (format nil "pg-recovery-spool-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*query-temp-file-limit-bytes* 0)
           (*logical-capture-memory-bytes* 1)
           (event (logical-encode-change (logical-test-change :insert 7 701 :new-values #(1 2 "recover🙂"))))
           (middle (floor (length event) 2))
           (first (make-logical-fragment :event event :start 0 :end middle))
           (second (make-logical-fragment :event event :start middle :end (length event)))
           (one (make-wal-record :type +wal-record-logical-changes+ :xid 91
                                 :payload (logical-encode-fragment 0 2 first)))
           (two (make-wal-record :type +wal-record-logical-changes+ :xid 91
                                 :payload (logical-encode-fragment 1 2 second))))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (with-wal-replay-staging ()
               (setf *wal-recovery-group-active* t)
               (wal-recovery-accept-logical-change-chunk one)
               (let ((assembler (logical-fragment-batch-assembler *wal-recovery-logical-xid*)))
                 (rove:ok (null (logical-recovery-assembler-buffer assembler)))
                 (rove:ok (logical-recovery-assembler-spool assembler)))
               (rove:ok (= 1 (length (uiop:directory-files directory))))
               (wal-recovery-accept-logical-change-chunk two)
               (rove:ok (null (uiop:directory-files directory)))
               (wal-recovery-finish-logical-change-batch 91))
             (with-wal-replay-staging ()
               (setf *wal-recovery-group-active* t)
               (wal-recovery-accept-logical-change-chunk one)
               (rove:ok (= 1 (length (uiop:directory-files directory)))))
             (rove:ok (null (uiop:directory-files directory)))
             (with-wal-replay-staging ()
               (setf *wal-recovery-group-active* t)
               (wal-recovery-accept-logical-change-chunk one)
               (wal-recovery-reset-logical-change-batch)
               (rove:ok (null (uiop:directory-files directory))))
             (rove:ok (handler-case
                          (with-wal-replay-staging ()
                            (setf *wal-recovery-group-active* t)
                            (wal-recovery-accept-logical-change-chunk one)
                            (wal-recovery-accept-logical-change-chunk one)
                            nil)
                        (error () t)))
             (rove:ok (null (uiop:directory-files directory)))
             (let* ((bad (copy-seq event)))
               (setf (aref bad (1- (length bad))) #xff)
               (let ((bad-two (make-wal-record
                               :type +wal-record-logical-changes+ :xid 91
                               :payload (logical-encode-fragment
                                         1 2 (make-logical-fragment :event bad :start middle :end (length bad))))))
                 (rove:ok (handler-case
                              (with-wal-replay-staging ()
                                (setf *wal-recovery-group-active* t)
                                (wal-recovery-accept-logical-change-chunk one)
                                (wal-recovery-accept-logical-change-chunk bad-two)
                                nil)
                            (error () t)))))
             (rove:ok (null (uiop:directory-files directory))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-slot-spooled-fragment-lifetime
    (let* ((directory (merge-pathnames
                       (format nil "pg-slot-spool-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 1)
           (*logical-validation-only* t)
           (original #(1 2 "slot🙂"))
           (event (logical-encode-change (logical-test-change :insert 7 701 :new-values original)))
           (middle (floor (length event) 2))
           (one (make-wal-record :type +wal-record-logical-changes+ :xid 91
                                 :payload (logical-encode-fragment 0 2
                                                                   (make-logical-fragment :event event :start 0 :end middle))))
           (two (make-wal-record :type +wal-record-logical-changes+ :xid 91
                                 :payload (logical-encode-fragment 1 2
                                                                   (make-logical-fragment :event event :start middle :end (length event)))))
           (state (make-logical-reader-state :database-oid 7)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (wal-logical-reader-start-batch state)
             (wal-logical-reader-add-chunk state one)
             (rove:ok (= 1 (length (uiop:directory-files directory))))
             (wal-logical-reader-reset-batch state nil)
             (rove:ok (null (uiop:directory-files directory)))
             (wal-logical-reader-start-batch state)
             (wal-logical-reader-add-chunk state one)
             (wal-logical-reader-add-chunk state two)
             (rove:ok (null (uiop:directory-files directory)))
             (let ((change (first (logical-reader-state-changes state))))
               (wal-logical-reader-reset-batch state nil)
               (rove:ok (equalp (logical-change-new-values change) original))))
        (wal-logical-reader-reset-batch state nil)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-scoped-fragments-retain-original-validated-bytes
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 1)
           (event (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values (vector 1 2 "fragment🙂"))))
           (middle (floor (length event) 2))
           (state (make-logical-reader-state :database-oid 7))
           (original (symbol-function 'logical-spool-append-change)))
      (unwind-protect
           (call-with-logical-reader-spools
            (lambda ()
              (setf (symbol-function 'logical-spool-append-change)
                    (lambda (&rest args) (declare (ignore args)) (error "unexpected reencode")))
              (wal-logical-reader-start-batch state)
              (loop for start in (list 0 middle)
                    for end in (list middle (length event))
                    for index from 0
                    do (wal-logical-reader-add-chunk
                        state (make-wal-record
                               :type +wal-record-logical-changes+ :xid 91
                               :payload (logical-encode-fragment
                                         index 2 (make-logical-fragment :event event :start start :end end)))))
              (let ((spool (logical-reader-state-spool state)) (actual nil))
                (logical-spool-seal spool)
                (logical-spool-map-events spool (lambda (bytes) (setf actual bytes)))
                (rove:ok (equalp event actual))
                (rove:ok (equalp (logical-change-new-values (logical-decode-change actual))
                                 (vector 1 2 "fragment🙂"))))
              (wal-logical-reader-reset-batch state nil)))
        (setf (symbol-function 'logical-spool-append-change) original)
        (wal-logical-reader-reset-batch state nil))))

(rove:deftest test-scoped-fragment-rejects-corrupted-source
    (let* ((state (make-logical-reader-state :database-oid 7))
           (event (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values (vector 1 2 "valid"))))
           (crc (wal-crc32 event)))
      (setf (aref event (1- (length event))) 65)
      (call-with-logical-reader-spools
       (lambda ()
         (rove:ok (handler-case
                      (progn (logical-reader-store-fragment-cursor
                              state (make-logical-cursor :bytes event) crc) nil)
                    (error () t)))
         (rove:ok (null (logical-reader-state-spool state)))))))

(rove:deftest test-scoped-fragment-rechecks-filtered-event-after-decode
    (let* ((state (make-logical-reader-state :database-oid 8))
           (event (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values (vector 1 2 "valid"))))
           (crc (wal-crc32 event))
           (original (symbol-function 'logical-decode-change-from-cursor)))
      (unwind-protect
           (call-with-logical-reader-spools
            (lambda ()
              (setf (symbol-function 'logical-decode-change-from-cursor)
                    (lambda (cursor)
                      (prog1 (funcall original cursor)
                        (setf (aref event (1- (length event))) 65))))
              (rove:ok (handler-case
                           (progn (logical-reader-store-fragment-cursor
                                   state (make-logical-cursor :bytes event) crc) nil)
                         (error () t)))
              (rove:ok (null (logical-reader-state-spool state)))))
        (setf (symbol-function 'logical-decode-change-from-cursor) original))))

(rove:deftest test-scoped-fragment-rejects-invalid-jsonb-in-other-database
    (let* ((change (logical-test-change :insert 7 701
                                        :new-values (vector 1 2 (sql-jsonb-input "[123]"))))
           (state (make-logical-reader-state :database-oid 8)))
      (setf (getf (third (logical-change-columns change)) :type) :jsonb)
      (let* ((event (logical-encode-change change))
             (position (search (string->bytes "[123]") event)))
        (rove:ok position)
        (when position (setf (aref event (+ position 1)) (char-code #\x)))
        (call-with-logical-reader-spools
         (lambda ()
           (rove:ok (handler-case
                        (progn (logical-reader-store-fragment-cursor
                                state (make-logical-cursor :bytes event) (wal-crc32 event)) nil)
                      (error () t)))
           (rove:ok (null (logical-reader-state-spool state))))))))

(rove:deftest test-fragment-copy-failure-poisons-destination
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (event (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values (vector 1 2 "valid"))))
           (crc (wal-crc32 event))
           (spool (make-logical-spool))
           (original (symbol-function 'logical-read-octets))
           (reads 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-read-octets)
                   (lambda (cursor count)
                     (incf reads)
                     (when (= reads 2)
                       (setf (aref event (1- (length event))) 65))
                     (funcall original cursor count)))
             (rove:ok (handler-case
                          (progn (logical-spool-append-cursor
                                  spool (make-logical-cursor :bytes event) crc) nil)
                        (error () t)))
             (rove:ok (logical-spool-failed-p spool))
             (rove:ok (zerop (logical-spool-count spool))))
        (setf (symbol-function 'logical-read-octets) original)
        (close-logical-spool spool))))

(rove:deftest test-scoped-legacy-reader-retains-validated-raw-events
    (let* ((directory (merge-pathnames
                       (format nil "pg-raw-reader-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (*query-temp-file-limit-bytes* 0)
           (text-change (logical-test-change :insert 7 701 :new-values #(1 2 "ż🙂")))
           (other (logical-test-change :insert 8 701 :new-values #(4 5 "excluded")))
           (update (logical-test-change :update 7 701 :old-values #(1 2 "old")
                                                      :new-values (vector 1 3 +logical-unchanged-toast+)))
           (bytes (logical-test-change :insert 7 701 :new-values (vector 8 9 (make-array 3 :element-type '(unsigned-byte 8)
                                                                                           :initial-contents '(0 128 255)))))
           (json (logical-test-change :insert 7 701
                                      :new-values (vector 10 11 (sql-jsonb-input "{\"b\":1.00,\"a\":null}"))))
           (null-row (logical-test-change :insert 7 701 :new-values (vector 12 13 +null+)))
           (original (symbol-function 'logical-spool-append-change))
           (events nil))
      (ensure-directories-exist directory)
      (setf (getf (third (logical-change-columns bytes)) :type) :bytea
            (getf (third (logical-change-columns bytes)) :typmod) -1
            (getf (third (logical-change-columns json)) :type) :jsonb
            (getf (third (logical-change-columns json)) :typmod) -1)
      (let* ((encoded (mapcar #'logical-encode-change (list text-change other update bytes json null-row)))
             (record (make-wal-record :type +wal-record-logical-changes+ :xid 88
                                      :payload (logical-encode-chunk 0 1 encoded)))
             (state (make-logical-reader-state :database-oid 7 :batch-open-p t :next-chunk 0)))
        (unwind-protect
             (progn
               (setf (symbol-function 'logical-spool-append-change)
                     (lambda (&rest args) (declare (ignore args)) (error "unexpected re-encoding")))
               (call-with-logical-reader-spools
                (lambda ()
                  (wal-logical-reader-add-chunk state record)
                  (logical-spool-seal (logical-reader-state-spool state))
                  (logical-spool-map-events (logical-reader-state-spool state)
                                            (lambda (event) (push event events)))
                  (setf events (nreverse events))
                  (rove:ok (equalp events (list (first encoded) (third encoded) (fourth encoded) (fifth encoded) (sixth encoded))))
                  (let ((decoded (mapcar #'logical-decode-change events)))
                    (rove:ok (equalp (logical-change-new-values (first decoded)) #(1 2 "ż🙂")))
                    (rove:ok (eq (aref (logical-change-new-values (second decoded)) 2)
                                 +logical-unchanged-toast+))
                    (rove:ok (equalp (aref (logical-change-new-values (third decoded)) 2)
                                     #(0 128 255)))
                    (rove:ok (zerop (sql-jsonb-compare
                                     (aref (logical-change-new-values (fourth decoded)) 2)
                                     (aref (logical-change-new-values json) 2))))
                    (rove:ok (eq (aref (logical-change-new-values (fifth decoded)) 2) +null+))))))
          (setf (symbol-function 'logical-spool-append-change) original)
          (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))))

(rove:deftest test-scoped-legacy-reader-rejects-invalid-late-event
    (let* ((valid (logical-encode-change (logical-test-change :insert 7 701 :new-values #(1 2 "ok"))))
           (bad (logical-encode-change (logical-test-change :insert 8 701 :new-values #(4 5 "excluded"))))
           (position (search (string->bytes "excluded") bad))
           (state (make-logical-reader-state :database-oid 7 :batch-open-p t :next-chunk 0)))
      (rove:ok position)
      (setf (aref bad position) #xff)
      (let ((record (make-wal-record :type +wal-record-logical-changes+ :xid 88
                                     :payload (logical-encode-chunk 0 1 (list valid bad)))))
        (call-with-logical-reader-spools
         (lambda ()
           (rove:ok (handler-case (progn (wal-logical-reader-add-chunk state record) nil)
                      (error () t)))
           (rove:ok (null (logical-reader-state-spool state)))
           (rove:ok (null (logical-reader-state-transactions state))))))))

(rove:deftest test-scoped-legacy-reader-late-chunk-failure-cleans-spool
    (let* ((valid (logical-encode-change (logical-test-change :insert 7 701 :new-values #(1 2 "ok"))))
           (bad (logical-encode-change (logical-test-change :insert 8 701 :new-values #(4 5 "excluded"))))
           (position (search (string->bytes "excluded") bad))
           (first (make-wal-record :type +wal-record-logical-changes+ :xid 88
                                   :payload (logical-encode-chunk 0 2 (list valid))))
           (state (make-logical-reader-state :database-oid 7 :batch-open-p t :next-chunk 0))
           (spool nil))
      (setf (aref bad position) #xff)
      (let ((second (make-wal-record :type +wal-record-logical-changes+ :xid 88
                                     :payload (logical-encode-chunk 1 2 (list bad)))))
        (call-with-logical-reader-spools
         (lambda ()
           (wal-logical-reader-add-chunk state first)
           (setf spool (logical-reader-state-spool state))
           (rove:ok (= 1 (logical-spool-count spool)))
           (rove:ok (handler-case (progn (wal-logical-reader-add-chunk state second) nil)
                      (error () t)))
           (rove:ok (null (logical-reader-state-transactions state)))))
        (rove:ok (logical-spool-closed-p spool)))))

(rove:deftest test-logical-scoped-committed-transaction-spool
    (let* ((directory (merge-pathnames
                       (format nil "pg-slot-iterator-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 1)
           (*query-temp-file-limit-bytes* 0)
           (*logical-validation-only* t)
           (state (make-logical-reader-state :database-oid 7))
           (first (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values #(1 2 "first"))))
           (second (logical-encode-change
                    (logical-test-change :insert 7 701 :new-values #(3 4 "second"))))
           (chunk (make-wal-record :type +wal-record-logical-changes+ :xid 88
                                   :payload (logical-encode-chunk 0 1 (list first second))))
           (commit (make-wal-record :type +wal-record-commit+ :xid 88 :start 90 :end 100
                                    :payload (wal-encode-commit-timestamp 0)))
           (transaction nil))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (call-with-logical-reader-spools
              (lambda ()
                (wal-logical-reader-start-batch state)
                (wal-logical-reader-add-chunk state chunk)
                (rove:ok (null (logical-reader-state-changes state)))
                (rove:ok (null (logical-reader-state-transactions state)))
                (rove:ok (= 1 (length (uiop:directory-files directory))))
                (wal-logical-reader-finish-batch state commit)
                (setf transaction (first (logical-reader-state-transactions state)))
                (let ((values nil))
                  (logical-transaction-map-changes
                   transaction (lambda (change) (push (logical-change-new-values change) values)))
                  (rove:ok (equalp (nreverse values) (list #(1 2 "first") #(3 4 "second")))))))
             (rove:ok (null (uiop:directory-files directory)))
             (rove:ok (handler-case
                          (progn (logical-transaction-map-changes transaction #'identity) nil)
                        (error () t))))
        (wal-logical-reader-reset-batch state nil)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest logical-reader-validates-commits-without-local-changes
    (let ((state (make-logical-reader-state :database-oid 7 :batch-open-p t))
          (record (make-wal-record :type +wal-record-commit+ :xid 42 :payload #())))
      (rove:ok (handler-case (progn (wal-logical-reader-finish-batch state record) nil)
                 (error (condition) (search "invalid payload" (princ-to-string condition)))))
      (rove:ok (logical-reader-state-batch-open-p state))
      (wal-logical-reader-finish-batch
       state (make-wal-record :type +wal-record-commit+ :xid 42
                              :payload (wal-encode-commit-timestamp 0)))
      (rove:ok (not (logical-reader-state-batch-open-p state)))
      (rove:ok (null (logical-reader-state-transactions state)))))

(rove:deftest test-logical-scoped-spool-abort-and-invalid-terminal-cleanup
    (let* ((directory (merge-pathnames
                       (format nil "pg-slot-abort-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 1)
           (state (make-logical-reader-state :database-oid 7))
           (event (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values #(1 2 "value"))))
           (chunk (make-wal-record :type +wal-record-logical-changes+ :xid 88
                                   :payload (logical-encode-chunk 0 1 (list event))))
           (bad-commit (make-wal-record :type +wal-record-commit+ :xid 89 :end 100
                                        :payload (wal-encode-commit-timestamp 0))))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (rove:ok
              (handler-case
                  (call-with-logical-reader-spools
                   (lambda ()
                     (wal-logical-reader-start-batch state)
                     (wal-logical-reader-add-chunk state chunk)
                     (wal-logical-reader-finish-batch state bad-commit)
                     nil))
                (error (condition) (search "chunks do not match" (princ-to-string condition)))))
             (rove:ok (null (logical-reader-state-transactions state)))
             (rove:ok (null (uiop:directory-files directory)))
             (wal-logical-reader-reset-batch state nil)
             (rove:ok
              (handler-case
                  (call-with-logical-reader-spools
                   (lambda ()
                     (wal-logical-reader-start-batch state)
                     (wal-logical-reader-add-chunk state chunk)
                     (error "injected callback failure")))
                (error () t)))
             (rove:ok (null (uiop:directory-files directory))))
        (wal-logical-reader-reset-batch state nil)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-standard-scoped-spool-preflight-and-interruption
    (let* ((directory (merge-pathnames
                       (format nil "pg-slot-send-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 1)
           (state (make-logical-reader-state :database-oid 7))
           (stream (make-standard-stream :emit-floor 0 :last-send-time (get-internal-real-time)))
           (original (symbol-function 'standard-xlog-data))
           (change (logical-test-change :insert 7 701 :new-values #(1 2 "value")))
           (frames nil) (fail-relation nil))
      (setf (logical-change-publication-selection change)
            '((:relation-oid 701 :publications ((:name "p" :oid 100 :generation 1 :unsupported nil)))))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'standard-xlog-data)
                   (lambda (ignored payload &optional (end 0))
                     (declare (ignore ignored))
                     (push (list (code-char (aref payload 0)) end) frames)
                     (not (and fail-relation (= (aref payload 0) (char-code #\R))))))
             (call-with-logical-reader-spools
              (lambda ()
                (logical-reader-store-change state change)
                (let* ((spool (logical-reader-state-spool state))
                       (transaction (make-logical-transaction :xid 88 :commit-record-lsn 90
                                                              :commit-lsn 100 :commit-timestamp 0
                                                              :spool spool)))
                  (logical-spool-seal spool)
                  (rove:ok (standard-send-scoped-transaction stream transaction '("other")))
                  (rove:ok (null frames))
                  (setf fail-relation t)
                  (rove:ok (null (standard-send-scoped-transaction stream transaction '("p"))))
                  (rove:ok (equal (nreverse frames) (list (list #\B 0) (list #\R 0))))
                  (rove:ok (zerop (standard-stream-pending-count stream))))))
             (rove:ok (null (uiop:directory-files directory))))
        (setf (symbol-function 'standard-xlog-data) original)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-standard-scoped-preflight-checks-later-events
    (let* ((state (make-standard-stream :emit-floor 0))
           (original (symbol-function 'standard-xlog-data))
           (first (logical-test-change :insert 7 701 :new-values #(1 2 "first")))
           (second (logical-test-change :insert 7 701 :new-values #(3 4 "second")))
           (frames nil))
      (setf (logical-change-publication-selection first)
            '((:relation-oid 701 :publications ((:name "p" :oid 100 :generation 1 :unsupported nil)))))
      (unwind-protect
           (progn
             (setf (symbol-function 'standard-xlog-data)
                   (lambda (ignored payload &optional (end 0))
                     (declare (ignore ignored payload end))
                     (setf frames t) t))
             (call-with-logical-reader-spools
              (lambda ()
                (let ((reader (make-logical-reader-state :database-oid 7)))
                  (logical-reader-store-change reader first)
                  (logical-reader-store-change reader second)
                  (let ((spool (logical-reader-state-spool reader)))
                    (logical-spool-seal spool)
                    (rove:ok (handler-case
                                 (progn
                                   (standard-send-scoped-transaction
                                    state (make-logical-transaction :xid 88 :spool spool
                                                                    :commit-record-lsn 90
                                                                    :commit-lsn 100 :commit-timestamp 0)
                                    '("p"))
                                   nil)
                               (pg-error (condition)
                                 (string= (pg-error-sqlstate condition) "0A000"))))
                    (rove:ok (null frames)))))))
        (setf (symbol-function 'standard-xlog-data) original))))

(rove:deftest test-standard-streaming-preflights-later-row-before-begin
    (let* ((state (make-standard-stream :emit-floor 0))
           (original (symbol-function 'standard-xlog-data))
           (first (logical-test-change :insert 7 701 :new-values #(1 2 "first")))
           (second (logical-test-change :insert 7 701 :new-values #(3 4 "second")))
           (selection '((:relation-oid 701 :publications ((:name "p" :oid 100 :generation 1 :unsupported nil)))))
           (sent nil))
      (setf (logical-change-publication-selection first) selection
            (logical-change-publication-selection second) selection
            (logical-change-new-values second) #(3))
      (unwind-protect
           (progn
             (setf (symbol-function 'standard-xlog-data)
                   (lambda (&rest args) (declare (ignore args)) (setf sent t) t))
             (rove:ok
              (handler-case
                  (progn
                    (standard-send-scoped-transaction
                     state (make-logical-transaction :xid 88 :commit-record-lsn 90
                                                     :commit-lsn 100 :commit-timestamp 0
                                                     :changes (list first second)) '("p"))
                    nil)
                (error (condition) (search "logical row width" (princ-to-string condition)))))
             (rove:ok (null sent)))
        (setf (symbol-function 'standard-xlog-data) original))))

(rove:deftest test-standard-scoped-corrupt-later-event-before-begin
    (let* ((directory (merge-pathnames
                       (format nil "pg-slot-corrupt-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (state (make-standard-stream :emit-floor 0))
           (original (symbol-function 'standard-xlog-data))
           (change (logical-test-change :insert 7 701 :new-values #(1 2 "value")))
           (frames nil))
      (setf (logical-change-publication-selection change)
            '((:relation-oid 701 :publications ((:name "p" :oid 100 :generation 1 :unsupported nil)))))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'standard-xlog-data)
                   (lambda (ignored payload &optional (end 0))
                     (declare (ignore ignored payload end))
                     (setf frames t) t))
             (call-with-logical-reader-spools
              (lambda ()
                (let ((reader (make-logical-reader-state :database-oid 7)))
                  (logical-reader-store-change reader change)
                  (logical-reader-store-change reader change)
                  (let* ((spool (logical-reader-state-spool reader))
                         (file (logical-spool-stream spool))
                         (second-start (+ 16 (length (logical-encode-change change)))))
                    (logical-spool-seal spool)
                    ;; Change a text byte, leaving the encoded event structurally valid.
                    (file-position file (+ second-start (1- (length (logical-encode-change change)))))
                    (write-byte 99 file)
                    (finish-output file)
                    (rove:ok (handler-case
                                 (progn
                                   (standard-send-scoped-transaction
                                    state (make-logical-transaction :xid 88 :spool spool
                                                                    :commit-record-lsn 90
                                                                    :commit-lsn 100 :commit-timestamp 0)
                                    '("p"))
                                   nil)
                               (error (condition)
                                 (search "checksum mismatch" (princ-to-string condition)))))
                    (rove:ok (null frames))))))
             (rove:ok (null (uiop:directory-files directory))))
        (setf (symbol-function 'standard-xlog-data) original)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))
