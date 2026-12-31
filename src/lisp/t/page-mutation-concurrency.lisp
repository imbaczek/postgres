;;;; Observe a real private DELETE in the disposable update-concurrency server.

(in-package #:pg)

(defstruct page-test-gate
  prepare
  (entered (sb-thread:make-semaphore))
  (release (sb-thread:make-semaphore))
  first second generation blocks)

(defvar *page-test-gate* nil)

(defun page-test-pause (gate node block)
  "Stop the first private copy before any publication lock. While stopped,
record the rival's exact page so the test cannot pass on a different layout."
  (assert (not (sb-thread:holding-mutex-p *write-lock*)))
  (assert (not (sb-thread:holding-mutex-p *wal-lock*)))
  (assert (not (sb-thread:holding-mutex-p *smgr-lock*)))
  (let ((lock (with-smgr-lock
                (find-live-page-lock node :main block))))
    (assert lock)
    (assert (not (sb-thread:holding-mutex-p (page-lock-mutex lock))))
    (if (page-test-gate-first gate)
        (setf (page-test-gate-second gate) lock)
        (progn
          (setf (page-test-gate-first gate) lock
                (page-test-gate-generation gate) (current-page-generation lock)
                (page-test-gate-blocks gate) (buf-nblocks node))
          (sb-thread:signal-semaphore (page-test-gate-entered gate))
          (unless (sb-thread:wait-on-semaphore (page-test-gate-release gate) :timeout 15)
            (error "timed out waiting to release private DELETE"))))))

(defun page-test-arm (&rest delete-pids)
  "Observe private DELETE preparation only. A rival scalar UPDATE also
uses PREPARE-HEAP-CLAIMS to set xmax while it holds the page mutex."
  (assert (and delete-pids (not *page-test-gate*) (not *lock-observation*)))
  (let* ((prepare (symbol-function 'prepare-heap-claims))
         (gate (make-page-test-gate :prepare prepare)))
    (setf *page-test-gate* gate
          *lock-observation* (make-lock-observation)
          (symbol-function 'prepare-heap-claims)
          (lambda (node block page items xid cid &optional successors moving-p)
            (multiple-value-prog1
                (funcall prepare node block page items xid cid successors moving-p)
              (when (and *backend* (member (backend-pid *backend*) delete-pids)
                         (not successors) (not moving-p))
                (page-test-pause gate node block))))))
  :armed)

(defun page-test-map (changes)
  "Check both target bits and the count of untouched bits in this frozen heap."
  (let* ((first (page-test-gate-first *page-test-gate*))
         (second (page-test-gate-second *page-test-gate*))
         (node (page-lock-node first))
         (blocks (buf-nblocks node)))
    (multiple-value-bind (visible frozen) (visibilitymap-count node blocks)
      (assert (= visible frozen (- blocks changes))))
    (assert (= (visibilitymap-status node (page-lock-block first)) (if (= changes 2) 0 3)))
    (when (plusp changes)
      (assert (zerop (visibilitymap-status node (page-lock-block second))))))
  :verified)

(defun page-test-resume (mode)
  (let* ((gate *page-test-gate*)
         (first (page-test-gate-first gate))
         (second (page-test-gate-second gate)))
    (setf (symbol-function 'prepare-heap-claims) (page-test-gate-prepare gate))
    (unwind-protect
         (progn
           (ecase mode
             (:separate (assert (/= (page-lock-node first) (page-lock-node second))))
             (:shared-vm
              (assert (= (page-lock-node first) (page-lock-node second)))
              (assert (/= (page-lock-block first) (page-lock-block second)))
              (assert (= (visibilitymap-location (page-lock-block first))
                         (visibilitymap-location (page-lock-block second)))))
             (:extension
              (assert (null second))
              (assert (> (buf-nblocks (page-lock-node first)) (page-test-gate-blocks gate))))
             (:same (assert (eq first second)))
             ((:update-neighbor :unchanged) (assert (null second))))
           (assert (eq (or (eq mode :same) (eq mode :update-neighbor))
                       (/= (page-test-gate-generation gate) (current-page-generation first)))))
      (sb-thread:signal-semaphore (page-test-gate-release gate))))
  :resumed)

(defun page-test-owners ()
  (sb-thread:with-mutex (*smgr-lock* :wait-p nil)
    (loop for owner in *pinned-page-locks*
          collect (list (page-lock-node owner) (page-lock-block owner)
                        (page-lock-users owner) (page-lock-generation owner)
                        (sb-thread:mutex-owner (page-lock-mutex owner))))))

(defun page-test-finish (expected-retries)
  (let ((gate (shiftf *page-test-gate* nil))
        (samples (shiftf *lock-observation* nil)))
    (setf (symbol-function 'prepare-heap-claims) (page-test-gate-prepare gate))
    (sb-thread:signal-semaphore (page-test-gate-release gate))
    (when expected-retries
      (assert (with-smgr-lock (null *pinned-page-locks*)))
      (assert (= expected-retries (second (assoc :page-retries (lock-observation-snapshot samples)))))))
  :clean)

(defun page-test-overflow-files ()
  "Resolve both heaps and both indexes in the disposable crash fixture."
  (with-catalog-read-lock
    (let* ((database (gethash "postgres" (catalog-databases *catalog*)))
           (table (gethash "shared_overflow" (database-tables database)))
           (toast (pg-class-toast table)))
      (list (pg-class-relfilenode table)
            (pg-index-relfilenode (first (table-indexes table database)))
            (pg-toast-relfilenode toast)
            (pg-toast-index-relfilenode toast)))))

(defun page-test-contributors (node index winner other)
  "Before the crash require both XIDs in the heap, primary indexes and
TOAST index. The backend sessions are idle in transactions."
  (let ((samples (lock-observation-snapshot (shiftf *lock-observation* nil))))
    (dolist (kind '(:page-content :heap-extension))
      (assert (>= (reduce #'+ (third (assoc kind samples))) 2))))
  (assert (with-smgr-lock (null *pinned-page-locks*)))
  (destructuring-bind (parent primary chunks toast-index) (page-test-overflow-files)
    (assert (> (buf-nblocks chunks) (smgr-nblocks chunks)))
    (with-wal-page-state-lock
      (flet ((shared-p (key)
               (let ((contributors (gethash key *wal-page-cache-xids*)))
                 (and (member winner contributors) (member other contributors)))))
        (assert (shared-p (wal-page-key node 0)))
        (assert (shared-p (wal-page-key parent 0)))
        (dolist (file (list index primary toast-index))
          (assert (loop for key being the hash-keys of *wal-page-cache*
                          thereis (and (= file (first key)) (eq :main (second key)) (shared-p key))))))))
  :verified)

(defun page-test-recovered (node index winner other committed-p)
  "Check every stamped heap, map, index and TOAST page on disk.
The transaction without a terminal record must be logically aborted even
when its physical tuple edits share a durable image with the winner."
  (assert (not *wal-poisoned*))
  (with-wal-page-state-lock
    (assert (null *wal-pending-page-publication*))
    (assert (zerop (hash-table-count *wal-page-cache*))))
  (assert (xid-aborted-p other))
  (assert (if committed-p (xid-committed-p winner) (xid-aborted-p winner)))
  (sb-thread:with-mutex (*clog-lock*)
    (assert (zerop (hash-table-count *clog-pending-commits*))))
  (flet ((check (file fork)
           (let ((blocks (smgr-nblocks file fork)))
             (assert (plusp blocks))
             (dotimes (block blocks)
               (let ((page (smgr-read file block fork)))
                 (assert (plusp (page-u64 page +pd-lsn-off+)))
                 (buf-verify-page page file block fork))))))
    (check node :main)
    (check node :visibility)
    (check index :main)
    (dolist (file (page-test-overflow-files))
      (check file :main)))
  :verified)
