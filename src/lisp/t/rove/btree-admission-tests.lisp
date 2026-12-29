;;;; Check B-tree lease admission against incompatible earlier requests.

(in-package #:pg)

(cl-spec:defproperty btree-admission-respects-earlier-conflicts
    ((modes (range integer 0 255)) (removed (range integer 0 255))
                                   (held (range integer 0 2)))
  (:about map-ready-btree-waiters)
  (:trials (:normal 256))
  ;; Model a queue after an arbitrary subset of eight callers withdrew.
  ;; For each survivor check all its predecessors independently.
  (let* ((state (make-btree-relation-lock-state
                 :reader-count (if (= held 1) 1 0)
                 :writer-owner (when (= held 2) sb-thread:*current-thread*)))
         (waiters (loop for i below 8 unless (logbitp i removed)
                        collect (make-btree-waiter (logbitp i modes))))
         (expected (loop for waiter in waiters for index from 0
                         when (and (/= held 2)
                                   (if (btree-waiter-writer-p waiter)
                                       (and (zerop held) (zerop index))
                                       (notany #'btree-waiter-writer-p (subseq waiters 0 index))))
                           collect waiter))
         (seen nil))
    (setf (btree-relation-lock-state-waiters state) waiters)
    (map-ready-btree-waiters (lambda (item) (push item seen)) state)
    (and (equal expected (nreverse seen))
         (loop for waiter in waiters
               always (eq (not (null (member waiter expected)))
                          (btree-waiter-ready-p state waiter))))))

(defun btree-admission-test-owners (state)
  "Snapshot both owners and waiters for failures at a bounded barrier."
  (let ((mutex (btree-relation-lock-state-mutex state)))
    (or (sb-thread:with-mutex (mutex :timeout 1)
          (list (btree-relation-lock-state-reader-count state)
                (hash-table-count (btree-relation-lock-state-reader-owners state))
                (btree-relation-lock-state-writer-depth state)
                (btree-relation-lock-state-writer-owner state)
                (btree-relation-lock-state-waiting-writers state)
                (loop for waiter in (btree-relation-lock-state-waiters state)
                      collect (if (btree-waiter-writer-p waiter) :write :read))))
        (error "B-tree state mutex held by ~S" (sb-thread:mutex-owner mutex)))))

(defun btree-admission-test-worker (locks state mode entered release)
  (sb-thread:make-thread
   (lambda ()
     (let ((*btree-relation-locks* locks)
           (node (btree-relation-lock-state-node state)))
       (flet ((hold ()
                (sb-thread:signal-semaphore entered)
                (unless (sb-thread:wait-on-semaphore release :timeout 15)
                  (error "No release for ~S in ~S" mode (btree-admission-test-owners state)))
                :done))
         (handler-case
             (catch 'leave-btree-wait
               (ecase mode
                 (:write (call-with-btree-relation-write-lock node #'hold))
                 (:read (call-with-btree-relation-read-lock node #'hold))
                 (:stop (call-with-btree-relation-write-lock
                         node #'hold :stop-requested-p
                         (lambda () (not (btree-relation-lock-state-writer-owner state)))))))
           (error (condition) condition)))))
   :name (format nil "B-tree test ~A" mode)))

(defun call-with-btree-admission-test (modes function &key wait)
  "Queue MODES behind a writer. Each worker keeps its lease until released.
WAIT replaces the bounded poll in tests that need proof of notification."
  (let* ((*btree-relation-locks* (make-hash-table :test #'eql))
         (state (btree-relation-lock 7))
         (original (symbol-function 'btree-relation-condition-wait))
         (workers (make-array (length modes) :initial-element nil))
         (entered (coerce (loop repeat (length modes) collect (sb-thread:make-semaphore)) 'vector))
         (release (coerce (loop repeat (length modes) collect (sb-thread:make-semaphore)) 'vector)))
    (flet ((admit (slot)
             (unless (sb-thread:wait-on-semaphore (aref entered slot) :timeout 5)
               (error "No admission for ~D in ~S" slot (btree-admission-test-owners state))))
           (finish (slot &optional (expected :done))
             (sb-thread:signal-semaphore (aref release slot))
             (let ((result (sb-thread:join-thread (aref workers slot) :timeout 5 :default :timeout)))
               (unless (eq expected result)
                 (error "Expected ~S from ~D, got ~S in ~S"
                        expected slot result (btree-admission-test-owners state))))))
      (unwind-protect
           (progn
             (when wait
               (setf (symbol-function 'btree-relation-condition-wait)
                     (lambda (actual queue)
                       (funcall (if (eq state actual) wait original) actual queue))))
             (with-btree-relation-lock (7)
               (loop for mode in modes for i from 0
                     do (setf (aref workers i)
                              (btree-admission-test-worker *btree-relation-locks* state mode
                                                           (aref entered i) (aref release i)))
                        (unless (sb-ext:wait-for
                                 (= (1+ i) (length (sixth (btree-admission-test-owners state))))
                                 :timeout 5)
                          (error "No registration for ~D in ~S" i (btree-admission-test-owners state)))))
             (funcall function state workers #'admit #'finish)
             (rove:ok (equal '(0 0 0 nil 0 nil) (btree-admission-test-owners state))))
        (when wait (setf (symbol-function 'btree-relation-condition-wait) original))
        (loop for gate across release do (sb-thread:signal-semaphore gate))
        (loop for worker across workers when (and worker (sb-thread:thread-alive-p worker))
              do (sb-thread:join-thread worker :timeout 5 :default nil))))))

(defun btree-test-wait-for-notification (state queue)
  (unless (sb-thread:condition-wait queue (btree-relation-lock-state-mutex state) :timeout 5)
    (error "B-tree waiter missed a notification")))

(rove:deftest btree-admission-defers-interrupts-through-claim
    (let* ((*btree-relation-locks* (make-hash-table :test #'eql))
           (state (btree-relation-lock 7)))
      (flet ((claim (reentrant waited)
               (assert (not waited))
               (let ((stage :partial))
                 (sb-thread:interrupt-thread
                  sb-thread:*current-thread*
                  (lambda () (throw 'during-claim (list reentrant stage))))
                 ;; Even a helper opting into delivery must not split a grant.
                 (sb-sys:with-interrupts (setf stage :complete)))))
        (dolist (writer-p '(nil t))
          (rove:ok (equal '(nil :complete)
                          (catch 'during-claim
                            (call-with-btree-admission state writer-p #'claim))))
          (with-btree-relation-lock (7)
            (rove:ok (equal '(t :complete)
                            (catch 'during-claim
                              (call-with-btree-admission state writer-p #'claim))))))
        (rove:ok (equal '(0 0 0 nil 0 nil) (btree-admission-test-owners state))))))

(rove:deftest btree-admission-serves-leading-readers-together
    (call-with-btree-admission-test
     '(:write :read :read :write :read)
     (lambda (state workers admit finish)
       (funcall admit 0)
       (rove:ok (equal (list 0 0 1 (aref workers 0) 1 '(:read :read :write :read))
                       (btree-admission-test-owners state)))
       (rove:ok (eq :independent (with-btree-relation-lock (8) :independent)))
       (funcall finish 0)
       (funcall admit 1)
       (funcall admit 2)
       (rove:ok (equal '(2 2 0 nil 1 (:write :read)) (btree-admission-test-owners state)))
       (funcall finish 2)
       (rove:ok (equal '(1 1 0 nil 1 (:write :read)) (btree-admission-test-owners state)))
       (funcall finish 1)
       (funcall admit 3)
       (rove:ok (equal (list 0 0 1 (aref workers 3) 0 '(:read))
                       (btree-admission-test-owners state)))
       (funcall finish 3)
       (funcall admit 4)
       (rove:ok (equal '(1 1 0 nil 0 nil) (btree-admission-test-owners state)))
       (funcall finish 4))
     :wait #'btree-test-wait-for-notification))

(rove:deftest btree-admission-interrupted-writer-unblocks-a-second-reader
    (call-with-btree-admission-test
     '(:read :write :read)
     (lambda (state workers admit finish)
       (funcall admit 0)
       (rove:ok (equal '(1 1 0 nil 1 (:write :read)) (btree-admission-test-owners state)))
       (sb-thread:interrupt-thread (aref workers 1) (lambda () (throw 'leave-btree-wait :cancelled)))
       (funcall finish 1 :cancelled)
       ;; No reader has released the tree. Withdrawal alone must wake the tail.
       (funcall admit 2)
       (rove:ok (equal '(2 2 0 nil 0 nil) (btree-admission-test-owners state)))
       (funcall finish 0)
       (funcall finish 2))
     :wait #'btree-test-wait-for-notification))

(rove:deftest btree-admission-stopped-head-passes-its-wakeup
    (call-with-btree-admission-test
     '(:stop :read)
     (lambda (state workers admit finish)
       (declare (ignore workers))
       (funcall finish 0 :stopped)
       (funcall admit 1)
       (rove:ok (equal '(1 1 0 nil 0 nil) (btree-admission-test-owners state)))
       (funcall finish 1))
     :wait #'btree-test-wait-for-notification))

(rove:deftest btree-admission-woken-head-can-unwind-without-the-mutex
    (dolist (modes '((:write :read) (:read :write)))
      (let ((first t))
        (flet ((lose-mutex (state queue)
                 (let ((head (shiftf first nil)))
                   (btree-test-wait-for-notification state queue)
                   (when head
                     ;; Simulate unwinding from a condition wait after it
                     ;; released the mutex. The next request still needs a wake.
                     (sb-thread:release-mutex (btree-relation-lock-state-mutex state))
                     (throw 'leave-btree-wait :lost)))))
          (call-with-btree-admission-test
           modes
           (lambda (state workers admit finish)
             (funcall finish 0 :lost)
             (funcall admit 1)
             (rove:ok (equal (if (eq :write (second modes))
                                 (list 0 0 1 (aref workers 1) 0 nil)
                                 '(1 1 0 nil 0 nil))
                             (btree-admission-test-owners state)))
             (funcall finish 1))
           :wait #'lose-mutex)))))
