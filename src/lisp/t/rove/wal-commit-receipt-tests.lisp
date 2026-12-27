;;;; wal-commit-receipt-tests.lisp -- Commit receipts, catalog boundaries, and WAL fencing.

(in-package #:pg)

(rove:deftest test-wal-commit-returns-own-terminal-end
    (let* ((directory (merge-pathnames
                       (format nil "pg-commit-end-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*pgdata* (merge-pathnames "data/" directory))
           (*clog-stream* nil) (*clog-pending-commits* (make-hash-table :test #'eql))
           (*wal-pending-page-publication-tail* nil)
           (*physical-recovery-failed-p* nil)
           (*backend* nil)
           (*wal-ready* t)
           (*wal-poisoned* nil)
           (*wal-output-stream* nil)
           (*wal-dirty-store* nil)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*wal-end-lsn* 100) (*wal-durable-lsn* 100) (*wal-pending-page-publication* nil)
           (names '(wal-append-running-xacts-under-lock wal-append-batch-start
                    wal-append-record wal-flush wal-slot-record-xid-commit-under-wal-lock))
           (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
           (terminal nil)
           (flushed nil)
           (callback nil))
      (ensure-directories-exist *pgdata*)
      (unwind-protect
           (progn
             (clog-init :initialize t)
             (setf (symbol-function 'wal-append-running-xacts-under-lock)
                   (lambda (xid) (declare (ignore xid)))
                   (symbol-function 'wal-append-batch-start) (lambda () 100)
                   (symbol-function 'wal-append-record)
                   (lambda (type xid payload)
                     (rove:ok (= type +wal-record-commit+))
                     (rove:ok (= xid 44))
                     (setf terminal (incf *wal-end-lsn* (+ +wal-header-size+ (length payload)))))
                   (symbol-function 'wal-flush) (lambda () (setf flushed t *wal-durable-lsn* *wal-end-lsn*))
                   (symbol-function 'wal-slot-record-xid-commit-under-wal-lock)
                   (lambda (xid lsn)
                     (rove:ok (= xid 44))
                     (rove:ok (= lsn terminal))))
             (let ((end (wal-commit-transaction
                         44 (lambda (end)
                              (rove:ok (= end terminal))
                              (rove:ok flushed)
                              (setf callback t)
                              (incf *wal-end-lsn* 1000))
                         :source-id :fixture-source)))
               (rove:ok callback)
               (rove:ok (eql end terminal)
                        "return the transaction terminal, not subsequent global WAL progress"))
             (let ((*wal-ready* nil))
               (rove:ok (null (wal-commit-transaction 45 (lambda (end) (rove:ok (null end)))))
                        "a no-WAL commit has no replication boundary")))
        (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry)))
        (dispose-page-publication-test-owner *wal-pending-page-publication*)
        (when *clog-stream* (close *clog-stream*))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(defun commit-receipt-test-result (&key (source :source-a) (supply-source t) fault)
  (let* ((directory (merge-pathnames
                     (format nil "pg-commit-receipt-~d-~d/" (sb-posix:getpid) (random 1000000))
                     (uiop:temporary-directory)))
         (*query-temp-directory* directory)
         (*pgdata* (merge-pathnames "data/" directory))
         (*clog-stream* nil) (*clog-pending-commits* (make-hash-table :test #'eql))
         (*wal-pending-page-publication-tail* nil)
         (*physical-recovery-failed-p* nil)
         (*backend* nil) (*wal-ready* t) (*wal-poisoned* nil) (*wal-output-stream* nil)
         (*wal-dirty-store* nil) (*wal-page-cache* (make-hash-table :test #'equal))
         (*wal-page-cache-xids* (make-hash-table :test #'equal)) (*wal-end-lsn* 100) (*wal-durable-lsn* 100) (*wal-pending-page-publication* nil)
         (names '(wal-append-running-xacts-under-lock wal-append-batch-start wal-append-record
                  wal-flush wal-slot-record-xid-commit-under-wal-lock wal-test-pause
                  wal-primary-apply-page-spool close-logical-spool wal-fail-stop))
         (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
         (close (symbol-function 'close-logical-spool))
         (events nil) (accepted nil) (end nil) (receipt nil) (failure nil))
    (ensure-directories-exist *pgdata*)
    (unwind-protect
         (progn
           (clog-init :initialize t)
           (setf (symbol-function 'wal-append-running-xacts-under-lock)
                 (lambda (xid) (declare (ignore xid)))
                 (symbol-function 'wal-append-batch-start) (lambda () 100)
                 (symbol-function 'wal-append-record)
                 (lambda (type xid payload)
                   (declare (ignore payload))
                   (unless (and (= type +wal-record-commit+) (= xid 44)) (error "unexpected record"))
                   (push :terminal events) (setf *wal-end-lsn* 140))
                 (symbol-function 'wal-flush)
                 (lambda ()
                   (when (eq fault :flush) (error "receipt flush failure"))
                   (setf *wal-durable-lsn* *wal-end-lsn*)
                   (push :flush events))
                 (symbol-function 'wal-slot-record-xid-commit-under-wal-lock)
                 (lambda (&rest arguments) (declare (ignore arguments)))
                 (symbol-function 'wal-test-pause)
                 (lambda (point)
                   (when (and (eq point :after-page-images) (eq fault :before-transfer))
                     (throw 'receipt-exit :escaped))
                   (when (and (eq point :after-page-publication-transfer)
                              (eq fault :after-transfer))
                     (throw 'receipt-exit :escaped))
                   (when (eq point :after-wal-flush)
                     (push :hook events)
                     (when (eq fault :hook) (error "receipt hook failure"))))
                 (symbol-function 'wal-primary-apply-page-spool)
                 (lambda (&rest arguments)
                   (declare (ignore arguments))
                   (push :apply events)
                   (when (eq fault :apply) (error "receipt apply failure")))
                 (symbol-function 'close-logical-spool)
                 (lambda (spool)
                   (funcall close spool)
                   (push :close events)
                   (when (eq fault :close) (error "receipt close failure")))
                 (symbol-function 'wal-fail-stop)
                 (lambda (condition)
                   (when (sb-thread:holding-mutex-p *wal-lock*) (error "fail-stop still holds WAL"))
                   (setf *wal-poisoned* t)
                   (error condition)))
           (handler-case
               (catch 'receipt-exit
                 (multiple-value-setq (end receipt)
                   (apply #'wal-commit-transaction
                          44 (lambda (end)
                               (unless (= end 140) (error "wrong local terminal"))
                               (push :local events) (incf *wal-end-lsn* 1000))
                          (append
                           (list :terminal-durable-function
                                 (lambda (terminal)
                                   (unless (= terminal 140) (error "wrong durable terminal"))
                                   (push :durable events)
                                   (when (eq fault :durable) (error "receipt observer failure")))
                                 :accepted-function
                                 (lambda (value)
                                   (unless (sb-thread:holding-mutex-p *wal-lock*) (error "acceptance lost WAL exclusion"))
                                   (when sb-sys:*interrupts-enabled* (error "acceptance permits interrupts"))
                                   (setf accepted value)
                                   (push :accepted events)
                                   (when (eq fault :accept) (error "receipt acceptance failure"))
                                   (when (eq fault :nonlocal-accept) (throw 'receipt-exit :escaped))))
                           (when supply-source (list :source-id source))))))
             (error (condition) (setf failure (princ-to-string condition))))
           (list :events (nreverse events) :accepted accepted :end end :receipt receipt
                 :failure failure :poisoned *wal-poisoned* :global-end *wal-end-lsn*
                 :page-state (when *wal-pending-page-publication*
                               (wal-page-publication-state *wal-pending-page-publication*))
                 :page-spool-closed (when *wal-pending-page-publication*
                                      (logical-spool-closed-p
                                       (wal-page-publication-spool *wal-pending-page-publication*)))))
      (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry)))
      (dispose-page-publication-test-owner *wal-pending-page-publication*)
      (when *clog-stream* (close *clog-stream*))
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(cl-spec:defproperty commit-receipt-keeps-exact-source-and-terminal
    ((source (range integer 0 1000000)))
  (:about wal-commit-transaction)
  (:trials (:normal 100))
  (let* ((result (commit-receipt-test-result :source source))
         (receipt (getf result :receipt)))
    (and (not (getf result :failure))
         (wal-commit-receipt-p receipt)
         (eq receipt (getf result :accepted))
         (= 44 (wal-commit-receipt-xid receipt))
         (= source (wal-commit-receipt-source-id receipt))
         (= 140 (wal-commit-receipt-terminal-end receipt) (getf result :end))
         (wal-commit-receipt-wal-durable-p receipt)
         (= 1140 (getf result :global-end))
         (equal '(:terminal :flush :durable :hook :local :apply :close :accepted)
                (getf result :events)))))

(rove:deftest wal-commit-acceptance-receipt-contract
    (unit-check-property 'commit-receipt-keeps-exact-source-and-terminal))

(rove:deftest page-publication-faults-retain-owner-until-complete-drain
    (dolist (fault '(:before-transfer :after-transfer :flush :durable :hook :apply :close :accept :nonlocal-accept))
      (let* ((result (commit-receipt-test-result :fault fault))
             (pending-p (member fault '(:after-transfer :flush :durable :hook :apply :close))))
        (rove:ok (getf result :failure) (format nil "~a is fenced" fault))
        (rove:ok (getf result :poisoned))
        (rove:ok (null (getf result :receipt)))
        (rove:ok (null (getf result :end)))
        (rove:ok (eq (cond ((eq fault :close) :applied) (pending-p :pending))
                     (getf result :page-state))
                 (format nil "~a preserves the publication lifecycle" fault))
        (when pending-p
          (rove:ok (eql (eq fault :close) (getf result :page-spool-closed))
                   "lexical unwinding cannot close a transferred spool"))
        (unless (member fault '(:accept :nonlocal-accept))
          (rove:ok (null (getf result :accepted))
                   "incomplete publication cannot reach acceptance")))))

(rove:deftest wal-commit-receipt-rejects-source-before-publication
    (dolist (arguments '((:supply-source nil) (:source "mutable") (:source #(1))))
      (let ((result (apply #'commit-receipt-test-result arguments)))
        (rove:ok (and (getf result :failure) (search "source" (getf result :failure))))
        (rove:ok (null (getf result :events)))
        (rove:ok (null (getf result :accepted)))
        (rove:ok (null (getf result :poisoned)))
        (rove:ok (= 100 (getf result :global-end))))))

(rove:deftest wal-commit-receipt-failures-preserve-durable-callback-order
    (dolist (fault '(:hook :apply :close :accept :nonlocal-accept))
      (let ((result (commit-receipt-test-result :fault fault)))
        (rove:ok (getf result :failure))
        (rove:ok (getf result :poisoned))
        (rove:ok (member :durable (getf result :events)))
        (rove:ok (null (getf result :receipt)))
        (rove:ok (null (getf result :end)))
        (unless (member fault '(:accept :nonlocal-accept))
          (rove:ok (null (getf result :accepted)))))))

(rove:deftest wal-commit-receipt-allows-an-explicit-nil-source
    (let* ((result (commit-receipt-test-result :source nil))
           (receipt (getf result :receipt)))
      (rove:ok (null (getf result :failure)))
      (rove:ok (wal-commit-receipt-p receipt))
      (rove:ok (null (wal-commit-receipt-source-id receipt)))
      (rove:ok (wal-commit-receipt-wal-durable-p receipt))))

(rove:deftest wal-commit-receipt-without-wal-has-no-wal-proof
    (let ((*wal-ready* nil) (*backend* nil) (events nil) (accepted nil))
      (multiple-value-bind (end receipt)
          (wal-commit-transaction
           44 (lambda (end) (rove:ok (null end)) (push :local events))
           :terminal-durable-function (lambda (end) (declare (ignore end)) (error "no-WAL completion reported WAL durability"))
           :source-id nil
           :accepted-function (lambda (value)
                                (when sb-sys:*interrupts-enabled* (error "unmasked acceptance"))
                                (setf accepted value)
                                (push :accepted events)))
        (rove:ok (null end))
        (rove:ok (eq receipt accepted))
        (rove:ok (= 44 (wal-commit-receipt-xid receipt)))
        (rove:ok (null (wal-commit-receipt-terminal-end receipt)))
        (rove:ok (null (wal-commit-receipt-wal-durable-p receipt)))
        (rove:ok (equal '(:local :accepted) (nreverse events))))))

(defun call-with-catalog-boundary-test (function &key chunked fault (wal-ready t))
  (let* ((directory (merge-pathnames
                     (format nil "pg-catalog-boundary-~d-~d/" (sb-posix:getpid) (random 1000000))
                     (uiop:temporary-directory)))
         (*query-temp-directory* directory)
         (*backend* nil)
         (*wal-ready* wal-ready)
         (*wal-poisoned* nil)
         (*wal-output-stream* nil)
         (*wal-dirty-store* nil)
         (*wal-page-cache* (make-hash-table :test #'equal))
         (*wal-page-cache-xids* (make-hash-table :test #'equal))
         (*wal-pending-deletes* nil)
         (*wal-vacuum-full-publication* nil)
         (*wal-catalog-flush-generation* 0)
         (*wal-end-lsn* 100)
         (names '(wal-append-batch-start wal-append-record wal-flush
                  wal-primary-apply-page-spool wal-test-pause wal-fail-stop))
         (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
         (terminal nil) (durable nil) (flushed nil) (events nil)
         (returned nil) (failure nil) (result nil))
    (ensure-directories-exist directory)
    (unwind-protect
         (progn
           (setf (symbol-function 'wal-append-batch-start) (lambda () 100)
                 (symbol-function 'wal-append-record)
                 (lambda (type xid payload &optional (payload-start 0) (payload-end (length payload)) owned-prefix-p prefix)
                   (declare (ignore xid owned-prefix-p))
                   (incf *wal-end-lsn* (+ +wal-header-size+ (length prefix) (- payload-end payload-start)))
                   (when (member type (list +wal-record-catalog+ +wal-record-catalog-commit+))
                     (setf terminal *wal-end-lsn*))
                   *wal-end-lsn*)
                 (symbol-function 'wal-flush) (lambda () (setf flushed t))
                 (symbol-function 'wal-primary-apply-page-spool)
                 (lambda (&rest arguments)
                   (declare (ignore arguments))
                   (push :apply events)
                   (when (eq fault :apply) (throw 'catalog-exit :escaped)))
                 (symbol-function 'wal-test-pause)
                 (lambda (point)
                   (when (eq point :after-catalog-wal-flush)
                     (push :after-flush events)
                     (when (eq fault :hook) (throw 'catalog-exit :escaped))))
                 (symbol-function 'wal-fail-stop)
                 (lambda (condition)
                   (rove:ok (not (sb-thread:holding-mutex-p *wal-lock*)))
                   (setf *wal-poisoned* t)
                   (error condition)))
           (setf result
                 (handler-case
                     (catch 'catalog-exit
                       (setf returned
                             (wal-commit-catalog
                              (make-array (if chunked (1+ +wal-segment-size+) 3)
                                          :element-type '(unsigned-byte 8) :initial-element 0)
                              (lambda (bytes)
                                (declare (ignore bytes))
                                (push :write events)
                                (when (eq fault :write) (error "catalog write failed"))
                                (incf *wal-end-lsn* 1000))
                              :on-record-appended
                              (lambda ()
                                (rove:ok (not flushed))
                                (push :appended events))
                              :on-durable
                              (lambda (end)
                                (rove:ok (or (not wal-ready) flushed))
                                (rove:ok (= 1 *wal-catalog-flush-generation*))
                                (setf durable (list end))
                                (push :durable events)
                                (when (eq fault :durable) (throw 'catalog-exit :escaped)))))
                       :returned)
                   (error (condition) (setf failure condition) :failed)))
           (funcall function
                    (list :result result :failure failure :returned returned
                          :terminal terminal :durable durable :events (nreverse events)
                          :poisoned *wal-poisoned* :generation *wal-catalog-flush-generation*)))
      (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry)))
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest catalog-commit-retains-exact-terminal-and-durable-callback-order
    (dolist (chunked '(nil t))
      (call-with-catalog-boundary-test
       (lambda (facts)
         (rove:ok (eq :returned (getf facts :result)))
         (rove:ok (typep (getf facts :terminal) '(integer 1 18446744073709551615)))
         (rove:ok (eql (getf facts :returned) (getf facts :terminal)))
         (rove:ok (equal (list (getf facts :terminal)) (getf facts :durable)))
         (rove:ok (equal '(:appended :durable :after-flush :apply :write) (getf facts :events)))
         (rove:ok (not (getf facts :poisoned))))
       :chunked chunked)))

(rove:deftest catalog-publication-nonlocal-exits-fail-stop-after-durability
    (dolist (fault '(:durable :hook :apply))
      (call-with-catalog-boundary-test
       (lambda (facts)
         (rove:ok (eq :failed (getf facts :result)))
         (rove:ok (getf facts :poisoned))
         (rove:ok (= 1 (getf facts :generation)))
         (rove:ok (equal (list (getf facts :terminal)) (getf facts :durable)))
         (rove:ok (not (member :write (getf facts :events)))))
       :fault fault)))

(rove:deftest catalog-no-wal-durable-callback-follows-successful-direct-write
    (call-with-catalog-boundary-test
     (lambda (facts)
       (rove:ok (eq :returned (getf facts :result)))
       (rove:ok (null (getf facts :returned)))
       (rove:ok (equal '(nil) (getf facts :durable)))
       (rove:ok (equal '(:write :durable) (getf facts :events))))
     :wal-ready nil)
  (call-with-catalog-boundary-test
   (lambda (facts)
     (rove:ok (eq :failed (getf facts :result)))
     (rove:ok (null (getf facts :durable)))
     (rove:ok (zerop (getf facts :generation)))
     (rove:ok (not (getf facts :poisoned))))
   :wal-ready nil :fault :write))

(rove:deftest wal-publication-fence-retains-body-error-through-cleanup-failure
    (let* ((*wal-poisoned* nil)
           (original (make-condition 'simple-error :format-control "publication failed"))
           (secondary (make-condition 'simple-error :format-control "spool cleanup failed"))
           (fail-stop (symbol-function 'wal-fail-stop))
           (seen nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-fail-stop)
                   (lambda (condition)
                     (rove:ok (not (sb-thread:holding-mutex-p *wal-lock*)))
                     (push condition seen)
                     (setf *wal-poisoned* t)
                     (error condition)))
             (let ((result
                     (handler-case
                         (with-wal-publication-fence (begin-publication)
                           (begin-publication)
                           (unwind-protect (error original) (error secondary)))
                       (error (condition) condition))))
               (rove:ok (eq original result))
               (rove:ok (eq original (first seen))))
             (rove:ok *wal-poisoned*)
             (let ((*wal-poisoned* nil))
               (setf seen nil)
               (rove:ok
                (handler-case
                    (with-wal-publication-fence (begin-publication)
                      (wal-invalid-input "invalid before publication")
                      (begin-publication)
                      nil)
                  (wal-input-validation-error () t)))
               (rove:ok (not *wal-poisoned*))
               (rove:ok (null seen))))
        (setf (symbol-function 'wal-fail-stop) fail-stop))))

(rove:deftest wal-publication-nonlocal-exit-poisons-before-unlock
    (let ((*wal-poisoned* nil)
          (stop (symbol-function 'wal-fail-stop))
          (poisoned-before-fence nil) (fenced-outside-lock nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-fail-stop)
                   (lambda (condition)
                     (declare (ignore condition))
                     (setf poisoned-before-fence *wal-poisoned*
                           fenced-outside-lock (not (sb-thread:holding-mutex-p *wal-lock*)))))
             (rove:ok (eq :escaped
                          (catch 'publication-exit
                            (with-wal-publication-fence (begin-publication)
                              (begin-publication)
                              (throw 'publication-exit :escaped)))))
             (rove:ok poisoned-before-fence)
             (rove:ok fenced-outside-lock))
        (setf (symbol-function 'wal-fail-stop) stop))))

(defun wal-lock-cancellation-probe (masked-p)
  (let ((lock (sb-thread:make-mutex :name "owned WAL lock wait"))
        (finished (sb-thread:make-semaphore))
        (thread nil) (entered nil) (result nil) (early nil)
        (failure nil) (poisoned nil))
    (sb-thread:grab-mutex lock)
    (unwind-protect
         (progn
           (setf thread
                 (sb-thread:make-thread
                  (lambda ()
                    (let ((*wal-lock* lock) (*wal-poisoned* nil))
                      (flet ((publish ()
                               (with-wal-publication-fence (begin-publication)
                                 (begin-publication)
                                 (setf entered t))))
                        (handler-case
                            (setf result
                                  (catch 'wal-lock-cancel
                                    (if masked-p
                                        (sb-sys:without-interrupts (publish))
                                        (publish))
                                    :published))
                          (error (condition) (setf failure condition)))
                        (setf poisoned *wal-poisoned*)
                        (sb-thread:signal-semaphore finished))))
                  :name "WAL lock cancellation probe"))
           (loop repeat 200
                 when (eq lock (sb-thread::thread-waiting-for thread)) do (return)
                   do (sleep 0.005)
                 finally (error "owned WAL actor did not wait for its mutex"))
           (sb-thread:interrupt-thread thread (lambda () (throw 'wal-lock-cancel :cancelled)))
           (setf early (not (null (sb-thread:wait-on-semaphore finished :timeout 0.2))))
           (rove:ok (eq sb-thread:*current-thread* (sb-thread:mutex-owner lock))))
      (when (eq sb-thread:*current-thread* (sb-thread:mutex-owner lock))
        (sb-thread:release-mutex lock))
      (when thread (sb-thread:join-thread thread :timeout 3 :default :timeout)))
    (rove:ok (not (sb-thread:thread-alive-p thread)))
    (rove:ok (null failure) (format nil "~a" failure))
    (rove:ok (not poisoned))
    (rove:ok (eq :cancelled result))
    (rove:ok (eq early (not masked-p)) "inherit caller permission while waiting for WAL")
    (rove:ok (eq entered masked-p) "an interruptible wait exits before publication")))

(rove:deftest wal-publication-fence-preserves-lock-wait-interruptibility
    (wal-lock-cancellation-probe nil)
  (wal-lock-cancellation-probe t))

(rove:deftest wal-critical-defers-interrupts-through-unlock-and-preserves-values
    (let* ((*wal-lock* (sb-thread:make-mutex :name "owned WAL mask handoff"))
           (*wal-poisoned* nil)
           (lock *wal-lock*)
           (delivered nil)
           (outside nil)
           (masks nil))
      (rove:ok
       (equal '(:first :second)
              (multiple-value-list
               (with-wal-critical
                 (setf masks (list sb-sys:*interrupts-enabled* sb-sys:*allow-with-interrupts*))
                 (sb-thread:interrupt-thread
                  sb-thread:*current-thread*
                  (lambda ()
                    (setf delivered t
                          outside (not (sb-thread:holding-mutex-p lock)))))
                 (values :first :second)))))
      (rove:ok (equal '(nil nil) masks))
      (rove:ok delivered)
      (rove:ok outside)
      (rove:ok (not *wal-poisoned*))))
