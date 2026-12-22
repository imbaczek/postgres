;;;; wal-accepted-clog-tests.lisp -- Accepted commit visibility and asynchronous storage completion.

(in-package #:pg)

(cl-spec:defproperty packed-visibility-observes-pending-commits
    ((slot (range integer 0 3)) (committed-neighbor-p boolean))
  (:about clog-get-for-visibility)
  (:trials (:normal 24))
  (call-with-queued-clog-test
   (lambda ()
     (let* ((*clog-terminal-status-cache* (make-clog-terminal-status-cache))
            (xid (+ 44 slot))
            (neighbor (+ 44 (mod (1+ slot) 4)))
            (status (if committed-neighbor-p +clog-committed+ +clog-aborted+)))
       (clog-set 40 +clog-committed+)
       (clog-set 41 +clog-committed+)
       (clog-set neighbor status)
       (clog-get-for-visibility 40)
       (clog-get-for-visibility 41)
       (sb-thread:with-mutex (*wal-lock*)
         (let* ((window (svref *clog-terminal-status-cache* +clog-terminal-window-slot+))
                (owner (wal-admit-transaction-under-lock xid nil))
                (before (clog-get-for-visibility xid)))
           (clog-accept-publication-under-wal-lock owner)
           (let ((after (clog-get-for-visibility xid))
                 (raw (pending-clog-raw-status xid)))
             (wal-settle-page-publications-under-lock)
             (and (eql status (clog-window-status window neighbor))
                  (not (clog-window-status window (+ neighbor (ash 1 32))))
                  (= before raw +clog-in-progress+)
                  (= after +clog-committed+)))))))))

(rove:deftest packed-visibility-preserves-hot-entries-across-a-scan
    (call-with-queued-clog-test
     (lambda ()
       (let* ((cache (make-clog-terminal-status-cache))
              (*clog-terminal-status-cache* cache)
              (next +clog-visibility-window-xids+))
         (clog-set 40 +clog-committed+)
         (clog-set 41 +clog-aborted+)
         ;; Include direct-map collisions with both hot entries, every
         ;; bit position in a byte and the last XID in this window.
         (let ((keys (list 168 169 170 171 (1- next))))
           (dolist (xid keys)
             (clog-set xid (if (oddp xid) +clog-committed+ +clog-aborted+)))
           (clog-set next +clog-committed+)
           (clog-get-for-visibility 40)
           (clog-get-for-visibility 41)
           (let ((before (copy-seq cache)))
             (dolist (xid keys)
               (rove:ok (= (clog-get-for-visibility xid)
                           (if (oddp xid) +clog-committed+ +clog-aborted+))))
             (rove:ok (equalp cache before)))
           (rove:ok (= +clog-committed+ (clog-get-for-visibility next)))
           (rove:ok (= +clog-aborted+ (clog-get-for-visibility 41)))
           (rove:ok (= +clog-committed+ (clog-get-for-visibility 40))))))))

(rove:deftest packed-visibility-only-reuses-terminal-bits
    (unit-check-property 'packed-visibility-observes-pending-commits)
  (call-with-queued-clog-test
   (lambda ()
     (let* ((*clog-terminal-status-cache* (make-clog-terminal-status-cache))
            (next +clog-visibility-window-xids+))
       (clog-set 40 +clog-committed+)
       (clog-set 41 +clog-committed+)
       (clog-set 48 +clog-aborted+)
       (clog-set (+ next 40) +clog-committed+)
       (clog-get-for-visibility 40)
       (clog-get-for-visibility 41)
       (rove:ok (= +clog-committed+ (clog-get-for-visibility (+ next 40))))
       ;; The shorter refill must exclude the previous window's aborted bits.
       (rove:ok (= +clog-in-progress+ (clog-get-for-visibility (+ next 48))))
       (clog-set (+ next 48) +clog-committed+)
       (rove:ok (= +clog-committed+ (clog-get-for-visibility (+ next 48))))
       (sb-posix:ftruncate (sb-sys:fd-stream-fd *clog-stream*) 11)
       (rove:ok (equal "XX001"
                       (handler-case (clog-get-for-visibility 48)
                         (pg-error (e) (pg-error-sqlstate e)))))
       (let ((*clog-stream* nil))
         (rove:ok (null (clog-window-status (make-clog-visibility-window) 48))))))))

(defun accepted-clog-neighbor-result (slot committed-neighbor-p)
  (call-with-queued-clog-test
   (lambda ()
     (sb-thread:with-mutex (*wal-lock*)
       (let* ((xid (+ 44 slot))
              (neighbor (+ 44 (mod (1+ slot) 4)))
              (owner (wal-admit-transaction-under-lock xid nil))
              (completion (wal-page-publication-completion owner))
              (end (wal-page-publication-terminal-end owner))
              (neighbor-status (if committed-neighbor-p +clog-committed+ +clog-aborted+)))
         (clog-accept-publication-under-wal-lock owner)
         (clog-set neighbor neighbor-status :fsync t)
         (clog-fsync)
         (let ((pending-p
                 (and (eq :accepted (clog-commit-completion-state completion))
                      (= +clog-committed+ (clog-get xid))
                      (= +clog-committed+ (clog-get (+ xid (ash 1 32))))
                      (= +clog-in-progress+ (pending-clog-raw-status xid))
                      (= neighbor-status (pending-clog-raw-status neighbor))
                      (< *wal-durable-lsn* end)
                      (handler-case
                          (progn (clog-complete-reserved-commit-under-wal-lock completion owner) nil)
                        (wal-input-validation-error () t)))))
           (clog-check-queued-commits-under-wal-lock)
           (wal-settle-page-publications-under-lock)
           (and pending-p
                (eq :released (wal-page-publication-state owner))
                (eq :materialized (clog-commit-completion-state completion))
                (= +clog-committed+ (pending-clog-raw-status xid))
                (zerop (hash-table-count *clog-pending-commits*)))))))))

(cl-spec:defproperty accepted-clog-neighbor-writes-preserve-wal-order
    ((slot (range integer 0 3)) (committed-neighbor-p boolean))
  (:about clog-accept-publication-under-wal-lock)
  (:trials (:normal 100))
  (accepted-clog-neighbor-result slot committed-neighbor-p))

(rove:deftest accepted-clog-is-visible-without-writing-nondurable-status
    (unit-check-property 'accepted-clog-neighbor-writes-preserve-wal-order))

(rove:deftest running-anchor-excludes-accepted-commit-without-releasing-xid
    (call-with-queued-clog-test
     (lambda ()
       (let ((*active-xids* '(44 45))
             (*next-xid* 46)
             (captured nil)
             (original-start (symbol-function 'wal-append-batch-start))
             (original-record (symbol-function 'wal-append-record)))
         (sb-thread:with-mutex (*wal-lock*)
           (let ((owner (wal-admit-transaction-under-lock 44 nil)))
             (clog-accept-publication-under-wal-lock owner)
             (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 44)))
             (rove:ok (= +clog-committed+ (clog-get 44)))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'wal-append-batch-start) (lambda () nil)
                          (symbol-function 'wal-append-record)
                          (lambda (type xid payload)
                            (declare (ignore xid))
                            (when (= type +wal-record-running-xacts+)
                              (setf captured (wal-decode-running-xacts payload)))))
                    (wal-append-running-xacts-under-lock 45)
                    (rove:ok (equal '(45) (getf captured :running)))
                    (rove:ok (getf captured :complete))
                    (rove:ok (equal '(44 45) *active-xids*)))
               (setf (symbol-function 'wal-append-batch-start) original-start
                     (symbol-function 'wal-append-record) original-record))
             (wal-settle-page-publications-under-lock)))))))

(rove:deftest running-anchor-bounds-eligible-membership-not-active-ownership
    (let* ((*wal-lock* (sb-thread:make-mutex :name "test anchor WAL"))
           (*xid-lock* (sb-thread:make-mutex :name "test anchor XIDs"))
           (eligible (loop for xid from 3 below (+ 3 +running-xacts-limit+) collect xid))
           (committed (loop for xid from (+ 4 +running-xacts-limit+)
                              below (+ 24 +running-xacts-limit+) collect xid))
           (*active-xids* (append committed eligible))
           (*next-xid* (+ 25 +running-xacts-limit+))
           (captured nil)
           (original-status (symbol-function 'clog-get))
           (original-start (symbol-function 'wal-append-batch-start))
           (original-record (symbol-function 'wal-append-record)))
      (unwind-protect
           (progn
             (setf (symbol-function 'clog-get)
                   (lambda (xid)
                     (assert (sb-thread:holding-mutex-p *wal-lock*))
                     (assert (sb-thread:holding-mutex-p *xid-lock*))
                     (if (member xid committed) +clog-committed+ +clog-in-progress+))
                   (symbol-function 'wal-append-batch-start) (lambda () nil)
                   (symbol-function 'wal-append-record)
                   (lambda (type xid payload)
                     (declare (ignore xid))
                     (when (= type +wal-record-running-xacts+)
                       (setf captured (wal-decode-running-xacts payload)))))
             (sb-thread:with-mutex (*wal-lock*)
               (wal-append-running-xacts-under-lock 3)
               (rove:ok (getf captured :complete))
               (rove:ok (= +running-xacts-limit+ (length (getf captured :running))))
               (rove:ok (> (length *active-xids*) +running-xacts-limit+))
               (push (+ 3 +running-xacts-limit+) *active-xids*)
               (wal-append-running-xacts-under-lock 3)
               (rove:ok (not (getf captured :complete)))
               (rove:ok (null (getf captured :running)))))
        (setf (symbol-function 'clog-get) original-status
              (symbol-function 'wal-append-batch-start) original-start
              (symbol-function 'wal-append-record) original-record))))

(rove:deftest accepted-clog-rejects-unlinked-stale-and-repeated-acceptance
    (call-with-queued-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*)
         (let* ((owner (wal-admit-transaction-under-lock 44 nil))
                (completion (wal-page-publication-completion owner))
                (end (wal-page-publication-terminal-end owner))
                (incarnation (wal-page-publication-incarnation owner)))
           (dolist (fault '(:foreign :unlinked :end :incarnation))
             (unwind-protect
                  (progn
                    (ecase fault
                      (:foreign)
                      (:unlinked
                       (setf *wal-pending-page-publication* nil
                             *wal-pending-page-publication-tail* nil)
                       (remhash 44 *clog-pending-commits*))
                      (:end (incf (wal-page-publication-terminal-end owner)))
                      (:incarnation
                       (setf (wal-page-publication-incarnation owner) (gensym))))
                    (rove:ok
                     (handler-case
                         (progn
                           (clog-accept-publication-under-wal-lock
                            (if (eq fault :foreign) (%make-wal-page-publication) owner))
                           nil)
                       (wal-input-validation-error () t)))
                    (rove:ok (eq :published (clog-commit-completion-state completion)))
                    (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 44))))
               (setf *wal-pending-page-publication* owner
                     *wal-pending-page-publication-tail* owner
                     (gethash 44 *clog-pending-commits*) completion
                     (wal-page-publication-terminal-end owner) end
                     (wal-page-publication-incarnation owner) incarnation)))
           (clog-accept-publication-under-wal-lock owner)
           (rove:ok
            (handler-case
                (progn (clog-accept-publication-under-wal-lock owner) nil)
              (wal-input-validation-error () t)))
           (rove:ok (eq :accepted (clog-commit-completion-state completion)))
           (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 44)))
           (wal-settle-page-publications-under-lock))))))

(rove:deftest accepted-clog-preserves-predecessor-and-poison-boundaries
    (call-with-queued-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*)
         (let* ((first (wal-admit-transaction-under-lock 44 nil))
                (second (wal-admit-transaction-under-lock 45 nil))
                (first-completion (wal-page-publication-completion first))
                (second-completion (wal-page-publication-completion second)))
           (let ((*wal-poisoned* t))
             (rove:ok
              (handler-case
                  (progn (clog-accept-publication-under-wal-lock second) nil)
                (error () t))))
           (rove:ok (eq :published (clog-commit-completion-state second-completion)))
           (clog-accept-publication-under-wal-lock second)
           (rove:ok (eq :published (clog-commit-completion-state first-completion)))
           (rove:ok (= +clog-in-progress+ (clog-get 44)))
           (rove:ok (= +clog-committed+ (clog-get 45)))
           (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 45)))
           (rove:ok (eq first *wal-pending-page-publication*))
           (rove:ok (eq second (wal-page-publication-next first)))
           (wal-flush)
           (wal-drain-page-publications-through-under-lock first)
           (rove:ok (eq second *wal-pending-page-publication*))
           (rove:ok (eq :accepted (clog-commit-completion-state second-completion)))
           (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 45)))
           (wal-drain-page-publications-through-under-lock second)
           (rove:ok (null *wal-pending-page-publication*))
           (rove:ok (= +clog-committed+ (pending-clog-raw-status 45))))))))

(rove:deftest async-storage-receipt-keeps-owned-debt-and-forces-required-flushes
    (dolist (mode '(:async :unavailable :pressure :flush))
      (call-with-queued-clog-test
       (lambda ()
         (let ((available (symbol-function 'primary-wal-writer-available-under-lock-p))
               (*wal-publication-pressure-limits* (copy-list *wal-publication-pressure-limits*))
               (durable-end nil) (after nil) (accepted nil))
           (unwind-protect
                (progn
                  (setf (symbol-function 'primary-wal-writer-available-under-lock-p)
                        (lambda () (not (eq mode :unavailable))))
                  (when (eq mode :pressure)
                    (setf (getf *wal-publication-pressure-limits* :owners) 0))
                  (multiple-value-bind (end receipt)
                      (wal-commit-transaction
                       44 (lambda (end) (setf after end))
                       :source-id :async-source
                       :local-durability (if (eq mode :flush) :flush :async)
                       :terminal-durable-function (lambda (end) (setf durable-end end))
                       :accepted-function (lambda (receipt) (setf accepted receipt)))
                    (rove:ok (eq receipt accepted))
                    (rove:ok (eq receipt (validate-wal-commit-receipt
                                          receipt accepted 44 :async-source end durable-end t
                                          (if (eq mode :flush) :flush :async))))
                    (if (eq mode :async)
                        (progn
                          (rove:ok (null after))
                          (rove:ok (null durable-end))
                          (rove:ok (null (wal-commit-receipt-wal-durable-p receipt)))
                          (rove:ok (< *wal-durable-lsn* end))
                          (rove:ok (= +clog-committed+ (clog-get 44)))
                          (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 44)))
                          (rove:ok (eq :accepted
                                       (clog-commit-completion-state
                                        (wal-page-publication-completion *wal-pending-page-publication*))))
                          (sb-thread:with-mutex (*wal-lock*)
                            (wal-settle-page-publications-under-lock)))
                        (progn
                          (rove:ok (= end after durable-end))
                          (rove:ok (wal-commit-receipt-wal-durable-p receipt))
                          (rove:ok (null *wal-pending-page-publication*))))
                    (rove:ok (= +clog-committed+ (pending-clog-raw-status 44)))))
             (setf (symbol-function 'primary-wal-writer-available-under-lock-p) available)))))))

(rove:deftest async-request-flushes-real-relation-replacement-before-reset
    (call-with-queued-clog-test
     (lambda ()
       (let ((available (symbol-function 'primary-wal-writer-available-under-lock-p))
             (page (page-init (make-page)))
             (durable-end nil) (after nil))
         (setf (aref page 100) 42)
         (smgr-create 7315)
         (smgr-write 7315 0 page)
         (smgr-write 7315 1 page)
         (transaction-replace-relation 7315)
         (setf (aref page 100) 99)
         (replacement-write-page (current-relation-replacement 7315 :main) 0 page)
         (unwind-protect
              (progn
                (setf (symbol-function 'primary-wal-writer-available-under-lock-p) (lambda () t))
                (multiple-value-bind (end receipt)
                    (wal-commit-transaction
                     44 (lambda (end)
                          (setf after end)
                          (discard-transaction-replacements *backend*))
                     :source-id :reset-source :local-durability :async
                     :terminal-durable-function
                     (lambda (end)
                       (setf durable-end end)
                       (rove:ok (= 2 (smgr-nblocks 7315)))))
                  (rove:ok (= end after durable-end))
                  (rove:ok (wal-commit-receipt-wal-durable-p receipt))
                  (rove:ok (null *wal-pending-page-publication*))
                  (rove:ok (= 1 (smgr-nblocks 7315)))
                  (rove:ok (= 99 (aref (smgr-read 7315 0) 100)))))
           (setf (symbol-function 'primary-wal-writer-available-under-lock-p) available)
           (discard-transaction-replacements *backend*))))))

(rove:deftest stopped-writer-settles-accepted-debt-without-an-installed-thread
    (call-with-queued-clog-test
     (lambda ()
       (let ((*primary-wal-writer* nil) (*live-operation-depth* 0))
         (sb-thread:with-mutex (*wal-lock*)
           (let ((owner (wal-admit-transaction-under-lock 44 nil)))
             (clog-accept-publication-under-wal-lock owner)))
         (stop-primary-wal-writer)
         (rove:ok (null *wal-pending-page-publication*))
         (rove:ok (= +clog-committed+ (pending-clog-raw-status 44)))))))

(rove:deftest stopped-writer-retains-poisoned-debt-and-fences-settlement-errors
    (dolist (poisoned-p '(nil t))
      (call-with-queued-clog-test
       (lambda ()
         (let ((*primary-wal-writer* nil) (*live-operation-depth* 0)
                                          (flush (symbol-function 'wal-flush-core))
                                          (stop (symbol-function 'wal-fail-stop))
                                          (failure (make-condition 'simple-error :format-control "stop settlement failure"))
                                          (fenced nil) (flushed nil))
           (sb-thread:with-mutex (*wal-lock*)
             (clog-accept-publication-under-wal-lock (wal-admit-transaction-under-lock 44 nil)))
           (unwind-protect
                (progn
                  (setf *wal-poisoned* poisoned-p
                        (symbol-function 'wal-flush-core)
                        (lambda () (setf flushed t) (error failure))
                        (symbol-function 'wal-fail-stop)
                        (lambda (condition)
                          (rove:ok (not (sb-thread:holding-mutex-p *wal-lock*)))
                          (rove:ok (not (sb-thread:holding-mutex-p *reload-definition-lock*)))
                          (setf fenced condition)))
                  (let ((result (handler-case (progn (stop-primary-wal-writer) :stopped)
                                  (error (condition) condition))))
                    (rove:ok (if poisoned-p (eq :stopped result) (eq failure result))))
                  (rove:ok (eql (not poisoned-p) flushed))
                  (rove:ok (if poisoned-p (null fenced) (eq failure fenced)))
                  (rove:ok *wal-poisoned*)
                  (rove:ok *wal-pending-page-publication*)
                  (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 44))))
             (setf (symbol-function 'wal-flush-core) flush
                   (symbol-function 'wal-fail-stop) stop
                   *wal-poisoned* nil)
             (sb-thread:with-mutex (*wal-lock*) (wal-settle-page-publications-under-lock))))))))

(rove:deftest queued-transaction-keeps-materialized-status-after-page-failure
    (call-with-queued-clog-test
     (lambda ()
       (let ((apply-pages (symbol-function 'wal-primary-apply-page-spool))
             (write (symbol-function 'clog-write-status-under-lock))
             (calls 0))
         (unwind-protect
              (sb-thread:with-mutex (*wal-lock*)
                (let* ((owner (wal-admit-transaction-under-lock 44 nil))
                       (completion (wal-page-publication-completion owner))
                       (failure (make-condition 'simple-error :format-control "page application failure")))
                  (wal-flush)
                  (setf (symbol-function 'clog-write-status-under-lock)
                        (lambda (&rest args) (incf calls) (apply write args))
                        (symbol-function 'wal-primary-apply-page-spool)
                        (lambda (&rest args) (declare (ignore args)) (error failure)))
                  (rove:ok
                   (eq failure
                       (handler-case
                           (wal-drain-page-publications-through-under-lock owner)
                         (error (condition) condition))))
                  (rove:ok (eq :materialized (clog-commit-completion-state completion)))
                  (rove:ok (eq owner *wal-pending-page-publication*))
                  (rove:ok (zerop (hash-table-count *clog-pending-commits*)))
                  (rove:ok (not (logical-spool-closed-p (wal-page-publication-spool owner))))
                  (clog-check-queued-commits-under-wal-lock)
                  (setf (symbol-function 'wal-primary-apply-page-spool) apply-pages)
                  (wal-drain-page-publications-through-under-lock owner)
                  (rove:ok (= calls 1))
                  (rove:ok (eq :released (wal-page-publication-state owner)))))
           (setf (symbol-function 'wal-primary-apply-page-spool) apply-pages
                 (symbol-function 'clog-write-status-under-lock) write))))))

(rove:deftest queued-clog-identity-and-materialized-prefix
    (call-with-queued-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*)
         (let* ((first (wal-admit-transaction-under-lock 44 nil))
                (second (wal-admit-transaction-under-lock 45 nil)))
           (clog-accept-publication-under-wal-lock first)
           (clog-accept-publication-under-wal-lock second)
           ;; A permutation has the correct count but the wrong owners.
           (sb-thread:with-mutex (*clog-lock*)
             (rotatef (gethash 44 *clog-pending-commits*) (gethash 45 *clog-pending-commits*)))
           (unwind-protect
                (rove:ok (handler-case (progn (clog-check-queued-commits-under-wal-lock) nil)
                           (wal-input-validation-error () t)))
             (sb-thread:with-mutex (*clog-lock*)
               (rotatef (gethash 44 *clog-pending-commits*) (gethash 45 *clog-pending-commits*))))
           (wal-flush-core)
           (wal-complete-publication-status-under-lock first)
           (rove:ok (= 1 (hash-table-count *clog-pending-commits*)))
           (clog-check-queued-commits-under-wal-lock)
           (wal-settle-page-publications-under-lock)
           (rove:ok (and (eq :released (wal-page-publication-state second))
                         (zerop (hash-table-count *clog-pending-commits*)))))))))

(rove:deftest queued-transaction-rejects-orphan-clog-before-flush
    (call-with-queued-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*)
         (let* ((owner (wal-admit-transaction-under-lock 44 nil))
                (flush (symbol-function 'wal-flush-core))
                (flushed nil)
                (orphan (clog-reserve-commit-under-wal-lock 45 (1+ *wal-end-lsn*) :unlinked-owner)))
           (unwind-protect
                (progn
                  (setf (symbol-function 'wal-flush-core) (lambda () (setf flushed t)))
                  (rove:ok
                   (handler-case (progn (wal-settle-page-publications-under-lock) nil)
                     (wal-input-validation-error () t)))
                  (rove:ok (not flushed))
                  (rove:ok (not *wal-poisoned*))
                  (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 44)))
                  (rove:ok (eq owner *wal-pending-page-publication*)))
             (setf (symbol-function 'wal-flush-core) flush)
             (clog-cancel-reserved-commit-under-wal-lock orphan :unlinked-owner)))
         (wal-settle-page-publications-under-lock)))))

(rove:deftest queued-transaction-requires-a-clog-obligation
    (call-with-queued-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*)
         (let* ((owner (wal-admit-transaction-under-lock 44 nil))
                (completion (wal-page-publication-completion owner))
                (flush (symbol-function 'wal-flush-core))
                (flushed nil))
           (unwind-protect
                (progn
                  (setf (symbol-function 'wal-flush-core) (lambda () (setf flushed t)))
                  (dolist (fault '(:missing :maintenance :empty-maintenance))
                    (unwind-protect
                         (progn
                           (ecase fault
                             (:missing
                              (setf (wal-page-publication-completion owner) nil)
                              (remhash 44 *clog-pending-commits*))
                             (:maintenance (setf (wal-page-publication-kind owner) :maintenance))
                             (:empty-maintenance
                              (setf (wal-page-publication-kind owner) :maintenance
                                    (wal-page-publication-completion owner) nil)
                              (remhash 44 *clog-pending-commits*)))
                           (rove:ok
                            (handler-case (progn (wal-settle-page-publications-under-lock) nil)
                              (wal-input-validation-error () t)))
                           (rove:ok (not flushed))
                           (rove:ok (not *wal-poisoned*))
                           (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 44))))
                      (setf (wal-page-publication-completion owner) completion
                            (wal-page-publication-kind owner) :transaction
                            (gethash 44 *clog-pending-commits*) completion))))
             (setf (symbol-function 'wal-flush-core) flush)))
         (call-with-wal-primary-page-spool
          (lambda (spool owner)
            (declare (ignore spool))
            (wal-prepare-page-publication-under-lock owner 45 nil nil)
            (incf *wal-end-lsn* 40)
            (rove:ok
             (handler-case
                 (progn (wal-publish-page-publication-under-lock owner *wal-end-lsn*) nil)
               (wal-input-validation-error () t)))))
         (wal-settle-page-publications-under-lock)))))

(rove:deftest queued-transaction-captures-only-the-requested-clog-prefix
    (call-with-queued-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*)
         (let* ((first (wal-admit-transaction-under-lock 44 nil))
                (second (wal-admit-transaction-under-lock 45 nil)))
           (wal-flush)
           (wal-drain-page-publications-through-under-lock first)
           (rove:ok (= +clog-committed+ (clog-get 44)))
           (rove:ok (= +clog-in-progress+ (clog-get 45)))
           (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 45)))
           (rove:ok (eq second *wal-pending-page-publication*))
           (rove:ok (eq :published
                        (clog-commit-completion-state (wal-page-publication-completion second))))
           (wal-settle-page-publications-under-lock)
           (rove:ok (= +clog-committed+ (pending-clog-raw-status 45))))))))

(rove:deftest queued-transaction-reserves-the-rotated-terminal-end
    (call-with-queued-clog-test
     (lambda ()
       (let ((pause (symbol-function 'wal-test-pause)))
         (unwind-protect
              (progn
                (setf (symbol-function 'wal-test-pause)
                      (lambda (point)
                        (when (eq point :after-page-images)
                          ;; Sparse padding tests terminal placement, not WAL recovery.
                          (let ((position (1- +wal-segment-size+)))
                            (file-position *wal-output-stream* (1- position))
                            (write-byte 0 *wal-output-stream*)
                            (finish-output *wal-output-stream*)
                            (setf *wal-end-lsn* position)))))
                (sb-thread:with-mutex (*wal-lock*)
                  (multiple-value-bind (owner end) (wal-admit-transaction-under-lock 44 nil)
                    (rove:ok (= end (+ +wal-segment-size+ +wal-header-size+ 8)))
                    (rove:ok (= end (clog-commit-tag-terminal-end
                                     (clog-commit-completion-tag
                                      (wal-page-publication-completion owner)))))
                    (finish-output *wal-output-stream*)
                    (with-open-file (in (wal-segment-path 1) :element-type '(unsigned-byte 8))
                      (let* ((bytes (make-array (+ +wal-header-size+ 8) :element-type '(unsigned-byte 8)))
                             (read (read-sequence bytes in))
                             (record (wal-decode-record bytes +wal-segment-size+)))
                        (rove:ok (= read (length bytes)))
                        (rove:ok (= +wal-record-commit+ (wal-record-type record)))
                        (rove:ok (= 44 (wal-record-xid record)))
                        (rove:ok (= end (wal-record-end record)))))
                    (wal-flush)
                    (wal-drain-page-publications-through-under-lock owner))))
           (setf (symbol-function 'wal-test-pause) pause))))))

(rove:deftest synchronous-commit-retires-predecessor-before-own-status
    (call-with-queued-clog-test
     (lambda ()
       (let ((first (sb-thread:with-mutex (*wal-lock*)
                      (wal-admit-transaction-under-lock 44 nil)))
             (callback nil))
         (sb-thread:with-mutex (*wal-lock*)
           (let ((second (wal-admit-transaction-under-lock 45 nil)))
             (wal-flush)
             (rove:ok
              (handler-case
                  (progn (wal-complete-publication-status-under-lock second) nil)
                (wal-input-validation-error () t)))
             (rove:ok (= +clog-in-progress+ (clog-get 44)))
             (rove:ok (= +clog-in-progress+ (clog-get 45)))))
         (wal-commit-transaction
          46 (lambda (end)
               (declare (ignore end))
               (setf callback t)
               (rove:ok (eq :released (wal-page-publication-state first)))
               (rove:ok (= +clog-committed+ (pending-clog-raw-status 44)))
               (rove:ok (= +clog-committed+ (pending-clog-raw-status 45)))
               (rove:ok (= +clog-committed+ (pending-clog-raw-status 46)))
               (rove:ok (= 46 (wal-page-publication-xid *wal-pending-page-publication*))))
          :source-id :test-source)
         (rove:ok callback)
         (rove:ok (null *wal-pending-page-publication*))))))

(defun queued-clog-prefix-result (second-xid marker)
  (call-with-queued-clog-test
   (lambda ()
     (flet ((write-page (xid value)
              (let ((page (page-init (make-page))) (*wal-row-page-write-p* t))
                (setf (backend-xid *backend*) xid (aref page 100) value)
                (wal-buffer-write 7310 0 page))))
       (write-page 44 marker)
       (let ((first (sb-thread:with-mutex (*wal-lock*)
                      (wal-admit-transaction-under-lock 44 nil))))
         (write-page second-xid (1+ marker))
         (sb-thread:with-mutex (*wal-lock*)
           (let ((second (wal-admit-transaction-under-lock second-xid nil)))
             (wal-flush)
             (wal-drain-page-publications-through-under-lock first)
             (unless (and (= +clog-committed+ (pending-clog-raw-status 44))
                          (= +clog-in-progress+ (clog-get second-xid))
                          (= +clog-in-progress+ (pending-clog-raw-status second-xid))
                          (= marker (aref (smgr-read 7310 0) 100))
                          (= (1+ marker) (aref (wal-visible-page-under-lock 7310 0 :main) 100))
                          (eq second *wal-pending-page-publication*))
               (return-from queued-clog-prefix-result nil))
             (wal-settle-page-publications-under-lock)
             (and (= +clog-committed+ (pending-clog-raw-status second-xid))
                  (= (1+ marker) (aref (smgr-read 7310 0) 100))
                  (zerop (hash-table-count *clog-pending-commits*))
                  (null *wal-pending-page-publication*)))))))))

(cl-spec:defproperty queued-clog-and-pages-retire-the-same-prefix
    ((second-xid (range integer 45 99)) (marker (range integer 0 254)))
  (:about wal-admit-transaction-under-lock)
  (:trials (:normal 100))
  (queued-clog-prefix-result second-xid marker))

(rove:deftest queued-clog-and-pages-prefix-contract
    (unit-check-property 'queued-clog-and-pages-retire-the-same-prefix))

(rove:deftest queued-transaction-terminal-failures-preserve-or-release-the-owner
    (dolist (phase '(:install :reserve-return :reserved :inserting :published :linked))
      (call-with-queued-clog-test
       (lambda ()
         (let ((reserve (symbol-function 'clog-reserve-commit-under-wal-lock))
               (pause (symbol-function 'wal-test-pause))
               (stop (symbol-function 'wal-fail-stop))
               (owner nil) (failure (make-condition 'simple-error :format-control "terminal boundary failure")))
           (unwind-protect
                (progn
                  (setf (symbol-function 'clog-reserve-commit-under-wal-lock)
                        (lambda (&rest arguments)
                          (let ((completion (apply reserve arguments)))
                            (setf owner (clog-commit-completion-owner completion))
                            (when (eq phase :reserve-return) (error failure))
                            completion))
                        (symbol-function 'wal-test-pause)
                        (lambda (point)
                          (when (eq point (case phase
                                            (:install :before-clog-reservation-install)
                                            (:reserved :after-clog-reservation)
                                            (:inserting :before-terminal-append)
                                            (:published :before-page-publication-transfer)
                                            (:linked :after-page-publication-transfer)))
                            (setf owner *wal-page-publication-appender*)
                            (error failure)))
                        (symbol-function 'wal-fail-stop)
                        (lambda (condition)
                          (rove:ok (not (sb-thread:holding-mutex-p *wal-lock*)))
                          (setf *wal-poisoned* t)
                          (error condition)))
                  (rove:ok
                   (eq failure
                       (handler-case
                           (with-wal-publication-fence (begin)
                             (begin)
                             (wal-admit-transaction-under-lock 44 nil))
                         (error (condition) condition))))
                  (rove:ok *wal-poisoned*)
                  (rove:ok owner)
                  (let ((preterminal-p (member phase '(:install :reserve-return :reserved))))
                    (rove:ok (eql (not (null preterminal-p))
                                  (zerop (hash-table-count *clog-pending-commits*)))))
                  (rove:ok (eql (not (null (member phase '(:install :reserve-return :reserved))))
                                (logical-spool-closed-p (wal-page-publication-spool owner))))
                  (rove:ok (eq (if (eq phase :linked) owner nil) *wal-pending-page-publication*)))
             (setf (symbol-function 'clog-reserve-commit-under-wal-lock) reserve
                   (symbol-function 'wal-test-pause) pause
                   (symbol-function 'wal-fail-stop) stop)
             (when (and owner (not (eq owner *wal-pending-page-publication*))
                        (not (logical-spool-closed-p (wal-page-publication-spool owner))))
               (sb-thread:with-mutex (*wal-lock*)
                 (wal-close-primary-page-spool (wal-page-publication-spool owner))))))))))
