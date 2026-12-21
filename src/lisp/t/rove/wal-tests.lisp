;;;; wal-tests.lisp -- WAL scan fixtures and pending commit-log completion tests.

(in-package #:pg)

(defun call-with-wal-scan-test-files (segments durable-lsn function)
  "Run FUNCTION with isolated WAL files and a known durable boundary.
Each entry in SEGMENTS contains a segment number followed by its byte vectors."
  (let* ((*pgdata* (merge-pathnames
                    (format nil "pg-wal-scan-~d-~d/" (sb-posix:getpid) (random 1000000))
                    (uiop:temporary-directory)))
         (*wal-checkpoint-lsn* 0)
         (*wal-checkpoint-snapshot* nil)
         (*wal-durable-lsn* durable-lsn)
         (*wal-insert-timeline* 1)
         (*wal-segment-namespace* :timeline))
    (ensure-directories-exist (wal-directory))
    (unwind-protect
         (progn
           (dolist (entry segments)
             (with-open-file (stream (wal-segment-path (first entry))
                                     :direction :output
                                     :element-type '(unsigned-byte 8)
                                     :if-exists :error)
               (dolist (bytes (rest entry))
                 (write-sequence bytes stream))))
           (funcall function))
      (uiop:delete-directory-tree *pgdata* :validate t :if-does-not-exist :ignore))))

(declaim (special *clog-pending-commits* *wal-storage-incarnation*))

(defun call-with-pending-clog-test (function)
  (let* ((*pgdata* (merge-pathnames
                    (format nil "pg-pending-clog-~d-~d/" (sb-posix:getpid) (random 1000000))
                    (uiop:temporary-directory)))
         (*clog-stream* nil)
         (*clog-pending-commits* (make-hash-table :test #'eql))
         (*wal-storage-incarnation* (gensym "TEST-WAL-STORE-"))
         (*wal-fpw-state* nil) (*wal-logical-policy* nil) (*wal-logical-info* nil)
         (*wal-ready* t) (*wal-poisoned* nil) (*physical-recovery-failed-p* nil)
         (*wal-insert-timeline* 1) (*wal-end-lsn* 200) (*wal-durable-lsn* 100))
    (declare (special *clog-pending-commits* *wal-storage-incarnation*))
    (ensure-directories-exist *pgdata*)
    (unwind-protect
         (progn (clog-init :initialize t) (funcall function))
      (when *clog-stream* (ignore-errors (close *clog-stream*)))
      (uiop:delete-directory-tree *pgdata* :validate t :if-does-not-exist :ignore))))

(rove:deftest pending-clog-fixture-isolates-logical-info-incarnation
    (let* ((*wal-storage-incarnation* (gensym "OUTER-CLOG-STORE-"))
           (*wal-logical-info-generation* 1)
           (*wal-logical-info*
             (%make-wal-logical-info *wal-storage-incarnation* 1 nil))
           (outer-info *wal-logical-info*)
           (outer-incarnation *wal-storage-incarnation*))
      (call-with-pending-clog-test
       (lambda ()
         (rove:ok (not (eq outer-incarnation *wal-storage-incarnation*)))
         (rove:ok (null *wal-logical-info*))))
      (rove:ok (eq outer-info *wal-logical-info*))
      (rove:ok (eq outer-incarnation *wal-storage-incarnation*))))

(defun pending-clog-raw-status (xid)
  (with-open-file (in (clog-path) :element-type '(unsigned-byte 8))
    (file-position in (clog-byte-index xid))
    (ldb (byte 2 (clog-bit-shift xid)) (read-byte in nil 0))))

(cl-spec:defproperty positional-clog-roundtrip
    ((position (range integer 1 8193)) (slot (range integer 0 3))
                                       (status (member 1 2)))
  (:about clog-get clog-set)
  (:trials (:normal 100))
  (call-with-pending-clog-test
   (lambda ()
     (let* ((xid (+ (* position 4) slot))
            (neighbor (+ (* position 4) (mod (1+ slot) 4))))
       (clog-set xid status)
       (file-position *clog-stream* 1)
       (clog-set neighbor +clog-aborted+)
       (and (= status (clog-get xid) (pending-clog-raw-status xid))
            (= +clog-aborted+ (clog-get neighbor))
            (= (1+ position) (clog-file-extent))
            (= +clog-in-progress+ (clog-get (+ xid 4)))
            (= 1 (file-position *clog-stream*))
            (progn
              (clog-set xid +clog-in-progress+)
              (clog-set neighbor +clog-in-progress+)
              (and (= 1 (file-position *clog-stream*))
                   (= (1+ position) (clog-file-extent))
                   (zerop (pending-clog-raw-status xid))
                   (zerop (pending-clog-raw-status neighbor)))))))))

(rove:deftest positional-clog-preserves-offset-and-neighbor-status
    (unit-check-property 'positional-clog-roundtrip))

(cl-spec:defproperty vacuum-inserter-window-boundaries
    ((xid (range integer 12 1024)))
  (:about vacuum-visible-inserter-p)
  (:trials (:normal 12))
  (call-with-pending-clog-test
   (lambda ()
     (let ((*clog-terminal-status-cache* (make-clog-terminal-status-cache)))
       (clog-set (- xid 2) +clog-committed+)
       (clog-set (1- xid) +clog-committed+)
       (clog-set xid +clog-committed+)
       (clog-set (+ xid 2) +clog-aborted+)
       (flet ((visible (id) (vacuum-visible-inserter-p id id (+ xid 3) xid)))
         ;; Warm a packed range without promoting XID to a hot pair.
         (and (xid-committed-p (- xid 2))
              (xid-committed-p (1- xid))
              (svref *clog-terminal-status-cache* +clog-terminal-window-slot+)
              (visible xid)
              (= (svref *clog-terminal-status-cache* 0) (1- xid))
              (not (vacuum-visible-inserter-p xid xid xid xid))
              (not (vacuum-visible-inserter-p xid xid (+ xid 2) (1+ xid)))
              (not (visible (+ xid 2)))
              (not (visible (1+ xid)))
              ;; The zero bit in the window must not hide a later commit.
              (progn (clog-set (1+ xid) +clog-committed+)
                     (visible (1+ xid)))))))))

(rove:deftest vacuum-rechecks-unfinished-inserters
    (unit-check-property 'vacuum-inserter-window-boundaries))

(cl-spec:defproperty probe-status-rechecks-visibility
    ((xid (range integer 12 1024)))
  (:about terminal-index-status-cache heap-tuple-visible-p)
  (:trials (:normal 12))
  (call-with-pending-clog-test
   (lambda ()
     (let* ((*backend* (make-backend))
            (*wal-page-cache* (make-hash-table :test #'equal))
            (*wal-clean-read-token* nil)
            (*wal-pending-page-publication* nil)
            (*wal-pending-page-publication-tail* nil)
            (*session-index-branches* :cold)
            (node 7318)
            (after (make-snapshot-struct :xmin (1+ xid) :xmax (+ xid 2) :curcid 1))
            (during (make-snapshot-struct :xmin xid :xmax (+ xid 2) :xip (list xid) :curcid 1)))
       (flet ((visible (snapshot)
                (let ((*clog-terminal-status-cache* (terminal-index-status-cache node)))
                  (heap-tuple-visible-p xid 0 0 snapshot nil))))
         (and (call-with-btree-relation-read-lock
               node
               (lambda ()
                 (setf *session-index-branches* (btree-new-branch-cache node))
                 (let ((cache (terminal-index-status-cache node)))
                   (and cache
                        (not (visible after))
                        (progn (clog-set xid +clog-committed+) (visible after))
                        (eq cache (terminal-index-status-cache node))
                        (not (visible during))
                        (visible after)
                        (progn
                          (close *clog-stream*)
                          (clog-init)
                          (clog-set xid +clog-aborted+)
                          (not (eq cache (terminal-index-status-cache node))))
                        (not (visible after))
                        (let ((*wal-clean-read-token* nil))
                          (null (terminal-index-status-cache node)))))))
              (null (terminal-index-status-cache node))))))))

(rove:deftest terminal-index-status-follows-branch-and-stream
    (unit-check-property 'probe-status-rechecks-visibility))

(rove:deftest positional-clog-detects-truncation-after-a-hit
    (call-with-pending-clog-test
     (lambda ()
       (clog-set 12 +clog-committed+ :fsync t)
       (rove:ok (= +clog-committed+ (clog-get 12)))
       (sb-posix:ftruncate (sb-sys:fd-stream-fd *clog-stream*) 3)
       (dolist (xid '(12 16))
         (rove:ok (equal "XX001"
                         (handler-case (clog-get xid)
                           (pg-error (e) (pg-error-sqlstate e)))))))))

(defun pending-clog-reservation-result (slot)
  (call-with-pending-clog-test
   (lambda ()
     (let* ((xid (+ 12 slot))
            (neighbor (+ 12 (mod (1+ slot) 4)))
            (owner (list :prepared-owner))
            (completion nil))
       (sb-thread:with-mutex (*wal-lock*)
         (setf completion (clog-reserve-commit-under-wal-lock xid 240 owner)))
       (clog-set neighbor +clog-aborted+ :fsync t)
       (clog-fsync)
       (and (= +clog-in-progress+ (clog-get xid))
            (= +clog-in-progress+ (pending-clog-raw-status xid))
            (= +clog-aborted+ (pending-clog-raw-status neighbor))
            (eq owner (clog-commit-completion-owner completion))
            (eq :reserved (clog-commit-completion-state completion))
            (handler-case (progn (clog-set xid +clog-aborted+) nil)
              (wal-input-validation-error () t))
            (handler-case (progn (clog-init) nil)
              (wal-input-validation-error () t))
            (sb-thread:with-mutex (*wal-lock*)
              (clog-cancel-reserved-commit-under-wal-lock completion owner)
              (zerop (hash-table-count *clog-pending-commits*))))))))

(cl-spec:defproperty reserved-clog-neighbor-writes-remain-in-progress
    ((slot (range integer 0 3)))
  (:about clog-reserve-commit-under-wal-lock)
  (:trials (:normal 100))
  (pending-clog-reservation-result slot))

(rove:deftest reserved-clog-is-invisible-but-excludes-storage-writers
    (unit-check-property 'reserved-clog-neighbor-writes-remain-in-progress))

(rove:deftest reserved-clog-retains-ambiguous-terminal-attempt
    (call-with-pending-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*)
         (let* ((owner (list :prepared-owner))
                (completion (clog-reserve-commit-under-wal-lock 12 240 owner)))
           (rove:ok
            (handler-case
                (progn (clog-check-commit-boundary-under-wal-lock 12 240) nil)
              (wal-input-validation-error () t)))
           (clog-begin-reserved-commit-under-wal-lock completion owner)
           (rove:ok
            (handler-case
                (progn (clog-cancel-reserved-commit-under-wal-lock completion owner) nil)
              (wal-input-validation-error () t)))
           (rove:ok (eq completion (gethash 12 *clog-pending-commits*)))
           (rove:ok (eq owner (clog-commit-completion-owner completion)))
           (rove:ok (= +clog-in-progress+ (clog-get 12)))
           (setf *wal-end-lsn* 241)
           (rove:ok
            (handler-case
                (progn (clog-publish-reserved-commit-under-wal-lock completion owner 240) nil)
              (wal-input-validation-error () t)))
           (rove:ok (eq :inserting (clog-commit-completion-state completion)))
           (setf *wal-end-lsn* 240)
           (clog-publish-reserved-commit-under-wal-lock completion owner 240)
           (rove:ok (= +clog-in-progress+ (clog-get 12)))
           (rove:ok
            (handler-case
                (progn (clog-complete-reserved-commit-under-wal-lock completion owner) nil)
              (wal-input-validation-error () t)))
           (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 12)))
           (setf *wal-durable-lsn* 240)
           (clog-complete-reserved-commit-under-wal-lock completion owner)
           (rove:ok (eq :materialized (clog-commit-completion-state completion)))
           (rove:ok (zerop (hash-table-count *clog-pending-commits*)))
           (rove:ok (= +clog-committed+ (pending-clog-raw-status 12)))
           (clog-complete-reserved-commit-under-wal-lock completion owner))))))

(rove:deftest reserved-clog-write-failure-retains-completion-for-retry
    (call-with-pending-clog-test
     (lambda ()
       (let ((write (symbol-function 'clog-write-status-under-lock))
             (calls 0))
         (unwind-protect
              (sb-thread:with-mutex (*wal-lock*)
                (let* ((owner (list :prepared-owner))
                       (completion (clog-reserve-commit-under-wal-lock 12 240 owner))
                       (failure (make-condition 'simple-error :format-control "CLOG write failure")))
                  (clog-begin-reserved-commit-under-wal-lock completion owner)
                  (setf *wal-end-lsn* 240 *wal-durable-lsn* 240)
                  (clog-publish-reserved-commit-under-wal-lock completion owner 240)
                  (setf (symbol-function 'clog-write-status-under-lock)
                        (lambda (&rest arguments)
                          (declare (ignore arguments))
                          (incf calls)
                          (error failure)))
                  (rove:ok
                   (eq failure
                       (handler-case
                           (clog-complete-reserved-commit-under-wal-lock completion owner)
                         (error (condition) condition))))
                  (rove:ok (eq completion (gethash 12 *clog-pending-commits*)))
                  (rove:ok (eq :committed (clog-commit-completion-state completion)))
                  (rove:ok (= +clog-committed+ (clog-get 12)))
                  (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 12)))
                  (setf (symbol-function 'clog-write-status-under-lock)
                        (lambda (&rest arguments) (incf calls) (apply write arguments)))
                  (clog-complete-reserved-commit-under-wal-lock completion owner)
                  (clog-complete-reserved-commit-under-wal-lock completion owner)
                  (rove:ok (= calls 2))
                  (rove:ok (eq :materialized (clog-commit-completion-state completion)))
                  (rove:ok (zerop (hash-table-count *clog-pending-commits*)))))
           (setf (symbol-function 'clog-write-status-under-lock) write))))))

(rove:deftest reserved-clog-rejects-foreign-identity-and-conflicting-slot
    (call-with-pending-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*)
         (let* ((owner (list :prepared-owner))
                (completion (clog-reserve-commit-under-wal-lock 12 240 owner))
                (token *wal-storage-incarnation*))
           (dolist (fault '(:owner :alias :end :store :timeline))
             (let ((*wal-storage-incarnation* (if (eq fault :store) (gensym "OTHER-") token))
                   (*wal-insert-timeline* (if (eq fault :timeline) 2 1)))
               (rove:ok
                (handler-case
                    (progn
                      (case fault
                        (:alias (clog-reserve-commit-under-wal-lock (+ 12 (ash 1 32)) 240 owner))
                        (:end (clog-reserve-commit-under-wal-lock 12 241 owner))
                        (t (clog-begin-reserved-commit-under-wal-lock
                            completion (if (eq fault :owner) (list :foreign) owner))))
                      nil)
                  (wal-input-validation-error () t)))))
           (rove:ok (eq :reserved (clog-commit-completion-state completion)))
           (clog-cancel-reserved-commit-under-wal-lock completion owner))))))

(defun publish-test-clog-completion (xid end owner)
  (let ((completion (clog-reserve-commit-under-wal-lock xid end owner)))
    (clog-begin-reserved-commit-under-wal-lock completion owner)
    (setf *wal-end-lsn* end)
    (clog-publish-reserved-commit-under-wal-lock completion owner end)
    completion))

(rove:deftest pending-clog-materializes-only-its-exact-durable-tag
    (call-with-pending-clog-test
     (lambda ()
       (clog-set 13 +clog-aborted+ :fsync t)
       (sb-thread:with-mutex (*wal-lock*)
         (let* ((owner :test-publication)
                (completion (publish-test-clog-completion 12 240 owner)))
           (rove:ok (handler-case (progn (clog-complete-reserved-commit-under-wal-lock completion owner) nil)
                      (wal-input-validation-error () t)))
           (rove:ok (eq completion (gethash 12 *clog-pending-commits*)))
           (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 12)))
           (setf *wal-durable-lsn* 240)
           (clog-complete-reserved-commit-under-wal-lock completion owner)
           (rove:ok (zerop (hash-table-count *clog-pending-commits*)))
           (rove:ok (= +clog-committed+ (clog-get 12)))
           (rove:ok (= +clog-committed+ (pending-clog-raw-status 12)))
           (rove:ok (= +clog-aborted+ (pending-clog-raw-status 13))))))))

(rove:deftest pending-clog-rejects-stale-incarnations-timelines-and-aliases
    (call-with-pending-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*)
         (let* ((xid (+ 12 (ash 1 32)))
                (owner :test-publication)
                (completion (publish-test-clog-completion xid 240 owner))
                (original *wal-storage-incarnation*))
           (setf *wal-durable-lsn* 240)
           (dolist (fault '(:incarnation :timeline :identity :alias :end))
             (let ((*wal-storage-incarnation* (if (eq fault :incarnation) (gensym "OTHER-") original))
                   (*wal-insert-timeline* (if (eq fault :timeline) 2 1)))
               (rove:ok
                (handler-case
                    (progn
                      (case fault
                        (:alias (clog-reserve-commit-under-wal-lock 12 241 :alias))
                        (:end (clog-reserve-commit-under-wal-lock xid 241 owner))
                        (:identity
                         (clog-complete-reserved-commit-under-wal-lock
                          (copy-clog-commit-completion completion) owner))
                        (t (clog-complete-reserved-commit-under-wal-lock completion owner)))
                      nil)
                  (wal-input-validation-error () t)))))
           (rove:ok (eq completion (gethash 12 *clog-pending-commits*)))
           (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 12)))
           (clog-complete-reserved-commit-under-wal-lock completion owner))))))

(rove:deftest pending-clog-rejects-direct-overwrite-and-invalid-boundaries
    (call-with-pending-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*)
         (dolist (entry '((2 240) (12 0) (12 200) (4294967296 240)))
           (destructuring-bind (xid end) entry
             (rove:ok (handler-case
                          (progn (clog-reserve-commit-under-wal-lock xid end :test-publication) nil)
                        (wal-input-validation-error () t)))))
         (rove:ok (zerop (hash-table-count *clog-pending-commits*)))
         (clog-reserve-commit-under-wal-lock 12 240 :test-publication))
       (dolist (xid (list 12 (+ 12 (ash 1 32))))
         (dolist (status (list +clog-committed+ +clog-aborted+))
           (rove:ok (handler-case (progn (clog-set xid status :fsync t) nil)
                      (wal-input-validation-error () t)))))
       (rove:ok (= +clog-in-progress+ (clog-get 12)))
       (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 12))))))

(rove:deftest pending-clog-write-and-fsync-failures-retain-the-owned-tag
    (dolist (phase '(:before-write :after-write :fsync :closed))
      (call-with-pending-clog-test
       (lambda ()
         (let ((write (symbol-function 'clog-write-status-under-lock))
               (sync (symbol-function 'fsync-stream))
               (failed nil))
           (unwind-protect
                (sb-thread:with-mutex (*wal-lock*)
                  (let* ((owner :test-publication)
                         (completion (publish-test-clog-completion 12 240 owner)))
                    (setf *wal-durable-lsn* 240)
                    (case phase
                      (:fsync
                       (setf (symbol-function 'fsync-stream)
                             (lambda (stream)
                               (declare (ignore stream))
                               (setf failed t)
                               (error "CLOG fsync failure"))))
                      (:closed
                       (setf (symbol-function 'clog-write-status-under-lock)
                             (lambda (&rest arguments)
                               (let ((*clog-stream* (open (clog-path) :element-type '(unsigned-byte 8))))
                                 (close *clog-stream*)
                                 (setf failed t)
                                 (apply write arguments)))))
                      (otherwise
                       (setf (symbol-function 'clog-write-status-under-lock)
                             (lambda (&rest arguments)
                               (when (eq phase :after-write) (apply write arguments))
                               (setf failed t)
                               (error "CLOG byte write failure")))))
                    (rove:ok
                     (handler-case
                         (progn
                           (clog-complete-reserved-commit-under-wal-lock
                            completion owner :fsync (eq phase :fsync))
                           nil)
                       (error () failed)))
                    (rove:ok (eq completion (gethash 12 *clog-pending-commits*)))
                    (rove:ok (= +clog-committed+ (clog-get 12)))
                    (setf (symbol-function 'clog-write-status-under-lock) write
                          (symbol-function 'fsync-stream) sync)
                    (clog-complete-reserved-commit-under-wal-lock completion owner)
                    (rove:ok (zerop (hash-table-count *clog-pending-commits*)))
                    (rove:ok (= +clog-committed+ (pending-clog-raw-status 12)))))
             (setf (symbol-function 'clog-write-status-under-lock) write
                   (symbol-function 'fsync-stream) sync)))))))

(rove:deftest pending-clog-blocks-destructive-lifecycle-before-effects
    (call-with-pending-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*) (clog-reserve-commit-under-wal-lock 12 240 :test-publication))
       (let ((stream *clog-stream*) (token *wal-storage-incarnation*)
                                    (append (symbol-function 'wal-append-record)) (appended nil))
         (unwind-protect
              (progn
                (setf (symbol-function 'wal-append-record)
                      (lambda (&rest arguments) (declare (ignore arguments)) (setf appended t)))
                (dolist (operation (list #'clog-init #'clog-reset #'wal-init #'wal-checkpoint-core
                                         #'physical-recovery-open-storage
                                         #'physical-promotion-adopt-live-child-runtime
                                         (lambda () (physical-promotion-restore-cold-state nil nil))))
                  (rove:ok (handler-case (progn (funcall operation) nil)
                             (wal-input-validation-error () t)))
                  (rove:ok (eq token *wal-storage-incarnation*))
                  (rove:ok (eq stream *clog-stream*))
                  (rove:ok (open-stream-p stream))
                  (rove:ok (not appended)))
                (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 12))))
           (setf (symbol-function 'wal-append-record) append))))))

(rove:deftest clog-reset-holds-wal-through-file-replacement
    (call-with-pending-clog-test
     (lambda ()
       (let ((record (symbol-function 'wal-log-clog-reset-under-lock))
             (attempted (sb-thread:make-semaphore))
             (acquired (sb-thread:make-semaphore))
             (waiter nil) (calls 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'wal-log-clog-reset-under-lock)
                      (lambda ()
                        (rove:ok (sb-thread:holding-mutex-p *wal-lock*))
                        (incf calls)))
                (clog-reset
                 :fsync-directory-function
                 (lambda (path)
                   (fsync-directory path)
                   (rove:ok (sb-thread:holding-mutex-p *wal-lock*))
                   (setf waiter
                         (sb-thread:make-thread
                          (lambda ()
                            (sb-thread:signal-semaphore attempted)
                            (sb-thread:with-mutex (*wal-lock*)
                              (sb-thread:signal-semaphore acquired)))
                          :name "CLOG reset competing WAL owner"))
                   (rove:ok (sb-thread:wait-on-semaphore attempted :timeout 2))
                   (rove:ok (not (sb-thread:wait-on-semaphore acquired :timeout 0.05)))))
                (rove:ok (= 1 calls))
                (rove:ok (sb-thread:wait-on-semaphore acquired :timeout 2))
                (sb-thread:join-thread waiter))
           (setf (symbol-function 'wal-log-clog-reset-under-lock) record)
           (when (and waiter (sb-thread:thread-alive-p waiter))
             (sb-thread:join-thread waiter :timeout 2 :default :timeout)))))))

(declaim (special *wal-pending-page-publication*))

(rove:deftest fresh-snapshot-settles-pending-page-and-clog-prefix
    (dolist (boundary-p '(nil t))
      (call-with-queued-clog-test
       (lambda ()
         (let ((capture (symbol-function 'make-snapshot-under-xid-lock))
               (registration (make-snapshot-registration))
               (*physical-recovery-state* nil)
               (captures 0) (last-end nil))
           (unwind-protect
                (progn
                  (loop for xid in '(44 45) for block from 0 do
                    (let ((page (page-init (make-page))) (*wal-row-page-write-p* t))
                      (setf (backend-xid *backend*) xid (aref page 100) (+ 10 block))
                      (wal-buffer-write 7310 block page))
                    (sb-thread:with-mutex (*wal-lock*)
                      (setf last-end
                            (wal-page-publication-terminal-end
                             (wal-admit-transaction-under-lock xid nil)))))
                  (setf (symbol-function 'make-snapshot-under-xid-lock)
                        (lambda (curcid &key register)
                          (assert (sb-thread:holding-mutex-p *wal-lock*))
                          (assert (sb-thread:holding-mutex-p *xid-lock*))
                          (assert (null *wal-pending-page-publication*))
                          (assert (= +clog-committed+ (pending-clog-raw-status 44)))
                          (assert (= +clog-committed+ (pending-clog-raw-status 45)))
                          (assert (= 10 (aref (smgr-read 7310 0) 100)))
                          (assert (= 11 (aref (smgr-read 7310 1) 100)))
                          (incf captures)
                          (funcall capture curcid :register register)))
                  (if boundary-p
                      (sb-thread:with-mutex (*write-lock*)
                        (multiple-value-bind (snapshot boundary restart)
                            (wal-capture-snapshot-boundary-under-writer-lock 7 registration)
                          (rove:ok (= last-end boundary restart))
                          (rove:ok (null (snapshot-xip snapshot)))))
                      (rove:ok (null (snapshot-xip (make-snapshot 7 :register registration)))))
                  (rove:ok (= 1 captures))
                  (rove:ok (snapshot-registration-active-p registration)))
             (setf (symbol-function 'make-snapshot-under-xid-lock) capture)
             (release-snapshot-registration registration)))))))

(rove:deftest fresh-snapshot-settlement-failure-skips-xid-capture
    (dolist (boundary-p '(nil t))
      (dolist (exit-kind '(:error :nonlocal))
        (call-with-queued-clog-test
         (lambda ()
           (let ((flush (symbol-function 'wal-flush-core))
                 (capture (symbol-function 'make-snapshot-under-xid-lock))
                 (stop (symbol-function 'wal-fail-stop))
                 (registration (make-snapshot-registration))
                 (*physical-recovery-state* nil)
                 (failure (make-condition 'simple-error :format-control "snapshot prefix flush failed"))
                 (owner nil) (captures 0) (stops 0) (observed nil))
             (unwind-protect
                  (progn
                    (sb-thread:with-mutex (*wal-lock*)
                      (setf owner (wal-admit-transaction-under-lock 44 nil)))
                    (setf (symbol-function 'wal-flush-core)
                          (lambda ()
                            (assert (sb-thread:holding-mutex-p *wal-lock*))
                            (assert (not (sb-thread:holding-mutex-p *xid-lock*)))
                            (if (eq exit-kind :error) (error failure) (throw 'leave :left)))
                          (symbol-function 'make-snapshot-under-xid-lock)
                          (lambda (curcid &key register)
                            (incf captures)
                            (funcall capture curcid :register register))
                          (symbol-function 'wal-fail-stop)
                          (lambda (condition)
                            (assert (not (sb-thread:holding-mutex-p *wal-lock*)))
                            (assert (not (sb-thread:holding-mutex-p *xid-lock*)))
                            (incf stops)
                            (error condition)))
                    (setf observed
                          (handler-case
                              (catch 'leave
                                (if boundary-p
                                    (sb-thread:with-mutex (*write-lock*)
                                      (wal-capture-snapshot-boundary-under-writer-lock 3 registration))
                                    (make-snapshot 3 :register registration)))
                            (error (condition) condition)))
                    (rove:ok (typep observed 'error))
                    (when (eq exit-kind :error) (rove:ok (eq failure observed)))
                    (rove:ok (= 1 stops))
                    (rove:ok (zerop captures))
                    (rove:ok *wal-poisoned*)
                    (rove:ok (eq owner *wal-pending-page-publication*))
                    (rove:ok (not (snapshot-registration-active-p registration)))
                    (rove:ok (null (gethash registration *wal-snapshot-retention-pins*))))
               (setf (symbol-function 'wal-flush-core) flush
                     (symbol-function 'make-snapshot-under-xid-lock) capture
                     (symbol-function 'wal-fail-stop) stop)
               (release-snapshot-registration registration))))))))

(rove:deftest snapshot-construction-errors-do-not-poison-settled-wal
    (call-with-queued-clog-test
     (lambda ()
       (let ((capture (symbol-function 'make-snapshot-under-xid-lock))
             (stop (symbol-function 'wal-fail-stop))
             (*physical-recovery-state* nil)
             (registration (make-snapshot-registration))
             (failure (make-condition 'simple-error :format-control "snapshot construction failed"))
             (stops 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'make-snapshot-under-xid-lock)
                      (lambda (&rest arguments) (declare (ignore arguments)) (error failure))
                      (symbol-function 'wal-fail-stop)
                      (lambda (condition) (incf stops) (error condition)))
                (rove:ok (eq failure (handler-case (make-snapshot 0 :register registration)
                                       (error (condition) condition))))
                (rove:ok (zerop stops))
                (rove:ok (not *wal-poisoned*))
                (rove:ok (not (snapshot-registration-active-p registration)))
                (rove:ok (not (sb-thread:holding-mutex-p *wal-lock*))))
           (setf (symbol-function 'make-snapshot-under-xid-lock) capture
                 (symbol-function 'wal-fail-stop) stop)
           (release-snapshot-registration registration))))))

(rove:deftest queued-transaction-owns-clog-completion-through-drain
    (call-with-queued-clog-test
     (lambda ()
       (sb-thread:with-mutex (*wal-lock*)
         (multiple-value-bind (owner end) (wal-admit-transaction-under-lock 44 nil)
           (let ((completion (wal-page-publication-completion owner)))
             (rove:ok (eq owner *wal-pending-page-publication*))
             (rove:ok (eq owner (clog-commit-completion-owner completion)))
             (rove:ok (eq :published (clog-commit-completion-state completion)))
             (rove:ok (= end (clog-commit-tag-terminal-end (clog-commit-completion-tag completion))))
             (rove:ok (= +clog-in-progress+ (clog-get 44)))
             (rove:ok (= +clog-in-progress+ (pending-clog-raw-status 44)))
             (rove:ok
              (handler-case (progn (wal-drain-page-publications-through-under-lock owner) nil)
                (wal-input-validation-error () t)))
             (let ((*backend* nil))
               (wal-settle-page-publications-under-lock))
             (rove:ok (eq :materialized (clog-commit-completion-state completion)))
             (rove:ok (eq :released (wal-page-publication-state owner)))
             (rove:ok (= +clog-committed+ (pending-clog-raw-status 44)))
             (rove:ok (zerop (hash-table-count *clog-pending-commits*)))
             (rove:ok (null *wal-pending-page-publication*))))))))
