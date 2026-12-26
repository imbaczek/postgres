;;;; Barriers in the disposable SQL server for page and extension ownership.

(in-package #:pg)

(defstruct dml-test-gate
  owner phase symbol saved node indexes
  (entered (sb-thread:make-semaphore))
  (release (sb-thread:make-semaphore))
  lock neighbor)

(defvar *dml-test-gate* nil)

(defun dml-test-pause (gate)
  "Stop the named writer inside its actual critical section, before WAL.
A second scalar DELETE records its block while the first is still stopped."
  (let* ((lock (first *held-heap-page-locks*))
         (phase (dml-test-gate-phase gate))
         (owner (eq *backend* (dml-test-gate-owner gate))))
    (when (and lock (= (page-lock-node lock) (dml-test-gate-node gate))
               (or (not owner) (not (dml-test-gate-lock gate))))
      (assert (sb-thread:holding-mutex-p (page-lock-mutex lock)))
      (assert (not (sb-thread:holding-mutex-p *write-lock*)))
      (assert (not (sb-thread:holding-mutex-p *wal-lock*)))
      (assert (not (sb-thread:holding-mutex-p *smgr-lock*)))
      (cond
        (owner
         (when (member phase '(:insert :update :toast))
           (dolist (node (dml-test-gate-indexes gate))
             (assert (eq sb-thread:*current-thread*
                         (btree-relation-lock-state-writer-owner (btree-relation-lock node))))))
         (when (eq phase :extension)
           (assert (eq :extension (page-lock-block lock))))
         (when (eq phase :vacuum) (assert (zerop (page-lock-block lock))))
         (when (eq phase :undo) (assert *heap-savepoint-undoing-p*))
         (setf (dml-test-gate-lock gate) lock)
         (sb-thread:signal-semaphore (dml-test-gate-entered gate))
         (unless (sb-thread:wait-on-semaphore (dml-test-gate-release gate) :timeout 15)
           (error "DML writer was not released"))
         ;; Force the pending SQL cancel at the last private edit boundary.
         (when (eq phase :cancel) (check-for-interrupts)))
        ((eq phase :disjoint)
         (setf (dml-test-gate-neighbor gate) (page-lock-block lock)))))))

(defun dml-test-arm (pid name phase)
  "Resolve the idle backend's target before the SQL statement starts.
Interpose only in this test image. Use the same heap primitive in both
sessions so the disjoint-page check observes both content locks."
  (assert (null *dml-test-gate*))
  (let* ((*backend* (lookup-backend pid))
         (table (with-catalog-read-lock (resolve-table-or-error name)))
         (indexes (nth-value 1 (capture-insert-indexes table)))
         (node (if (eq phase :toast)
                   (pg-toast-relfilenode (pg-class-toast table))
                   (pg-class-relfilenode table)))
         (symbol (ecase phase
                   ((:insert :update :toast :extension) 'publish-heap-insert-page)
                   ((:disjoint :claim :cancel) 'write-heap-delete-header)
                   ((:vacuum :undo) 'call-with-heap-page-content)))
         (saved (symbol-function symbol))
         (gate (make-dml-test-gate :owner *backend* :phase phase :node node :indexes indexes
                                   :symbol symbol :saved saved)))
    (when (member phase '(:insert :update :toast)) (assert (>= (length indexes) 2)))
    (setf *dml-test-gate* gate
          (symbol-function symbol)
          (case symbol
            (call-with-heap-page-content
             (lambda (lock function &optional try-earlier-p)
               (funcall saved lock
                        (lambda () (dml-test-pause gate) (funcall function))
                        try-earlier-p)))
            (publish-heap-insert-page
             (lambda (&rest args) (dml-test-pause gate) (apply saved args)))
            (otherwise
             (lambda (&rest args) (multiple-value-prog1 (apply saved args) (dml-test-pause gate)))))))
  :armed)

(defun dml-test-await-pause ()
  (when (sb-thread:wait-on-semaphore (dml-test-gate-entered *dml-test-gate*) :timeout 5)
    :paused))

(defun dml-test-index-waiter ()
  "The fixture has one competing writer and no other user of these indexes."
  (dolist (node (dml-test-gate-indexes *dml-test-gate*))
    (let ((state (btree-relation-lock node)))
      (sb-thread:with-mutex ((btree-relation-lock-state-mutex state))
        (when (and (eq (backend-thread (dml-test-gate-owner *dml-test-gate*))
                       (btree-relation-lock-state-writer-owner state))
                   (= 1 (btree-relation-lock-state-waiting-writers state)))
          (return :queued))))))

(defun dml-test-waiter (pid)
  "Require the live backend to be queued on precisely the held mutex."
  (let* ((lock (dml-test-gate-lock *dml-test-gate*))
         (mutex (page-lock-mutex lock))
         (thread (backend-thread (lookup-backend pid))))
    (when (and (eq mutex (sb-thread::thread-waiting-for thread))
               (eq (sb-thread:mutex-owner mutex) (backend-thread (dml-test-gate-owner *dml-test-gate*)))
               (= 2 (with-smgr-lock (page-lock-users lock))))
      :queued)))

(defun dml-test-release (&optional failed)
  (let* ((gate (shiftf *dml-test-gate* nil))
         (lock (dml-test-gate-lock gate)))
    (setf (symbol-function (dml-test-gate-symbol gate)) (dml-test-gate-saved gate))
    (unwind-protect
         (unless failed
           (assert (eq (sb-thread:mutex-owner (page-lock-mutex lock))
                       (backend-thread (dml-test-gate-owner gate))))
           (when (eq :disjoint (dml-test-gate-phase gate))
             (assert (/= (page-lock-block lock) (dml-test-gate-neighbor gate)))))
      (sb-thread:signal-semaphore (dml-test-gate-release gate))))
  :released)
