;;;; logical-fragment-tests.lisp -- Slot scan cleanup and logical fragment assembly.

(in-package #:pg)

(rove:deftest test-logical-slot-scan-spool-cleanup
    (let* ((directory (merge-pathnames
                       (format nil "pg-slot-scan-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 1)
           (*wal-replication-slots* (make-hash-table :test #'equal))
           (*wal-logical-slot-owner* (list :owner))
           (*wal-logical-slot-read-progress* nil)
           (*wal-poisoned* nil)
           (*wal-durable-lsn* 100)
           (slot (make-wal-replication-slot :name "scan" :database-oid 7
                                            :restart-lsn 0 :consistent-lsn 0
                                            :confirmed-flush-lsn 0
                                            :active-owner *wal-logical-slot-owner*))
           (event (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values #(1 2 "scan"))))
           (middle (floor (length event) 2))
           (start (make-wal-record :type +wal-record-batch-start+ :xid 0 :payload #()))
           (fragment (make-wal-record :type +wal-record-logical-changes+ :xid 91
                                      :payload (logical-encode-fragment
                                                0 2 (make-logical-fragment
                                                     :event event :start 0 :end middle))))
           (original-scan (symbol-function 'wal-retained-slot-scan-next))
           (next-index 0)
           (fail-scan nil)
           (saw-spool nil))
      (setf (gethash "scan" *wal-replication-slots*) slot)
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-retained-slot-scan-next)
                   (lambda (scan)
                     (declare (ignore scan))
                     (case (incf next-index)
                       (1 start)
                       (2 fragment)
                       (otherwise
                        (setf saw-spool (= 1 (length (uiop:directory-files directory))))
                        (when fail-scan (error "injected scan failure"))
                        nil))))
             (multiple-value-bind (transactions progress)
                 (wal-logical-slot-read-transactions "scan")
               (rove:ok saw-spool)
               (rove:ok (null transactions))
               (rove:ok (= progress 0))
               (rove:ok (null (uiop:directory-files directory))))
             (setf saw-spool nil fail-scan t next-index 0)
             (rove:ok (handler-case (progn (wal-logical-slot-read-transactions "scan") nil)
                        (error (condition)
                          (search "injected scan failure" (princ-to-string condition)))))
             (rove:ok saw-spool)
             (rove:ok (null (uiop:directory-files directory)))
             (rove:ok (= 0 (wal-replication-slot-confirmed-flush-lsn slot))))
        (setf (symbol-function 'wal-retained-slot-scan-next) original-scan)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-fragment-assembly
    (let* ((first (make-array 10 :element-type '(unsigned-byte 8)
                                 :initial-contents '(0 1 2 3 4 5 6 7 8 9)))
           (second (make-array 2 :element-type '(unsigned-byte 8)
                                 :initial-contents '(10 11)))
           (plan (logical-plan-event-fragments (list first second) 4 12))
           (state (make-logical-fragment-assembler 12))
           (complete '()))
      (rove:ok (= (length plan) 4))
      (dolist (fragment plan)
        (let* ((event (logical-fragment-event fragment))
               (start (logical-fragment-start fragment))
               (end (logical-fragment-end fragment))
               (result (logical-assemble-event-fragment state (length event) start
                                                        (subseq event start end))))
          (when result (push result complete))))
      (logical-finish-fragment-assembly state)
      (rove:ok (equalp (nreverse complete) (list first second)))
      (rove:ok (= (logical-fragment-assembler-bytes state) 12))
      (rove:ok (handler-case (progn (logical-plan-event-fragments (list first second) 4 11) nil)
                 (error () t))))
  (flet ((bad (total offset octets)
           (handler-case
               (progn (logical-assemble-event-fragment
                       (make-logical-fragment-assembler 10) total offset
                       (coerce octets '(vector (unsigned-byte 8))))
                      nil)
             (error () t))))
    (rove:ok (bad 4 1 #(1)))
    (rove:ok (bad 11 0 #(1)))
    (rove:ok (bad 2 0 #()))
    (rove:ok (bad 2 1 #(1 2))))
  (let ((state (make-logical-fragment-assembler 10)))
    (logical-assemble-event-fragment state 4 0 (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(1 2)))
    (rove:ok (handler-case (progn (logical-assemble-event-fragment state 4 3 (make-array 1 :element-type '(unsigned-byte 8) :initial-element 3)) nil) (error () t)))
    (rove:ok (handler-case (progn (logical-assemble-event-fragment state 5 2 (make-array 1 :element-type '(unsigned-byte 8) :initial-element 3)) nil) (error () t)))
    (rove:ok (handler-case (progn (logical-finish-fragment-assembly state) nil) (error () t)))))

(rove:deftest test-logical-fragment-limits-and-failure-state
    (let* ((bytes (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(7 8)))
           (state (make-logical-fragment-assembler 3)))
      (rove:ok (equalp (logical-assemble-event-fragment state 2 0 bytes) bytes))
      (rove:ok (= (logical-fragment-assembler-bytes state) 2))
      (rove:ok (handler-case
                   (progn (logical-assemble-event-fragment state 2 0 bytes) nil)
                 (error () t)))
      (rove:ok (= (logical-fragment-assembler-bytes state) 2))
      (rove:ok (null (logical-fragment-assembler-buffer state)))
      (rove:ok (handler-case
                   (progn (logical-assemble-event-fragment state 1 0 #(999)) nil)
                 (error () t)))
      (rove:ok (= (logical-fragment-assembler-bytes state) 2)))
  (dolist (limits '((0 10) (-1 10) (1 0) (1 -1)))
    (rove:ok (handler-case
                 (progn (logical-plan-event-fragments '() (first limits) (second limits)) nil)
               (error () t)))))

(rove:deftest test-logical-fragment-payload-roundtrip
    (let* ((event (make-array 9 :element-type '(unsigned-byte 8)
                                :initial-contents '(0 1 2 3 4 5 6 7 8)))
           (plan (logical-plan-event-fragments (list event) 4 9))
           (state (make-logical-fragment-assembler 9))
           (completed nil))
      (loop for fragment in plan for index from 0
            for payload = (logical-encode-fragment index (length plan) fragment)
            do (multiple-value-bind (actual-index count total offset bytes)
                   (logical-decode-fragment payload)
                 (rove:ok (= actual-index index))
                 (rove:ok (= count (length plan)))
                 (setf completed (or (logical-assemble-event-fragment state total offset bytes)
                                     completed))))
      (logical-finish-fragment-assembly state)
      (rove:ok (equalp event completed))
      (let* ((payload (logical-encode-fragment 0 3 (first plan)))
             (trailing (concatenate '(vector (unsigned-byte 8)) payload #(0))))
        (rove:ok (handler-case (progn (logical-decode-fragment trailing) nil)
                   (error () t)))
        (setf (aref payload 0) 0)
        (rove:ok (handler-case (progn (logical-decode-fragment payload) nil)
                   (error () t))))))

(rove:deftest test-logical-fragment-rejects-truncated-payloads
    (let* ((event (make-array 5 :element-type '(unsigned-byte 8) :initial-element 42))
           (fragment (first (logical-plan-event-fragments (list event) 4 5)))
           (payload (logical-encode-fragment 0 2 fragment)))
      (loop for length below (length payload)
            do (rove:ok (handler-case
                            (progn (logical-decode-fragment (subseq payload 0 length)) nil)
                          (error () t)))))
  (let* ((event (make-array 5 :element-type '(unsigned-byte 8) :initial-element 42))
         (fragment (first (logical-plan-event-fragments (list event) 4 5))))
    (dolist (field-offset '(8 12 20))
      (let ((payload (logical-encode-fragment 0 2 fragment)))
        (fill payload 0 :start field-offset :end (+ field-offset 4))
        (rove:ok (handler-case (progn (logical-decode-fragment payload) nil)
                   (error () t)))))))

(rove:deftest test-logical-fragment-batch-validation
    (let* ((event (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values #(1 2 "fragment"))))
           (plan (logical-plan-event-fragments (list event) 9 10000))
           (payloads (loop for fragment in plan for index from 0
                           collect (logical-encode-fragment index (length plan) fragment)))
           (batch (make-logical-fragment-batch 10000)))
      (rove:ok (handler-case
                   (progn (logical-fragment-batch-accept batch 5 (second payloads)) nil)
                 (error () t)))
      (logical-fragment-batch-accept batch 5 (first payloads))
      (rove:ok (handler-case (progn (logical-fragment-batch-finish batch 5) nil)
                 (error () t)))
      (rove:ok (handler-case
                   (progn (logical-fragment-batch-accept batch 6 (second payloads)) nil)
                 (error () t)))
      (let ((change nil))
        (dolist (payload (rest payloads))
          (let ((result (logical-fragment-batch-accept batch 5 payload)))
            (when result (setf change result))))
        (rove:ok (eq (logical-change-kind change) :insert))
        (rove:ok (= (logical-change-relation-oid change) 701)))
      (rove:ok (handler-case (progn (logical-fragment-batch-finish batch 6) nil)
                 (error () t)))
      (logical-fragment-batch-finish batch 5)))

(rove:deftest transactional-ddl-fragments-require-catalog-terminal
    (let* ((ast '(:type :create-index :name "items_ix" :table "items" :columns ("id")))
           (envelope (catalog-readable-data-string (list :version 1 :database-oid 7 :ast ast)))
           (ddl (make-logical-change :kind :transaction-ddl :database-oid 7 :event-payload envelope))
           (shape '(:tables nil :indexes nil :sequences nil))
           (footer (logical-encode-change
                    (make-logical-change :kind :transaction-ddl :database-oid 7
                                         :event-payload (logical-encode-transaction-schema 7 shape shape))))
           (events (list (logical-encode-change
                          (logical-test-change :insert 7 701 :new-values #(1 2 "before")))
                         (logical-encode-change ddl)
                         (logical-encode-change
                          (logical-test-change :delete 7 701 :old-values #(1 2 "before")))
                         footer))
           (plan (logical-plan-event-fragments events 100 10000))
           (records (loop for fragment in plan for index from 0
                          collect (make-wal-record :type +wal-record-logical-changes+ :xid 88
                                                   :payload (logical-encode-fragment index (length plan) fragment))))
           (catalog (wal-encode-catalog-payload (string->bytes "new") nil))
           (chunk (make-wal-record :type +wal-record-catalog-chunk+ :xid 0
                                   :payload (wal-encode-catalog-chunk-payload catalog 0 1)))
           (ordinary (make-wal-record :type +wal-record-commit+ :xid 88 :end 100
                                      :payload (wal-encode-commit-timestamp 94)))
           (mixed (make-wal-record :type +wal-record-catalog-transaction-commit+ :xid 88 :end 200
                                   :payload (wal-encode-catalog-transaction-commit 95 catalog)))
           (directory (merge-pathnames
                       (format nil "pg-transaction-ddl-reader-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*wal-recovery-group-active* t)
           (*wal-recovery-logical-xid* nil)
           (*wal-recovery-logical-chunk-count* nil)
           (*wal-recovery-logical-next-chunk* 0)
           (*wal-recovery-logical-bytes* 0))
      (rove:ok (equal ast (logical-decode-transaction-ddl envelope 7)))
      (rove:ok (rove:signals (logical-decode-transaction-ddl envelope 8) 'error))
      (dolist (unsupported '((:type :drop-index :names ("items_ix") :concurrently t)
                             (:type :drop-index :names ("items_ix") :unknown t)
                             (:type :create-index :name "items_ix" :table "items")))
        (rove:ok (rove:signals
                  (logical-decode-transaction-ddl
                   (catalog-readable-data-string (list :version 1 :database-oid 7 :ast unsupported)) 7)
                  'pg-error)))
      (rove:ok (string= "pg_lisp/transaction-ddl" (pgoutput-message-prefix ddl)))
      (let ((encoded-ddl (second events)))
        (rove:ok (rove:signals (logical-decode-catalog-event (logical-wrap-catalog-event 7 encoded-ddl)) 'error))
        (rove:ok (rove:signals
                  (wal-decode-logical-change-chunk (logical-encode-chunk 0 1 (list encoded-ddl))) 'error)))
      (flet ((finish (input)
               (let* ((batch (make-logical-fragment-batch 10000))
                      (parts (logical-plan-event-fragments input 10000 10000)))
                 (loop for part in parts for index from 0
                       do (logical-fragment-batch-accept
                           batch 88 (logical-encode-fragment index (length parts) part)))
                 (logical-fragment-batch-finish batch 88 t))))
        (rove:ok (rove:signals (finish (butlast events)) 'error))
        (rove:ok (rove:signals (finish (list footer)) 'error))
        (rove:ok (rove:signals (finish (append events (list footer))) 'error))
        (rove:ok (rove:signals (finish (append events (list (first events)))) 'error)))
      (dolist (record records) (wal-recovery-accept-logical-change-chunk record))
      (rove:ok (rove:signals (wal-recovery-finish-logical-change-batch 88) 'error))
      (wal-recovery-finish-logical-change-batch 88 t)
      (ensure-directories-exist directory)
      (unwind-protect
           (call-with-logical-reader-spools
            (lambda ()
              (dolist (database-oid '(7 8))
                (let ((reader (make-logical-reader-state :database-oid database-oid)))
                  (wal-logical-reader-start-batch reader)
                  (dolist (record records) (wal-logical-reader-add-chunk reader record))
                  (rove:ok (rove:signals (wal-logical-reader-finish-batch reader ordinary) 'error))
                  (wal-logical-reader-note-catalog-chunk reader chunk)
                  (wal-logical-reader-finish-batch reader mixed)
                  (let ((transaction (first (logical-reader-state-transactions reader))))
                    (if (= database-oid 7)
                        (let ((kinds nil))
                          (rove:ok (= (logical-transaction-commit-lsn transaction) 200))
                          (let ((runtime (make-logical-subscription-runtime
                                          :options (make-logical-subscription-options)
                                          :transaction-open-p t)))
                            (rove:ok (equal (list #\M "pg_lisp/transaction-ddl" 200 envelope t)
                                            (logical-pgoutput-read-operation
                                             runtime (pgoutput-build-message ddl transaction)))))
                          (logical-transaction-map-changes
                           transaction (lambda (change) (push (logical-change-kind change) kinds)))
                          (rove:ok (equal (nreverse kinds) '(:insert :transaction-ddl :delete :transaction-ddl))))
                        (rove:ok (null transaction))))))))
        (uiop:delete-directory-tree directory :validate t))))

(rove:deftest test-logical-fragments-recovery-and-slot-reader
    (let* ((event (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values #(1 2 "fragment"))))
           (plan (logical-plan-event-fragments (list event) 9 10000))
           (records (loop for fragment in plan for index from 0
                          collect (make-wal-record :type +wal-record-logical-changes+ :xid 88
                                                   :payload (logical-encode-fragment index (length plan) fragment))))
           (state (make-logical-reader-state :database-oid 7))
           (*wal-recovery-group-active* t)
           (*wal-recovery-logical-xid* nil)
           (*wal-recovery-logical-chunk-count* nil)
           (*wal-recovery-logical-next-chunk* 0)
           (*wal-recovery-logical-bytes* 0))
      (wal-logical-reader-start-batch state)
      (wal-recovery-accept-logical-change-chunk (first records))
      (wal-logical-reader-add-chunk state (first records))
      (rove:ok (handler-case (progn (wal-recovery-finish-logical-change-batch 88) nil)
                 (error () t)))
      (dolist (record (rest records))
        (wal-recovery-accept-logical-change-chunk record)
        (wal-logical-reader-add-chunk state record))
      (wal-recovery-finish-logical-change-batch 88)
      (rove:ok (= (length (logical-reader-state-changes state)) 1))
      (rove:ok (= (logical-reader-state-change-bytes state) (length event)))
      (logical-fragment-batch-finish (logical-reader-state-fragment-batch state) 88)
      (wal-logical-reader-reset-batch state nil)
      (rove:ok (null (logical-reader-state-fragment-batch state)))))

(rove:deftest test-logical-change-chunk-validation
    (let* ((event
             (logical-encode-change
              (logical-test-change :insert 7 701 :new-values #(1 2 "chunk"))))
           (change-bytes (length event))
           (first-chunk
             (make-wal-record :type +wal-record-logical-changes+ :xid 88
                              :payload (logical-encode-chunk 0 2 (list event)))))
      (labels ((rejects (record xid count index bytes)
                 (handler-case
                     (progn
                       (wal-advance-logical-change-chunk
                        record xid count index bytes)
                       nil)
                   (error () t))))
        (multiple-value-bind (xid count next-index bytes changes)
            (wal-advance-logical-change-chunk first-chunk nil nil 0 0)
          (rove:ok (and (= xid 88) (= count 2) (= next-index 1)
                        (= bytes change-bytes) (= (length changes) 1))
                   "logical chunk progress records the first complete chunk"))
        (rove:ok (rejects (logical-test-chunk-record 88 1 2) nil nil 0 0)
                 "logical chunks must start at index zero")
        (rove:ok (rejects (logical-test-chunk-record 0 0 2) nil nil 0 0)
                 "logical chunks require a positive transaction ID")
        (rove:ok (rejects (logical-test-chunk-record 89 1 2) 88 2 1 change-bytes)
                 "logical chunks cannot change transaction ID")
        (rove:ok (rejects (logical-test-chunk-record 88 0 2) 88 2 1 change-bytes)
                 "logical chunks must be sequential")
        (rove:ok (rejects (logical-test-chunk-record 88 1 3) 88 2 1 change-bytes)
                 "logical chunk count cannot change within a transaction")
        (rove:ok (not (rejects (logical-test-chunk-record 88 1 2) 88 2 1
                               +max-logical-wal-transaction-bytes+))
                 "logical chunk progress permits aggregate bytes above the per-event cap")
        (let ((state (make-logical-reader-state :database-oid 7 :batch-open-p t
                                                :next-chunk 0))
              (commit (make-wal-record :type +wal-record-commit+ :xid 88 :end 100
                                       :payload (wal-encode-commit-timestamp 0))))
          (wal-logical-reader-add-chunk state first-chunk)
          (rove:ok (handler-case
                       (progn (wal-logical-reader-finish-batch state commit) nil)
                     (error (condition) (search "chunks do not match" (princ-to-string condition))))
                   "logical commit terminals require every declared chunk")))))

(rove:deftest test-logical-copy-chunk-limit-override
    (rove:ok (= (logical-copy-chunk-limit nil nil nil)
                +logical-copy-chunk-bytes+)
             "initial-copy chunks use the production limit by default")
  (rove:ok (= (logical-copy-chunk-limit
               "300" "after-copy-chunk-commit" "crash")
              300)
           "copy-chunk crash tests can use a smaller chunk limit")
  (dolist (arguments '(("0" "after-copy-chunk-commit" "crash")
                       ("not-a-number" "after-copy-chunk-commit" "crash")
                       ("300" "after-target-commit-before-feedback" "crash")
                       ("300" "after-copy-chunk-commit" "error")))
    (rove:ok (handler-case
                 (progn (apply #'logical-copy-chunk-limit arguments) nil)
               (error () t))
             "initial-copy chunk override rejects invalid value or failpoint"))
  (rove:ok (handler-case
               (progn
                 (logical-copy-chunk-limit
                  (write-to-string (1+ +logical-copy-chunk-bytes+))
                  "after-copy-chunk-commit" "crash")
                 nil)
             (error () t))
           "initial-copy chunk override cannot exceed production limit"))
