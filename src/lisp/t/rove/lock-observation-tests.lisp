;;;; Completion, nesting and contention of the bounded lock counters.

(in-package #:pg)

(cl-spec:defproperty lock-histograms-preserve-durations
    ((wait (range integer 0 65535)) (hold (range integer 0 65535))
                                    (shift (range integer 0 23)))
  (:about record-lock-sample)
  (:trials (:normal 128))
  (let ((samples (make-lock-observation))
        (ticks (ash hold shift)))
    (record-lock-sample samples (lock-observation-offset :write) wait ticks)
    (record-lock-sample samples (lock-observation-offset :write) 0 0)
    (destructuring-bind (key wait-sum waits hold-sum holds)
        (assoc :write (lock-observation-snapshot samples))
      (declare (ignore key))
      (flet ((matches (bins value)
               (and (= 2 (reduce #'+ bins))
                    (plusp (first bins))
                    (loop for count in (rest bins) for i from 0
                          always (= count
                                    (if (and (>= value (ash 1 i))
                                             (or (= i 30) (< value (ash 2 i))))
                                        1 0))))))
        (and (= wait-sum wait) (= hold-sum ticks)
             (= 32 (length waits) (length holds))
             (matches waits wait) (matches holds ticks))))))

(defun observed-acquisitions (samples kind)
  (reduce #'+ (third (assoc kind (lock-observation-snapshot samples)))))

(rove:deftest lock-observation-nesting-and-unwind
    (let* ((*write-lock* (sb-thread:make-mutex))
           (*catalog-lock* (sb-thread:make-mutex))
           (*catalog-read-token* (list :valid))
           (first (make-lock-observation))
           (second (make-lock-observation))
           (*lock-observation* first))
      (rove:ok (equal '(1 2)
                      (multiple-value-list
                       (with-catalog-read-lock (values 1 2)))))
      (rove:ok *catalog-read-token*)
      (rove:ok (eq :out
                   (catch 'leave
                     (with-write-catalog-locks
                       (setf *lock-observation* second)
                       (with-write-lock-if-needed
                         (note-storage-event :writes 17)
                         (throw 'leave :out))))))
      (rove:ok (null *catalog-read-token*))
      (rove:ok (not (or (sb-thread:mutex-owner *write-lock*)
                        (sb-thread:mutex-owner *catalog-lock*))))
      (rove:ok (= 2 (observed-acquisitions first :write)))
      (rove:ok (= 1 (observed-acquisitions first :catalog)))
      (rove:ok (zerop (observed-acquisitions second :write)))
      (rove:ok (= 17 (second (assoc :writes (lock-observation-snapshot second)))))
      (with-write-lock-if-needed (with-write-lock-if-needed (values)))
      (rove:ok (= 1 (observed-acquisitions second :write)))))

(rove:deftest lock-observation-stopped-and-reentrant-writers
    (let ((*lock-observation* (make-lock-observation))
          (*btree-relation-locks* (make-hash-table :test #'eql)))
      (rove:ok (eq :stopped
                   (with-btree-relation-lock (7 :stop-requested-p (constantly t))
                     (error "stopped writer entered"))))
      (rove:ok (zerop (observed-acquisitions *lock-observation* :btree-write)))
      (with-btree-relation-lock (7)
        (with-btree-relation-lock (7)
          (rove:ok (= 2 (btree-relation-lock-state-writer-depth (btree-relation-lock 7))))))
      (rove:ok (= 1 (observed-acquisitions *lock-observation* :btree-write)))
      (rove:ok (null (btree-relation-lock-state-writer-owner (btree-relation-lock 7))))))

(rove:deftest lock-observation-contention-and-interruption
    (let ((mutex (sb-thread:make-mutex))
          (started (sb-thread:make-semaphore))
          (samples (make-lock-observation))
          (worker nil))
      (flet ((contender ()
               (let ((*lock-observation* samples))
                 (catch 'cancel
                   (with-observed-mutex
                       (:write (progn (sb-thread:signal-semaphore started) mutex))
                     :entered)))))
        (dolist (cancel '(t nil))
          (unwind-protect
               (progn
                 (sb-thread:with-mutex (mutex)
                   (setf worker (sb-thread:make-thread #'contender :name "lock contender"))
                   (unless (sb-thread:wait-on-semaphore started :timeout 5)
                     (error "contender never attempted the mutex, owner ~s"
                            (sb-thread:mutex-owner mutex)))
                   (if cancel
                       (progn
                         (sb-thread:interrupt-thread worker (lambda () (throw 'cancel :cancelled)))
                         (rove:ok (eq :cancelled (sb-thread:join-thread
                                                  worker :timeout 5 :default :timeout))))
                       ;; The contender signalled after starting its wait timer.
                       ;; A fixed sleep can fall within one tick of the SBCL clock.
                       (let ((start (get-internal-real-time)))
                         (unless (sb-ext:wait-for (> (get-internal-real-time) start) :timeout 5)
                           (error "Lock observation clock did not advance")))))
                 (unless cancel
                   (rove:ok (eq :entered (sb-thread:join-thread worker :timeout 5 :default :timeout)))))
            (when (and worker (sb-thread:thread-alive-p worker))
              (sb-thread:join-thread worker :timeout 5 :default nil)))
          (rove:ok (null (sb-thread:mutex-owner mutex)))
          (rove:ok (= (if cancel 0 1) (observed-acquisitions samples :write))))
        (let ((row (assoc :write (lock-observation-snapshot samples))))
          (rove:ok (plusp (second row)))
          (rove:ok (= 1 (reduce #'+ (fifth row))))))))

(rove:deftest lock-observation-interrupted-index-waiter
    (let* ((locks (make-hash-table :test #'eql))
           (*btree-relation-locks* locks)
           (state (btree-relation-lock 7))
           (samples (make-lock-observation))
           (registered (sb-thread:make-semaphore))
           (writer nil))
      (flet ((queue-writer ()
               (let ((*btree-relation-locks* locks)
                     (*lock-observation* samples))
                 (catch 'stop-waiting
                   (with-btree-relation-lock
                       (7 :stop-requested-p
                          (lambda () (sb-thread:signal-semaphore registered) nil))
                     :entered)))))
        (unwind-protect
             (call-with-btree-relation-read-lock
              7
              (lambda ()
                (setf writer (sb-thread:make-thread #'queue-writer :name "index waiter"))
                (unless (sb-thread:wait-on-semaphore registered :timeout 5)
                  (error "writer did not register, owner ~s"
                         (btree-relation-lock-state-writer-owner state)))
                ;; The registration callback runs inside the state mutex.
                ;; Reacquiring it confirms that the writer reached its wait.
                (rove:ok (eql 1 (sb-thread:with-mutex
                                    ((btree-relation-lock-state-mutex state) :timeout 5)
                                  (btree-relation-lock-state-waiting-writers state))))
                (sb-thread:interrupt-thread writer (lambda () (throw 'stop-waiting :cancelled)))
                (rove:ok (eq :cancelled
                             (sb-thread:join-thread writer :timeout 5 :default :timeout)))
                (rove:ok (zerop (btree-relation-lock-state-waiting-writers state)))
                (rove:ok (= 1 (btree-relation-lock-state-reader-count state)))))
          (when (and writer (sb-thread:thread-alive-p writer))
            (sb-thread:join-thread writer :timeout 5 :default nil))))
      (rove:ok (zerop (observed-acquisitions samples :btree-write)))
      (rove:ok (zerop (btree-relation-lock-state-reader-count state)))
      (let ((*lock-observation* samples))
        (rove:ok (eq :acquired (with-btree-relation-lock (7) :acquired))))
      (rove:ok (= 1 (observed-acquisitions samples :btree-write)))))

(rove:deftest index-build-toast-reader-lock-order
    (let* ((*btree-relation-locks* (make-hash-table :test #'eql))
           (*write-lock* (sb-thread:make-mutex))
           (*catalog-read-token* nil)
           (state (btree-relation-lock 7)))
      (flet ((depth () (btree-relation-lock-state-reader-count state)))
        (rove:ok (= 1 (index-build-toast-reader 7 #'depth)))
        (rove:ok (zerop (depth)))
        (with-write-lock
          (rove:ok (zerop (index-build-toast-reader 7 #'depth)))))))

(rove:deftest lock-observation-parallel-updates
    (let* ((samples (make-lock-observation))
           (workers
             (loop repeat 4 collect
                            (sb-thread:make-thread
                             (lambda ()
                               (let ((*lock-observation* samples))
                                 (dotimes (i 1024 :done)
                                   (record-lock-sample samples (lock-observation-offset :smgr) 8 3)
                                   (note-storage-event :reads))))
                             :name "parallel lock sample"))))
      (dolist (worker workers)
        (rove:ok (eq :done (sb-thread:join-thread worker :timeout 5 :default :timeout))))
      (let* ((snapshot (lock-observation-snapshot samples))
             (row (assoc :smgr snapshot)))
        (rove:ok (= (* 8 4096) (second row)))
        (rove:ok (= (* 3 4096) (fourth row)))
        (rove:ok (= 4096 (nth 4 (third row)) (nth 2 (fifth row))
                    (second (assoc :reads snapshot)))))))

(rove:deftest lock-observation-private-page-counts
    (let* ((*lock-observation* (make-lock-observation))
           (source (make-page))
           (copy (copy-private-page source))
           (scratch (make-page)))
      (setf (aref copy 5) 42)
      (rove:ok (= 0 (aref source 5)))
      (rove:ok (eq scratch (copy-private-page copy scratch)))
      (rove:ok (= 42 (aref scratch 5)))
      (let ((snapshot (lock-observation-snapshot *lock-observation*)))
        (rove:ok (= 1 (second (assoc :page-copies snapshot))))
        (rove:ok (= 1 (second (assoc :page-reuse snapshot)))))))
