;;;; Reservation WAL is native allocator metadata, not C binary WAL compatibility.
(in-package #:pg-physical-tests)

(deftest wal-xid-reservation-roundtrips-inclusive-high-water-marks
    (dolist (bound '(2 1002 4294967298 18446744073709551615))
      (let ((bytes (pg::wal-encode-xid-reservation bound)))
        (ok (= 8 (length bytes)))
        (ok (= bound (pg::wal-decode-xid-reservation bytes)))))
  (dolist (bad '(0 1 -1 4294967295 4294967296 4294967297 18446744073709551616))
    (ok (intake-fails-p (lambda () (pg::wal-encode-xid-reservation bad)))))
  (dolist (length '(0 7 9))
    (ok (intake-fails-p
         (lambda () (pg::wal-decode-xid-reservation
                     (make-array length :element-type '(unsigned-byte 8) :initial-element 0)))))))

(deftest wal-xid-reservation-record-requires-new-format-and-no-transaction
    (let ((record (pg::make-wal-record :version pg::+wal-version+ :type pg::+wal-record-xid-reservation+
                                       :start 32 :end 72 :xid 0
                                       :payload (pg::wal-encode-xid-reservation 1002))))
      (ok (= 1002 (pg::wal-xid-reservation-record-bound record)))
      (setf (pg::wal-record-version record) 7)
      (ok (intake-fails-p (lambda () (pg::wal-xid-reservation-record-bound record))))
      (setf (pg::wal-record-version record) pg::+wal-version+ (pg::wal-record-xid record) 3)
      (ok (intake-fails-p (lambda () (pg::wal-xid-reservation-record-bound record))))
      (setf (pg::wal-record-xid record) 0 (pg::wal-record-end record) 73)
      (ok (intake-fails-p (lambda () (pg::wal-xid-reservation-record-bound record))))
      (setf (pg::wal-record-end record) 72 (pg::wal-record-type record) pg::+wal-record-maintenance+)
      (ok (intake-fails-p (lambda () (pg::wal-xid-reservation-record-bound record))))))

(cl-spec:defproperty wal-xid-reservation-preserves-canonical-inclusive-bound
    ((value (range integer 3 18446744073709551616)))
  (:about pg::wal-decode-xid-reservation)
  (:trials (:normal 200))
  (let ((bound (1- (pg::canonical-next-full-xid value))))
    (= bound (pg::wal-decode-xid-reservation (pg::wal-encode-xid-reservation bound)))))

(deftest generated-wal-xid-reservation-bounds
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'wal-xid-reservation-preserves-canonical-inclusive-bound :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest source-reservation-proof-is-separate-from-visibility-across-timeline-change
    (let* ((pg::*next-xid* 1003)
           (base (list :version 1 :through 32 :bound 1002 :complete t))
           (start (pg::make-wal-record :version pg::+wal-version+ :type pg::+wal-record-batch-start+
                                       :start 32 :end 64 :xid 0 :payload (empty-octets)))
           (record (pg::make-wal-record :version pg::+wal-version+ :type pg::+wal-record-xid-reservation+
                                        :start 64 :end 104 :xid 0
                                        :payload (pg::wal-encode-xid-reservation 2002)))
           (after-start (pg::physical-source-reservation-next base start 1003))
           (after (pg::physical-source-reservation-next after-start record 1003)))
      (ok (= 2002 (getf after :bound)))
      (ok (= 1003 pg::*next-xid*))
      (ok (getf after :complete))
      (ok (= 104 (getf after :through)))
      (let* ((wire (pg::wal-encode-end-of-recovery-record 104 42 2 1 1))
             (eor (pg::wal-decode-record wire 104))
             (unknown (pg::physical-source-reservation-next after eor 1003)))
        (ok (not (getf unknown :complete)))
        (ok (= 2002 (getf unknown :bound)))
        (let* ((child-start (pg::wal-record-end eor))
               (batch (pg::wal-decode-record
                       (pg::wal-encode-record pg::+wal-record-batch-start+ 0 child-start (empty-octets))
                       child-start))
               (pending (pg::physical-source-reservation-next unknown batch 1003))
               (start (pg::wal-record-end batch))
               (snapshot (sample-checkpoint-snapshot
                          :version 2 :start start :end (+ start (pg::wal-checkpoint-record-size))
                          :redo start :timeline 2 :prev-timeline 1 :oldest-active-xid 0
                          :next-xid 1003 :xid-reserved-through 3002))
               (child (pg::wal-decode-record
                       (pg::wal-encode-record pg::+wal-record-checkpoint+ 0 start
                                              (pg::wal-encode-checkpoint-snapshot snapshot))
                       start))
               (restored (pg::physical-source-reservation-next pending child 1003)))
          (ok (not (getf pending :complete)))
          (ok (getf restored :complete))
          (ok (= 3002 (getf restored :bound)))
          (setf (getf snapshot :xid-reserved-through) 1002
                (pg::wal-record-payload child) (pg::wal-encode-checkpoint-snapshot snapshot))
          (ok (intake-fails-p
               (lambda () (pg::physical-source-reservation-next pending child 1003))))))
      (setf (pg::wal-record-start start) 104 (pg::wal-record-end start) 136)
      (ok (intake-fails-p
           (lambda () (pg::physical-source-reservation-next after start 3003))))))

(defun call-with-wal-allocation-fixture (function)
  (with-physical-store-directory (root)
    (let* ((pg::*pgdata* root) (pg::*backend* nil) (pg::*catalog* nil)
                               (pg::*catalog-oldest-relfrozenxid* nil) (pg::*physical-recovery-state* nil)
                               (pg::*wal-ready* nil) (pg::*wal-poisoned* nil)
                               (pg::*wal-storage-incarnation* (gensym "FIXTURE-WAL-"))
                               (pg::*backend-registry* (make-hash-table :test #'eql))
                               (pg::*shutdown-abandoned-backends* nil)
                               (pg::*wal-fpw-state* nil) (pg::*wal-outcome-max-time* nil)
                               (pg::*wal-logical-policy* nil)
                               (pg::*wal-logical-info* nil)
                               (pg::*wal-logical-info-disable-pending* nil)
                               (pg::*logical-capture-force* nil)
                               (pg::*logical-capture-live-slots* 0)
                               (pg::*logical-capture-xid-modes* (make-hash-table :test #'eql))
                               (pg::*physical-recovery-failed-p* nil)
                               (pg::*wal-pending-page-publication* nil)
                               (pg::*wal-pending-page-publication-tail* nil)
                               (pg::*clog-pending-commits* (make-hash-table :test #'eql))
                               (pg::*startup-installed-configuration*
                                 (physical-slot-test-configuration
                                  (pg::make-wal-slot-retention-policy :mode :bytes :limit 1073741824) 0))
                               (pg::*wal-end-lsn* 0) (pg::*wal-durable-lsn* 0) (pg::*wal-checkpoint-lsn* 0)
                               (pg::*wal-checkpoint-snapshot* nil) (pg::*wal-xid-reserved-through* nil)
                               (pg::*wal-output-stream* nil) (pg::*wal-output-segment* nil)
                               (pg::*wal-dirty-store* nil) (pg::*wal-temp-cleanup-domain* nil)
                               (pg::*wal-new-segments* nil) (pg::*wal-page-cache* (make-hash-table :test #'equal))
                               (pg::*wal-page-cache-xids* (make-hash-table :test #'equal))
                               (pg::*wal-xid-first-lsn* (make-hash-table :test #'eql))
                               (pg::*wal-snapshot-retention-pins* (make-hash-table :test #'eq))
                               (pg::*wal-replication-slots* (make-hash-table :test #'equal))
                               (pg::*clog-stream* nil) (pg::*next-xid* 3) (pg::*xid-batch-end* 3)
                               (pg::*active-xids* nil) (pg::*xid-wrap-pending* nil) (pg::*xid-wrap-completed-through* nil)
                               (pg::*pm-requested-mode* pg::+no-shutdown+) (pg::*accept-stop-requested* nil)
                               (pg::*shutdown-finalizing-p* nil) (pg::*shutdown-finished* nil)
                               (pg::*xid-reservation-test-hook* nil))
      (unwind-protect
           (progn
             (pg::wal-init)
             (pg::xact-init :initialize t)
             (funcall function))
        (unwind-protect
             (progn
               (pg::dispose-page-publication-test-owner pg::*wal-pending-page-publication*)
               (pg::clear-wal-test-page-cache))
          (when pg::*wal-output-stream* (close pg::*wal-output-stream*))
          (when pg::*clog-stream* (close pg::*clog-stream*)))))))

(defun restart-wal-allocation-fixture ()
  "Reopen the fixture's durable files as a fresh process would.
A live process must keep refusing WAL operations after a publication failure.
The failed process's health flags do not survive a crash."
  (close pg::*wal-output-stream*)
  (close pg::*clog-stream*)
  (setf pg::*wal-output-stream* nil
        pg::*clog-stream* nil
        pg::*wal-ready* nil
        pg::*wal-poisoned* nil)
  (pg::wal-init)
  (pg::xact-init)
  (pg::wal-recover))

(deftest wal-allocation-fixture-restores-source-policy-incarnation
    (let* ((outer (gensym "OUTER-WAL-"))
           (pg::*wal-storage-incarnation* outer)
           (pg::*wal-logical-info* (pg::%make-wal-logical-info outer 1 t))
           (pg::*wal-fpw-state* nil)
           (pg::*wal-logical-policy* nil)
           (pg::*logical-capture-force* t)
           (saved pg::*wal-logical-info*)
           (cache (pg::%make-wal-logical-info-cache 1 t nil nil))
           (idle (pg::make-backend :pid 8101 :logical-info-cache cache))
           (abandoned (pg::make-backend :pid 8102 :logical-info-cache cache))
           (pg::*backend-registry* (make-hash-table :test #'eql))
           (pg::*shutdown-abandoned-backends* (list abandoned)))
      (setf (gethash 8101 pg::*backend-registry*) idle)
      (call-with-wal-allocation-fixture
       (lambda ()
         (ok (not (eq outer pg::*wal-storage-incarnation*)))
         (ok (not (eq saved pg::*wal-logical-info*)))
         (ok (eq pg::*wal-storage-incarnation*
                 (pg::wal-logical-info-incarnation pg::*wal-logical-info*)))
         (ok (not (pg::wal-logical-info-enabled pg::*wal-logical-info*)))))
      (ok (eq cache (pg::backend-logical-info-cache idle)))
      (ok (eq cache (pg::backend-logical-info-cache abandoned)))
      (ok (eq outer pg::*wal-storage-incarnation*))
      (ok (eq saved pg::*wal-logical-info*))
      (ok pg::*logical-capture-force*)
      (ok (null pg::*wal-logical-policy*))
      (ok (null pg::*wal-fpw-state*))))

(defun call-with-resource-wal-fixture (function)
  (let ((pg::*wal-control-metadata* nil) (pg::*wal-insert-timeline* 1)
                                         (pg::*wal-checkpoint-timeline* 1) (pg::*wal-segment-namespace* :timeline)
                                         (pg::*wal-resource-parameters-test-hook* nil))
    (call-with-wal-allocation-fixture
     (lambda ()
       (setf pg::*wal-control-metadata* (pg::make-wal-control-metadata 42 4 0))
       (pg::wal-save-control-fields 0 0)
       (funcall function)))))

(deftest final-ddl-without-wal-keeps-only-the-commit-marker
    (call-with-resource-wal-fixture
     (lambda ()
       (let ((pg::*wal-ready* nil)
             (pg::*wal-control-metadata* nil))
         (pg::catalog-init :initialize t)
         (uiop:with-temporary-file (:stream stream :direction :io
                                    :element-type '(unsigned-byte 8))
           (let* ((pg::*relation-streams* (make-hash-table :test #'equal))
                  (pg::*backend* (pg::make-backend :stream stream))
                  (original (symbol-function 'pg::save-catalog))
                  (context nil))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'pg::save-catalog)
                          (lambda (&rest arguments)
                            (multiple-value-prog1 (apply original arguments)
                              (when (getf arguments :final-ddl-p)
                                (setf context (pg::backend-wal-obligation pg::*backend*))))))
                    (pg::exec-simple-query stream "CREATE TABLE ddl_no_wal (id int)")
                    (ok context)
                    (ok (pg::transaction-wal-obligation-final-ddl-p context))
                    (ok (null (pg::transaction-wal-obligation-final-ddl-end context)))
                    (ok (null (pg::transaction-wal-obligation-catalog-end context)))
                    (ok (null (pg::transaction-wal-obligation-source-id context)))
                    (ok (null (pg::backend-wal-obligation pg::*backend*)))
                    (ok (eq :idle (pg::backend-state pg::*backend*)))
                    (ok (pg::lookup-table "ddl_no_wal"))
                    (ok (plusp (file-length stream))))
               (setf (symbol-function 'pg::save-catalog) original)
               (pg::smgr-close-all))))))))

(defun call-with-synchronous-commit-test-state (function)
  (let ((pg::*wal-sender-registry* (make-hash-table :test #'eq))
        (pg::*physical-recovery-state* nil)
        (pg::*sync-replication-state* (pg::make-sync-replication-state :source-id :source-a)))
    (funcall function)))

(deftest synchronous-user-commit-waits-after-local-durability
    (dolist (action '(:acknowledged :write :apply :cancelled :timeout :terminated :source-changed :abnormal :warning-error))
      (call-with-synchronous-commit-test-state
       (lambda ()
         (pg::sync-replication-install-configuration "FIRST 1 (peer)" :source-a :source-a 0)
         (let* ((runtime pg::*sync-replication-state*)
                (registry pg::*wal-sender-registry*)
                (ready (sb-thread:make-semaphore :count 0))
                (backend nil) (xid nil) (observed nil) (result nil)
                (thread nil)
                (original (symbol-function 'pg::sync-replication-interruption))
                (notice (symbol-function 'pg::send-notice)))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::send-notice)
                        (lambda (&rest arguments)
                          (if (and (eq action :warning-error) (eq pg::*backend* backend))
                              (error "injected committed warning failure")
                              (apply notice arguments))))
                  (setf (symbol-function 'pg::sync-replication-interruption)
                        (lambda (owner)
                          (when (and (eq owner backend) (null observed))
                            (setf observed
                                  (list (= pg::+clog-committed+ (pg::clog-get xid))
                                        (eql xid (pg::backend-xid owner))
                                        (not (sb-thread:holding-mutex-p pg::*wal-lock*))
                                        (plusp pg::*live-operation-depth*)))
                            (sb-thread:signal-semaphore ready))
                          (when (eq action :abnormal) (error "injected committed wait failure"))
                          (funcall original owner)))
                  (setf thread
                        (sb-thread:make-thread
                         (lambda ()
                           (let ((pg::*sync-replication-state* runtime)
                                 (pg::*wal-sender-registry* registry))
                             (call-with-resource-wal-fixture
                              (lambda ()
                                (uiop:with-temporary-file
                                    (:stream stream :direction :io
                                     :element-type '(unsigned-byte 8))
                                  (let* ((pg::*backend* (pg::make-backend :stream stream))
                                         (condition nil))
                                    (pg::session-set-synchronous-commit
                                     (case action (:write "remote_write") (:apply "remote_apply") (t "on")))
                                    (setf backend pg::*backend*
                                          xid (pg::assign-xid backend)
                                          (pg::backend-dirty-relations backend) '(999))
                                    (handler-case
                                        (pg::with-live-operation (pg::commit-transaction))
                                      (error (failure) (setf condition failure)))
                                    (pg::send-command-complete stream "COMMIT")
                                    (when condition (pg::send-error-response stream condition))
                                    (setf result
                                          (list :committed (= pg::+clog-committed+ (pg::clog-get xid))
                                                :clean (null (pg::backend-xid backend))
                                                :healthy (not pg::*wal-poisoned*)
                                                :output (file-length stream)
                                                :suppressed (pg::backend-frontend-output-suppressed-reason backend)
                                                :fatal (and condition (pg::fatal-error-p condition))))))))))
                         :name "durable synchronous user commit"))
                  (unless (sb-thread:wait-on-semaphore ready :timeout 5)
                    (error "user commit did not reach synchronous wait"))
                  (ok (equal '(t t t t) observed)
                      "CLOG is committed while XID and admission remain owned outside WAL")
                  (ecase action
                    ((:acknowledged :write :apply)
                     (let* ((obligation (pg::backend-wal-obligation backend))
                            (end (pg::transaction-wal-obligation-user-end obligation))
                            (sender (pg::wal-sender-register
                                     (pg::make-backend :pid 1 :replication-mode :database
                                                       :application-name "peer"))))
                       (pg::wal-sender-set-state sender "streaming")
                       (pg::wal-sender-note-reply sender end end end 2)))
                    ((:cancelled :warning-error) (setf (pg::backend-cancel-pending backend) t))
                    (:timeout (setf (pg::backend-statement-deadline backend) 0))
                    (:terminated (setf (pg::backend-termination-pending backend) t))
                    (:abnormal nil)
                    (:source-changed
                     (pg::sync-replication-install-configuration "" :source-b :source-a 1)))
                  (sb-thread:join-thread thread :timeout 5 :default :pending)
                  (ok (not (sb-thread:thread-alive-p thread)))
                  (ok (getf result :committed))
                  (ok (getf result :clean))
                  (ok (getf result :healthy))
                  (if (member action '(:source-changed :terminated :abnormal :warning-error))
                      (progn (ok (zerop (getf result :output)))
                             (ok (getf result :suppressed))
                             (unless (member action '(:abnormal :warning-error)) (ok (getf result :fatal))))
                      (ok (plusp (getf result :output)))))
             (multiple-value-bind (source generation) (pg::sync-replication-configuration-state)
               (pg::sync-replication-install-configuration "" source source generation))
             (when thread (sb-thread:join-thread thread :timeout 5 :default :pending))
             (setf (symbol-function 'pg::sync-replication-interruption) original
                   (symbol-function 'pg::send-notice) notice)))))))

(deftest synchronous-user-commit-rejects-sticky-source-mismatch
    (call-with-synchronous-commit-test-state
     (lambda ()
       (call-with-resource-wal-fixture
        (lambda ()
          (uiop:with-temporary-file (:stream stream :direction :io
                                     :element-type '(unsigned-byte 8))
            (let* ((pg::*backend* (pg::make-backend :stream stream))
                   (obligation (pg::make-transaction-wal-obligation
                                :source-id :prior-source :catalog-end 32))
                   (xid (pg::assign-xid pg::*backend*)))
              (setf (pg::backend-wal-obligation pg::*backend*) obligation)
              (ok (handler-case
                      (progn (pg::commit-transaction) nil)
                    (pg::pg-error (condition) (pg::fatal-error-p condition))))
              (ok (pg::transaction-wal-obligation-source-changed-p obligation))
              (ok (null (pg::transaction-wal-obligation-user-end obligation)))
              (ok (= pg::+clog-committed+ (pg::clog-get xid)))
              (ok (null (pg::backend-xid pg::*backend*)))
              (ok (not pg::*wal-poisoned*))
              (pg::send-command-complete stream "COMMIT")
              (ok (zerop (file-length stream))))))))))

(deftest synchronous-user-commit-validates-mode-before-wal
    (dolist (mode '("local" "invalid"))
      (call-with-synchronous-commit-test-state
       (lambda ()
         (pg::sync-replication-install-configuration "FIRST 1 (peer)" :source-a :source-a 0)
         (call-with-resource-wal-fixture
          (lambda ()
            (let* ((pg::*backend* (pg::make-backend))
                   (xid (pg::assign-xid pg::*backend*))
                   (before pg::*wal-end-lsn*)
                   (failure nil))
              ;; Corrupt the raw binding deliberately to test the pre-WAL defensive check.
              (setf (gethash "synchronous_commit" (pg::backend-settings pg::*backend*)) mode
                    (pg::backend-dirty-relations pg::*backend*) '(999))
              (unwind-protect
                   (progn
                     (handler-case (pg::commit-transaction)
                       (error (condition) (setf failure condition)))
                     (if (string= mode "invalid")
                         (progn
                           (ok failure)
                           (ok (= before pg::*wal-end-lsn*))
                           (ok (= pg::+clog-in-progress+ (pg::clog-get xid)))
                           (ok (eql xid (pg::backend-xid pg::*backend*))))
                         (progn
                           (ok (null failure))
                           (ok (< before pg::*wal-end-lsn*))
                           (ok (= pg::+clog-committed+ (pg::clog-get xid)))
                           (ok (null (pg::backend-xid pg::*backend*)))))
                     (ok (not pg::*wal-poisoned*)))
                (when (pg::backend-xid pg::*backend*) (pg::abort-transaction))))))))))

(defun direct-publication-termination-test (kind &optional fault)
  (let* ((ready (sb-thread:make-semaphore))
         (release (sb-thread:make-semaphore))
         (backend (pg::make-backend :pid 98766 :read-only nil))
         (thread nil))
    (unwind-protect
         (progn
           (setf thread
                 (sb-thread:make-thread
                  (lambda ()
                    (let ((pg::*wal-lock* (sb-thread:make-mutex :name "direct publication WAL"))
                          (pg::*wal-temp-cleanup-domain* nil)
                          (pg::*xid-lock* (sb-thread:make-mutex :name "direct publication XID")))
                      (funcall
                       (if (eq kind :resource)
                           #'call-with-resource-wal-fixture
                           #'call-with-wal-allocation-fixture)
                       (lambda ()
                         (flet ((pause (point end)
                                  (declare (ignore end))
                                  (when (eq point :after-wal-flush)
                                    (sb-thread:signal-semaphore ready)
                                    (unless (sb-thread:wait-on-semaphore release :timeout 10)
                                      (error "direct publication barrier expired"))
                                    (when fault (error fault)))))
                           (let ((pg::*xid-reservation-test-hook* #'pause)
                                 (pg::*wal-resource-parameters-test-hook* #'pause))
                             (handler-case
                                 (progn
                                   (ecase kind
                                     (:resource
                                      (pg::wal-report-resource-parameters
                                       (pg::make-resource-parameters 100 8 10 0 128)))
                                     (:xid (pg::assign-xid)))
                                   :unexpected-success)
                               (pg::pg-error (condition)
                                 (list
                                  (pg::pg-error-sqlstate condition) pg::*wal-poisoned*
                                  (ecase kind
                                    (:resource
                                     (list (getf pg::*wal-control-metadata* :resource-parameters)
                                           (getf (nth-value 6 (pg::wal-read-control-fields))
                                                 :resource-parameters)))
                                    (:xid
                                     (list pg::*next-xid* pg::*xid-batch-end*
                                           (pg::load-next-xid) pg::*active-xids*)))))
                               (error (condition)
                                 (list :storage-error (eq condition fault) pg::*wal-poisoned*
                                       (= pg::*pm-requested-mode* pg::+fast-shutdown+))))))))))
                  :name "direct publication termination"))
           (setf (pg::backend-thread backend) thread)
           (assert (sb-thread:wait-on-semaphore ready :timeout 10))
           (let ((pg::*backend* nil)) (pg::terminate-backend backend))
           (sb-thread:join-thread thread :timeout 0.05 :default :pending)
           (sb-thread:signal-semaphore release)
           (sb-thread:join-thread thread :timeout 10 :default :timed-out))
      (sb-thread:signal-semaphore release)
      (when thread (ignore-errors (sb-thread:join-thread thread :timeout 12 :default nil))))))

(deftest resource-report-finishes-publication-before-backend-termination
    (ok (equal '("57P01" nil ((100 8 10 0 128) (100 8 10 0 128)))
               (direct-publication-termination-test :resource))))

(deftest xid-reservation-finishes-capacity-before-termination-without-allocating-an-id
    (ok (equal '("57P01" nil (3 1003 1003 nil))
               (direct-publication-termination-test :xid))))

(deftest direct-publication-storage-failure-wins-over-pending-termination
    (dolist (kind '(:resource :xid))
      (let ((fault (make-condition 'simple-error :format-control "injected publication I/O error")))
        (ok (equal '(:storage-error t t t)
                   (direct-publication-termination-test kind fault))))))

(defun xid-session-abort-p (start xid)
  "Check the WAL appended by END-BACKEND-SESSION after the allocation itself."
  (let ((records nil))
    (pg::wal-scan (lambda (record) (push record records)) start)
    (and (equal (list pg::+wal-record-abort+ pg::+wal-record-batch-start+)
                (mapcar #'pg::wal-record-type records))
         (= (pg::wal-record-end (first records)) pg::*wal-end-lsn* pg::*wal-durable-lsn*)
         (equal (list :abort xid pg::*wal-outcome-max-time* nil nil)
                (multiple-value-list (pg::wal-record-outcome (first records)))))))

(defun xid-owner-termination-test (fast)
  (let* ((ready (sb-thread:make-semaphore))
         (release (sb-thread:make-semaphore))
         (backend (pg::make-backend :pid 98767 :state :in-progress :read-only nil))
         (original (symbol-function 'pg::xid-allocate-under-lock))
         (allocated nil) (at-allocation nil) (owner-at-barrier nil) (thread nil))
    (unwind-protect
         (progn
           (setf (symbol-function 'pg::xid-allocate-under-lock)
                 (lambda (&rest arguments)
                   (let ((xid (apply original arguments)))
                     (when (eq pg::*backend* backend)
                       (setf allocated xid owner-at-barrier (pg::backend-xid backend)
                             at-allocation pg::*wal-end-lsn*)
                       (sb-thread:signal-semaphore ready)
                       (unless (sb-thread:wait-on-semaphore release :timeout 10)
                         (error "XID ownership barrier expired")))
                     xid)))
           (setf thread
                 (sb-thread:make-thread
                  (lambda ()
                    (let ((pg::*wal-lock* (sb-thread:make-mutex :name "XID owner WAL"))
                          (pg::*wal-temp-cleanup-domain* nil)
                          (pg::*xid-lock* (sb-thread:make-mutex :name "XID owner allocation"))
                          (pg::*logical-capture-xid-modes* (make-hash-table :test #'eql))
                          (pg::*logical-capture-arming* (make-hash-table :test #'eq)))
                      (call-with-wal-allocation-fixture
                       (lambda ()
                         (when fast
                           (let ((first (pg::assign-xid)))
                             (pg::clog-set first pg::+clog-aborted+ :fsync t)
                             (pg::release-xid first)))
                         (let ((pg::*backend* backend)
                               (before pg::*wal-end-lsn*))
                           (handler-case
                               (progn (pg::get-current-xid) :unexpected-success)
                             (pg::pg-error (condition)
                               (pg::end-backend-session)
                               (list (pg::pg-error-sqlstate condition)
                                     (eql owner-at-barrier allocated)
                                     (null pg::*active-xids*)
                                     (zerop (hash-table-count pg::*logical-capture-xid-modes*))
                                     (null (pg::backend-xid backend))
                                     (not pg::*wal-poisoned*)
                                     (= pg::*next-xid* (1+ allocated))
                                     (= (pg::clog-get allocated) pg::+clog-aborted+)
                                     (cond ((= before at-allocation) :preallocated)
                                           ((< before at-allocation) :reserved))
                                     (when (xid-session-abort-p at-allocation allocated) :aborted)))))))))
                  :name "XID owner termination"))
           (setf (pg::backend-thread backend) thread)
           (assert (sb-thread:wait-on-semaphore ready :timeout 10))
           (let ((pg::*backend* nil)) (pg::terminate-backend backend))
           (sb-thread:signal-semaphore release)
           (sb-thread:join-thread thread :timeout 10 :default :timed-out))
      (sb-thread:signal-semaphore release)
      (when thread (ignore-errors (sb-thread:join-thread thread :timeout 12 :default nil)))
      (setf (symbol-function 'pg::xid-allocate-under-lock) original))))

(deftest fast-xid-allocation-publishes-backend-owner-before-interruptible-return
    (ok (equal '("57P01" t t t t t t t :preallocated :aborted) (xid-owner-termination-test t))))

(deftest reserved-xid-allocation-publishes-backend-owner-before-interruptible-return
    (ok (equal '("57P01" t t t t t t t :reserved :aborted) (xid-owner-termination-test nil))))

(deftest xid-owner-refusal-does-not-reserve-or-consume-capacity
    (dolist (owner (list :invalid (pg::make-backend :read-only nil :xid 99)))
      (call-with-wal-allocation-fixture
       (lambda ()
         (let ((before (list pg::*next-xid* pg::*xid-batch-end* pg::*wal-end-lsn*
                             pg::*wal-durable-lsn* (copy-list pg::*active-xids*))))
           (ok (intake-fails-p (lambda () (pg::assign-xid owner))))
           (ok (equal before (list pg::*next-xid* pg::*xid-batch-end* pg::*wal-end-lsn*
                                   pg::*wal-durable-lsn* pg::*active-xids*)))
           (ok (not pg::*wal-poisoned*)))))))

(deftest owned-xid-allocation-is-idempotent-through-get-current-xid
    (call-with-wal-allocation-fixture
     (lambda ()
       (let* ((pg::*logical-capture-xid-modes* (make-hash-table :test #'eql))
              (owner (pg::make-backend :read-only nil :state :in-progress))
              (xid (pg::assign-xid owner))
              (before pg::*wal-end-lsn*))
         (ok (= 3 xid (pg::backend-xid owner)))
         (ok (intake-fails-p (lambda () (pg::assign-xid owner))))
         (let ((pg::*backend* owner))
           (ok (= xid (pg::get-current-xid) (pg::get-current-xid)))
           (ok (= before pg::*wal-end-lsn*))
           (pg::end-backend-session))
         (ok (= 4 pg::*next-xid*))
         (ok (xid-session-abort-p before xid))
         (ok (null pg::*active-xids*))
         (ok (zerop (hash-table-count pg::*logical-capture-xid-modes*)))))))

(deftest raw-xid-allocation-keeps-backend-ownership-explicit
    (call-with-wal-allocation-fixture
     (lambda ()
       (let* ((pg::*logical-capture-xid-modes* (make-hash-table :test #'eql))
              (pg::*backend* (pg::make-backend :read-only nil :state :in-progress))
              (raw (pg::assign-xid)))
         (ok (= 3 raw))
         (ok (null (pg::backend-xid pg::*backend*)))
         (pg::clog-set raw pg::+clog-aborted+ :fsync t)
         (pg::release-xid raw)
         (ok (= 4 (pg::get-current-xid) (pg::backend-xid pg::*backend*)))
         (pg::end-backend-session)
         (ok (null pg::*active-xids*))
         (ok (zerop (hash-table-count pg::*logical-capture-xid-modes*)))))))

(deftest primary-resource-report-flushes-before-publication-and-skips-unchanged-values
    (call-with-resource-wal-fixture
     (lambda ()
       (let* ((parameters (pg::make-resource-parameters 100 8 10 0 128))
              (events nil)
              (pg::*wal-resource-parameters-test-hook*
                (lambda (point end)
                  (let ((metadata (nth-value 6 (pg::wal-read-control-fields))))
                    (push point events)
                    (ok (= 96 end pg::*wal-durable-lsn*))
                    (if (eq point :after-wal-flush)
                        (ok (null (getf metadata :resource-parameters)))
                        (ok (equal '(100 8 10 0 128) (getf metadata :resource-parameters))))))))
         (ok (= 96 (pg::wal-report-resource-parameters parameters)))
         (ok (equal '(:after-control-save :after-wal-flush) events))
         (ok (= 96 (pg::wal-report-resource-parameters parameters)))
         (ok (= 2 (length events)))
         (let ((records nil))
           (pg::wal-scan (lambda (record) (push record records)))
           (ok (equal '(6 16) (mapcar #'pg::wal-record-type (nreverse records)))))
         (ok (= 96 (getf pg::*wal-control-metadata* :resource-lsn)))
         (ok (= 1 (getf pg::*wal-control-metadata* :resource-timeline)))))))

(deftest primary-resource-report-crash-gap-is-repaired-from-flushed-wal
    (dolist (point '(:after-wal-flush :after-control-save))
      (call-with-resource-wal-fixture
       (lambda ()
         (let ((pg::*wal-resource-parameters-test-hook*
                 (lambda (stage end)
                   (declare (ignore end))
                   (when (eq stage point) (error "injected resource publication failure")))))
           (ok (intake-fails-p
                (lambda () (pg::wal-report-resource-parameters
                            (pg::make-resource-parameters 100 8 10 0 128))))))
         (ok pg::*wal-poisoned*)
         (ok (= 96 pg::*wal-durable-lsn*))
         (restart-wal-allocation-fixture)
         (ok (not pg::*wal-poisoned*))
         (ok (equal '(100 8 10 0 128) (getf pg::*wal-control-metadata* :resource-parameters)))
         (ok (= 96 (getf (nth-value 6 (pg::wal-read-control-fields)) :resource-lsn)))))))

(deftest primary-resource-report-nonlocal-exit-fences-further-writes
    (call-with-resource-wal-fixture
     (lambda ()
       (let ((pg::*wal-resource-parameters-test-hook*
               (lambda (point end)
                 (declare (ignore end))
                 (when (eq point :after-wal-flush) (throw 'abandoned :abandoned)))))
         (ok (eq :abandoned
                 (catch 'abandoned
                   (pg::wal-report-resource-parameters (pg::make-resource-parameters 100 8 10 0 128))))))
       (ok pg::*wal-poisoned*)
       (ok (null (getf pg::*wal-control-metadata* :resource-parameters)))
       (ok (intake-fails-p
            (lambda () (pg::wal-report-resource-parameters (pg::make-resource-parameters 100 8 10 0 128))))))))

(deftest primary-resource-recovery-restores-the-latest-tuple-including-decreases
    (call-with-resource-wal-fixture
     (lambda ()
       (dolist (values '((100 8 10 0 128) (200 16 20 4 256) (50 4 5 0 64)))
         (pg::wal-report-resource-parameters (apply #'pg::make-resource-parameters values)))
       (ok (zerop pg::*wal-checkpoint-lsn*))
       (ok (= 288 (getf pg::*wal-control-metadata* :resource-lsn)))
       (restart-wal-allocation-fixture)
       (ok (equal '(50 4 5 0 64) (getf pg::*wal-control-metadata* :resource-parameters)))
       (ok (= 288 (pg::wal-report-resource-parameters (pg::make-resource-parameters 50 4 5 0 64))))
       (ok (= 288 pg::*wal-end-lsn*)))))

(deftest primary-resource-publication-readback-failure-keeps-old-memory-and-fences-writes
    (call-with-resource-wal-fixture
     (lambda ()
       (let* ((read-control (symbol-function 'pg::wal-read-control-fields))
              (prior nil)
              (flush-count 0)
              (pg::*wal-resource-parameters-test-hook*
                (lambda (point end)
                  (when (eq point :after-wal-flush)
                    (incf flush-count)
                    (ok (= 96 end pg::*wal-durable-lsn*))
                    (ok (null (getf pg::*wal-control-metadata* :resource-parameters)))
                    (setf prior (copy-tree pg::*wal-control-metadata*))))))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::wal-read-control-fields)
                      (lambda ()
                        (values pg::*wal-checkpoint-lsn* pg::*wal-durable-lsn*
                                pg::*wal-checkpoint-snapshot* pg::*wal-insert-timeline*
                                pg::*wal-checkpoint-timeline* pg::*wal-segment-namespace* prior)))
                (ok (intake-fails-p
                     (lambda () (pg::wal-report-resource-parameters
                                 (pg::make-resource-parameters 100 8 10 0 128)))))
                (ok (= 1 flush-count))
                (ok pg::*wal-poisoned*)
                (ok (equal prior pg::*wal-control-metadata*)))
           (setf (symbol-function 'pg::wal-read-control-fields) read-control)))
       (ok (equal '(100 8 10 0 128)
                  (getf (nth-value 6 (pg::wal-read-control-fields)) :resource-parameters))))))

(deftest primary-resource-report-ordinary-refusals-do-not-start-a-wal-batch
    (call-with-resource-wal-fixture
     (lambda ()
       (ok (intake-fails-p (lambda () (pg::wal-report-resource-parameters nil))))
       (let ((pg::*wal-ready* nil))
         (ok (intake-fails-p
              (lambda () (pg::wal-report-resource-parameters (pg::make-resource-parameters 100 8 10 0 128))))))
       (ok (not pg::*wal-poisoned*))
       (ok (= 0 pg::*wal-end-lsn* pg::*wal-durable-lsn*)))))

(deftest logical-reader-validates-resource-records-without-publishing-applied-facts
    (dolist (mixed '(nil t))
      (call-with-resource-wal-fixture
       (lambda ()
         (let* ((owner (gensym "RESOURCE-READER"))
                (pg::*wal-logical-slot-owner* owner)
                (pg::*wal-logical-slot-read-progress* nil)
                (slot (pg::make-wal-replication-slot
                       :name "resource" :database-oid 1 :restart-lsn 0
                       :consistent-lsn 0 :confirmed-flush-lsn 0 :active-owner owner)))
           (setf (gethash "resource" pg::*wal-replication-slots*) slot)
           (pg::wal-append-batch-start)
           (when mixed
             (pg::wal-append-record pg::+wal-record-pages+ 0 (pg::wal-encode-page-images nil 0)))
           (pg::wal-append-record pg::+wal-record-parameter-change+ 0
                                  (pg::wal-encode-resource-parameters
                                   (pg::make-resource-parameters 100 8 10 0 128)))
           (pg::wal-flush)
           (if mixed
               (ok (intake-fails-p (lambda () (pg::wal-logical-slot-read-transactions "resource"))))
               (multiple-value-bind (transactions progress)
                   (pg::wal-logical-slot-read-transactions "resource")
                 (ok (null transactions))
                 (ok (= progress pg::*wal-durable-lsn*))))
           (ok (null (getf pg::*wal-control-metadata* :resource-parameters))))))))

(deftest resource-resume-boundary-rejects-mixed-malformed-and-unstarted-metadata
    (dolist (mode '(:valid :mixed :malformed :unstarted :invalid-marker))
      (call-with-resource-wal-fixture
       (lambda ()
         (let ((slot (pg::make-wal-replication-slot :name "resource" :database-oid 1 :restart-lsn 0
                                                    :consistent-lsn 0 :confirmed-flush-lsn 0))
               (payload (pg::wal-encode-resource-parameters (pg::make-resource-parameters 100 8 10 0 128))))
           (unless (eq mode :unstarted)
             (if (eq mode :invalid-marker)
                 (pg::wal-append-record pg::+wal-record-batch-start+ 3
                                        (make-array 0 :element-type '(unsigned-byte 8)))
                 (pg::wal-append-batch-start)))
           (when (eq mode :mixed)
             (pg::wal-append-record pg::+wal-record-pages+ 0 (pg::wal-encode-page-images nil 0)))
           (when (eq mode :malformed) (setf (aref payload 28) 1))
           (pg::wal-append-record pg::+wal-record-parameter-change+ 0 payload)
           (pg::wal-flush)
           (if (eq mode :valid)
               (ok (pg::wal-slot-terminal-ack-p slot pg::*wal-durable-lsn*))
               (ok (intake-fails-p
                    (lambda () (pg::wal-slot-terminal-ack-p slot pg::*wal-durable-lsn*)))))
           (ok (null (getf pg::*wal-control-metadata* :resource-parameters))))))))

(deftest resource-checkpoint-captures-the-frozen-primary-fact-and-real-record-size
    (call-with-resource-wal-fixture
     (lambda ()
       (let ((pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*physical-source-pins* (make-hash-table :test #'equal))
             (pg::*wal-prev-timeline* 1))
         (ensure-directories-exist (merge-pathnames "base/placeholder" pg::*pgdata*))
         (pg::wal-report-resource-parameters (pg::make-resource-parameters 100 8 10 0 128))
         (pg::wal-checkpoint-core)
         (let* ((snapshot (copy-tree pg::*wal-checkpoint-snapshot*))
                (fields (multiple-value-list (pg::wal-read-control-fields)))
                (record (pg::wal-read-checkpoint-record 128 312)))
           (ok (= 128 (getf snapshot :start)))
           (ok (= 312 (getf snapshot :end) pg::*wal-durable-lsn*))
           ;; The native checkpoint also stores the outcome clock for PITR.
           (ok (= pg::+wal-empty-outcome-time+ (getf snapshot :outcome-max-time)))
           (ok (= 0 (getf snapshot :oldest-commit-ts-xid)
                  (getf snapshot :newest-commit-ts-xid)))
           (ok (= 152 (length (pg::wal-record-payload record))))
           (ok (equal snapshot (pg::wal-checkpoint-record-snapshot record)))
           (ok (equal snapshot (third fields)))
           (ok (= 96 (getf snapshot :resource-lsn)))
           (ok (equal '(100 8 10 0 128) (getf snapshot :resource-parameters)))
           (ok (equal (pg::wal-copy-control-resource-fields snapshot)
                      (pg::physical-recovery-check-checkpoint-resources snapshot (seventh fields))))
           (pg::wal-report-resource-parameters (pg::make-resource-parameters 50 4 5 0 64))
           (ok (equal '(100 8 10 0 128) (getf pg::*wal-checkpoint-snapshot* :resource-parameters)))
           (ok (intake-fails-p
                (lambda ()
                  (pg::physical-recovery-check-checkpoint-resources snapshot pg::*wal-control-metadata*))))
           (pg::wal-checkpoint-core)
           (ok (equal '(50 4 5 0 64) (getf pg::*wal-checkpoint-snapshot* :resource-parameters)))
           (ok (= 408 (getf pg::*wal-checkpoint-snapshot* :resource-lsn))))))))

(deftest resource-checkpoint-placement-plans-the-extension-before-rotation
    (let* ((cursor (- pg::+wal-segment-size+ 160))
           (facts '(:resource-parameters (100 8 10 0 128) :resource-lsn 96 :resource-timeline 1)))
      (ok (= cursor (pg::wal-record-start-after cursor (pg::wal-checkpoint-record-size))))
      (ok (= pg::+wal-segment-size+
             (pg::wal-record-start-after cursor (pg::wal-checkpoint-record-size facts))))))

(deftest resource-checkpoint-base-proof-requires-exact-copy-and-ancestor-origin
    (with-physical-store-directory (root)
      (let ((pg::*pgdata* root))
        (pg::wal-ensure-directory-durable (pg::wal-directory))
        (pg::timeline-write-history 2 1 64 "first fork")
        (pg::timeline-write-history 3 2 256 "second fork")
        (pg::timeline-write-history 4 1 256 "sibling fork")
        (let* ((snapshot '(:version 2 :start 320 :end 488 :redo 320 :next-xid 3 :xid-reserved-through 2
                           :next-oid nil :time 0 :timeline 3 :prev-timeline 2 :oldest-active-xid 0
                           :resource-parameters (100 8 10 0 128) :resource-lsn 128 :resource-timeline 2))
               (metadata (append (pg::make-wal-control-metadata 42 4 0)
                                 (pg::wal-copy-control-resource-fields snapshot))))
          (ok (pg::wal-checkpoint-snapshot-valid-p snapshot))
          (let ((facts (pg::physical-recovery-check-checkpoint-resources snapshot metadata)))
            (ok (equal (getf snapshot :resource-parameters) (getf facts :resource-parameters)))
            (setf (first (getf facts :resource-parameters)) 101)
            (ok (= 100 (first (getf snapshot :resource-parameters)))))
          (dolist (change '((:resource-parameters (50 4 5 0 64)) (:resource-lsn 127) (:resource-timeline 1)))
            (let ((different (copy-tree metadata)))
              (setf (getf different (first change)) (second change))
              (ok (intake-fails-p
                   (lambda () (pg::physical-recovery-check-checkpoint-resources snapshot different))))))
          (let ((sibling (copy-tree snapshot)))
            (setf (getf sibling :resource-timeline) 1)
            (ok (pg::wal-checkpoint-snapshot-valid-p sibling))
            (ok (intake-fails-p
                 (lambda ()
                   (pg::physical-recovery-check-checkpoint-resources
                    sibling (pg::wal-copy-control-resource-fields sibling))))))
          (let ((sibling (copy-tree snapshot)))
            (setf (getf sibling :timeline) 4 (getf sibling :prev-timeline) 1)
            (ok (pg::wal-checkpoint-snapshot-valid-p sibling))
            (ok (intake-fails-p
                 (lambda ()
                   (pg::physical-recovery-check-checkpoint-resources
                    sibling (pg::wal-copy-control-resource-fields sibling))))))
          (dolist (end '(64 65))
            (let ((boundary (copy-tree snapshot)))
              (setf (getf boundary :resource-lsn) end (getf boundary :resource-timeline) 1)
              (if (= end 64)
                  (ok (pg::timeline-check-resource-origin boundary (pg::timeline-read-history 3)))
                  (ok (intake-fails-p
                       (lambda ()
                         (pg::timeline-check-resource-origin boundary (pg::timeline-read-history 3))))))))
          (ok (null (pg::physical-recovery-check-checkpoint-resources nil metadata)))
          (ok (intake-fails-p
               (lambda () (pg::physical-recovery-check-checkpoint-resources snapshot nil))))
          (ok (null (pg::physical-recovery-check-checkpoint-resources nil nil)))))))

(deftest xid-allocation-flushes-reservation-once-before-using-capacity
    (call-with-wal-allocation-fixture
     (lambda ()
       (ok (= 3 (pg::assign-xid)))
       (ok (= 1003 (pg::load-next-xid)))
       (ok (= 1002 pg::*wal-xid-reserved-through*))
       (ok (= 72 pg::*wal-durable-lsn*))
       (let ((records nil))
         (pg::wal-scan (lambda (record) (push record records)))
         (ok (equal '(6 12) (mapcar #'pg::wal-record-type (nreverse records)))))
       (ok (= 4 (pg::assign-xid)))
       (ok (= 72 pg::*wal-durable-lsn*)))))

(deftest xid-reservation-flush-before-control-failure-never-hands-out-an-id
    (dolist (point '(:after-wal-flush :after-control-save))
      (call-with-wal-allocation-fixture
       (lambda ()
         (let ((pg::*xid-reservation-test-hook*
                 (lambda (stage end)
                   (declare (ignore end))
                   (when (eq stage point) (error "injected reservation publication failure")))))
           (ok (intake-fails-p #'pg::assign-xid)))
         (ok pg::*wal-poisoned*)
         (ok (= 3 pg::*next-xid* pg::*xid-batch-end*))
         (ok (= (if (eq point :after-wal-flush) 3 1003) (pg::load-next-xid)))
         (ok (null pg::*active-xids*))
         (ok (intake-fails-p #'pg::assign-xid))
         (restart-wal-allocation-fixture)
         (ok (= 1003 pg::*next-xid* pg::*xid-batch-end* (pg::load-next-xid)))
         (ok (= 1002 pg::*wal-xid-reserved-through*))))))

(deftest ordinary-wrap-refusal-does-not-poison-wal
    (call-with-wal-allocation-fixture
     (lambda ()
       ;; Another writer can consume the last old XID after statement admission.
       (let* ((pg::*xid-wrap-failure* nil)
              (last-xid (1- pg::+xid-cycle+))
              (boundary (pg::xid-next-epoch-boundary last-xid)))
         (setf pg::*next-xid* last-xid pg::*xid-batch-end* boundary)
         (pg::prepare-xid-wraparound-for-statement (pg::make-backend))
         (let ((other (pg::assign-xid)))
           (unwind-protect
                (progn
                  (ok (= other last-xid))
                  (ok (= pg::*next-xid* boundary)))
             (pg::release-xid other))))
       (ok (equal "55000" (recovery-state-of #'pg::assign-xid)))
       (ok (not pg::*wal-poisoned*))
       (ok (zerop pg::*wal-durable-lsn*)))))

(deftest reservation-nonlocal-exit-fences-before-any-id-handoff
    (dolist (point '(:after-wal-flush :after-capacity-publication))
      (call-with-wal-allocation-fixture
       (lambda ()
         (let ((pg::*xid-reservation-test-hook*
                 (lambda (stage end)
                   (declare (ignore end))
                   (when (eq stage point) (throw 'abandoned :abandoned)))))
           (ok (eq :abandoned (catch 'abandoned (pg::assign-xid)))))
         (ok pg::*wal-poisoned*)
         (ok (= 3 pg::*next-xid*))
         (ok (= (if (eq point :after-wal-flush) 3 1003) (pg::load-next-xid)))
         (ok (null pg::*active-xids*))
         (ok (intake-fails-p #'pg::assign-xid))))))

(deftest allocation-waiter-rechecks-poison-after-acquiring-xid-lock
    (call-with-wal-allocation-fixture
     (lambda ()
       (pg::assign-xid)
       (let ((check (symbol-function 'pg::wal-check-healthy)) (first t))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::wal-check-healthy)
                      (lambda ()
                        (funcall check)
                        ;; Model a concurrent failure after this thread's early check.
                        (when first (setf first nil pg::*wal-poisoned* t))))
                (ok (intake-fails-p #'pg::assign-xid))
                (ok (= 4 pg::*next-xid*))
                (ok (equal '(3) pg::*active-xids*)))
           (setf (symbol-function 'pg::wal-check-healthy) check))))))

(deftest reservation-validation-rejects-bad-batch-markers
    (dolist (marker (list (list pg::+wal-record-batch-start+ #(1))
                          (list pg::+wal-record-batch-start+ (empty-octets) 3)))
      (ok (intake-fails-p
           (lambda ()
             (history-drop-proof (list marker (list pg::+wal-record-xid-reservation+
                                                    (pg::wal-encode-xid-reservation 2002)))))))))

(deftest reservation-replay-on-standby-preserves-immutable-control-and-visibility
    (call-with-wal-allocation-fixture
     (lambda ()
       (let ((pg::*physical-recovery-state* (list :phase 2))
             (pg::*next-xid* 50) (pg::*xid-batch-end* 50)
             (before (pg::recovery-read-bytes (pg::control-path))))
         (pg::with-physical-replay-staging ()
           (pg::wal-replay-record
            (pg::make-wal-record :version pg::+wal-version+ :type pg::+wal-record-batch-start+
                                 :start 0 :end 32 :xid 0 :payload (empty-octets)))
           (pg::wal-replay-record
            (pg::make-wal-record :version pg::+wal-version+ :type pg::+wal-record-xid-reservation+
                                 :start 32 :end 72 :xid 0
                                 :payload (pg::wal-encode-xid-reservation 2002))))
         (ok (= 50 pg::*next-xid* pg::*xid-batch-end*))
         (ok (equalp before (pg::recovery-read-bytes (pg::control-path))))))))

(deftest reservation-history-never-completes-a-page-or-unstarted-batch
    (let ((payload (pg::wal-encode-xid-reservation 2002)))
      (ok (zerop (hash-table-count (history-drop-proof
                                    (history-batch pg::+wal-record-xid-reservation+ payload)))))
      (ok (intake-fails-p
           (lambda () (history-drop-proof (list (list pg::+wal-record-xid-reservation+ payload))))))
      (ok (intake-fails-p
           (lambda ()
             (history-drop-proof
              (list (list pg::+wal-record-batch-start+ (empty-octets))
                    (list pg::+wal-record-pages+ (pg::wal-encode-page-images nil 0))
                    (list pg::+wal-record-xid-reservation+ payload))))))))

(deftest reservation-wal-header-rejects-pre-v7-type-with-valid-crc
    (let ((bytes (pg::wal-encode-record pg::+wal-record-xid-reservation+ 0 0
                                        (pg::wal-encode-xid-reservation 2002))))
      (ok (= 2002 (pg::wal-xid-reservation-record-bound (pg::wal-decode-record bytes 0))))
      (pg::wal-set-u16 bytes 4 6) (pg::wal-set-u32 bytes 28 0)
      (pg::wal-set-u32 bytes 28 (pg::wal-crc32 bytes))
      (ok (intake-fails-p (lambda () (pg::wal-decode-record bytes 0))))))

(deftest native-checkpoint-snapshot-survives-streaming-intake
    (let* ((snapshot (sample-checkpoint-snapshot
                      :version 2 :start 0 :end (pg::wal-checkpoint-record-size) :redo 0))
           (bytes (pg::wal-encode-record pg::+wal-record-checkpoint+ 0 0
                                         (pg::wal-encode-checkpoint-snapshot snapshot)))
           (records (pg::physical-wal-decode-input (pg::make-physical-wal-decoder) 0 bytes)))
      (ok (= 1 (length records)))
      (ok (= pg::+wal-version+ (pg::wal-record-version (first records))))
      (ok (equal snapshot (pg::wal-checkpoint-record-snapshot (first records))))))

(deftest reservation-restartpoint-format-preserves-v4-proof-and-rejects-older-metadata
    (call-with-restartpoint-fixture
     (lambda (root store)
       (declare (ignore root store))
       (let* ((catalog (pg::recovery-read-bytes (pg::catalog-path)))
              (metadata (pg::physical-restartpoint-metadata 77 catalog))
              (proof (list :version 1 :through 96 :bound 1002 :complete t)))
         (setf (getf metadata :source-reservation) proof)
         (multiple-value-bind (decoded bytes)
             (pg::physical-restartpoint-decode (pg::physical-restartpoint-encode metadata catalog))
           (ok (pg::physical-restartpoint-check-metadata decoded bytes pg::*physical-recovery-state*))
           (ok (equal proof (getf decoded :source-reservation))))
         (dolist (version '(1 2 3))
           (let ((retired (copy-list metadata)))
             (setf (getf retired :version) version)
             (ok (intake-fails-p
                  (lambda () (pg::physical-restartpoint-encode retired catalog))))))
         (setf (getf proof :through) 97)
         (ok (intake-fails-p
              (lambda () (pg::physical-restartpoint-check-metadata metadata catalog pg::*physical-recovery-state*))))))))

(deftest replay-without-restartpoint-restores-base-visibility-before-historical-reservations
    (call-with-restartpoint-fixture
     (lambda (root store)
       (declare (ignore root))
       (setf (getf pg::*physical-recovery-state* :files) '(("base/900" 32 0))
             (getf pg::*physical-recovery-state* :observed-next-xid) 2000
             (getf pg::*physical-recovery-state* :source-reservation)
             (list :version 1 :through 32 :bound 1002 :complete t)
             pg::*next-xid* 2000 pg::*xid-batch-end* 2000)
       (ok (= 32 (pg::physical-restartpoint-prepare-storage store)))
       (ok (= 50 pg::*next-xid* pg::*xid-batch-end*))
       (ok (= 1003 (pg::load-next-xid)))
       (ok (< pg::*next-xid* (pg::load-next-xid)))
       (ok (= 2000 (getf pg::*physical-recovery-state* :observed-next-xid)))
       (let ((record (pg::wal-decode-record (sample-physical-record 32) 32)))
         (ok (pg::physical-source-reservation-next
              (getf pg::*physical-recovery-state* :source-reservation) record pg::*next-xid*))))))

(deftest logical-reader-advances-through-reservation-only-batches-and-rejects-mixed-ones
    (dolist (mixed '(nil t))
      (call-with-wal-allocation-fixture
       (lambda ()
         (let* ((owner (gensym "READER"))
                (pg::*wal-logical-slot-owner* owner)
                (pg::*wal-logical-slot-read-progress* nil)
                (slot (pg::make-wal-replication-slot
                       :name "allocation" :database-oid 1 :restart-lsn 0
                       :consistent-lsn 0 :confirmed-flush-lsn 0 :active-owner owner)))
           (setf (gethash "allocation" pg::*wal-replication-slots*) slot)
           (pg::wal-append-batch-start)
           (when mixed
             (pg::wal-append-record pg::+wal-record-pages+ 0 (pg::wal-encode-page-images nil 0)))
           (pg::wal-append-record pg::+wal-record-xid-reservation+ 0
                                  (pg::wal-encode-xid-reservation 2002))
           (pg::wal-flush)
           (if mixed
               (ok (intake-fails-p (lambda () (pg::wal-logical-slot-read-transactions "allocation"))))
               (multiple-value-bind (transactions progress)
                   (pg::wal-logical-slot-read-transactions "allocation")
                 (ok (null transactions))
                 (ok (= progress pg::*wal-durable-lsn*)))))))))

(deftest checkpoint-and-recovery-control-preserve-exhausted-next-xid
    (let* ((end 18446744073709551616)
           (snapshot (sample-checkpoint-snapshot :version 2 :next-xid end
                                                 :xid-reserved-through (1- end)
                                                 :oldest-active-xid end))
           (bytes (pg::wal-encode-checkpoint-snapshot snapshot)))
      (ok (= 88 (length bytes)))
      (ok (equal snapshot (pg::wal-decode-checkpoint-snapshot bytes)))
      (ok (= 3 (pg::wal-u32 bytes 84)))
      (ok (zerop (pg::wal-u64 bytes 32)))
      (ok (zerop (pg::wal-u64 bytes 72)))
      (let ((control (pg::physical-recovery-decode-control
                      (pg::physical-recovery-control-image 2 123 1 456 32 96 end))))
        (ok (= 3 (getf control :control-version)))
        (ok (= end (getf control :next-xid)))))
  (let* ((pg::*next-xid* 18446744073709551616)
         (pg::*xid-batch-end* 18446744073709551616)
         (pg::*active-xids* nil) (pg::*catalog* nil)
         (snapshot (pg::wal-capture-checkpoint-snapshot 32)))
    (ok (= 2 (getf snapshot :version)))
    (ok (= pg::*next-xid*
           (getf (pg::wal-decode-checkpoint-snapshot
                  (pg::wal-encode-checkpoint-snapshot snapshot)) :next-xid)))))

(deftest checkpoint-visibility-uses-actual-counter-not-reserved-capacity
    (let* ((actual (- 4294967296 1000))
           (snapshot (sample-checkpoint-snapshot :version 2 :next-xid actual
                                                 :xid-reserved-through 4294967298
                                                 :oldest-active-xid actual))
           (record (pg::make-wal-record :version pg::+wal-version+ :type pg::+wal-record-checkpoint+
                                        :start 32 :end 152 :xid 0
                                        :payload (pg::wal-encode-checkpoint-snapshot snapshot))))
      (ok (= actual (pg::physical-replay-observed-next-xid record 3)))
      (ok (< (pg::physical-replay-observed-next-xid record 3)
             (1+ (getf snapshot :xid-reserved-through))))))
