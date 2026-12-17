;;;; snapshot-tests.lisp -- migrated unit regressions; run with pg-unit-tests.
(in-package #:pg)

(rove:deftest test-toast-visibility-is-parent-driven
    (rove:ok (heap-toast-tuple-visible-p 42 0) "uncommitted chunk remains accessible to its parent")
  (rove:ok (heap-toast-tuple-visible-p 42 +heap-xmin-committed+) "committed chunk is accessible")
  (rove:ok (heap-toast-tuple-visible-p +frozen-xid+
                                       (logior +heap-xmin-committed+ +heap-xmin-invalid+))
           "frozen marker is not an invalid insertion")
  (rove:ok (not (heap-toast-tuple-visible-p 42 +heap-xmin-invalid+))
           "invalid insertion is excluded")
  (rove:ok (not (heap-toast-tuple-visible-p +invalid-xid+ 0))
           "invalid transaction ID is excluded"))

(rove:deftest test-make-snapshot-rejects-unowned-registration
    (let ((*next-xid* 7303)
          (*active-xids* '())
          (*active-snapshots* 0)
          (*active-snapshot-set* (make-hash-table :test #'eq)))
      (rove:ok (handler-case
                   (progn (make-snapshot 1 :register t) nil)
                 (error () t))
               "make-snapshot rejects a truthy non-token registration")
      (rove:ok (and (zerop *active-snapshots*)
                    (null (oldest-active-snapshot-xmin)))
               "rejected snapshot registration publishes no horizon")))

(rove:deftest test-register-active-snapshot-requires-token
    (let ((*active-snapshots* 0)
          (*active-snapshot-set* (make-hash-table :test #'eq))
          (snapshot (make-snapshot-struct :xmin 7 :xmax 8 :xip '() :curcid 1)))
      (rove:ok (handler-case
                   (progn (register-active-snapshot snapshot nil) nil)
                 (error () t))
               "register-active-snapshot rejects an unowned registration")
      (rove:ok (and (zerop *active-snapshots*)
                    (null (oldest-active-snapshot-xmin)))
               "rejected active snapshot registration changes no horizon")))

(rove:deftest test-snapshot-registration-cannot-be-reused-while-active
    (let ((*active-snapshots* 0)
          (*active-snapshot-set* (make-hash-table :test #'eq))
          (registration (make-snapshot-registration))
          (first (make-snapshot-struct :xmin 7 :xmax 8 :xip '() :curcid 1))
          (second (make-snapshot-struct :xmin 3 :xmax 8 :xip '() :curcid 1))
          (reuse-rejected nil))
      (sb-thread:with-mutex (*xid-lock*)
        (register-active-snapshot first registration)
        (setf reuse-rejected
              (handler-case
                  (progn (register-active-snapshot second registration) nil)
                (error () t))))
      (rove:ok reuse-rejected
               "an active snapshot registration token cannot be reused")
      (rove:ok (and (= *active-snapshots* 1)
                    (= (oldest-active-snapshot-xmin) 7)
                    (eq (snapshot-registration-snapshot registration) first))
               "rejected token reuse preserves the original snapshot horizon")
      (release-snapshot-registration registration)
      (rove:ok (and (zerop *active-snapshots*)
                    (null (oldest-active-snapshot-xmin))
                    (not (gethash second *active-snapshot-set*)))
               "releasing the original token clears its only snapshot registration")))

(rove:deftest statement-snapshot-wraparound-with-existing-owner
    (let ((*wal-ready* nil)
          (*physical-recovery-state* nil)
          (*active-snapshot-set* (make-hash-table :test #'eq))
          (*active-snapshots* 0)
          (*next-xid* (+ +xid-cycle+ +first-normal-xid+))
          (*xid-wrap-pending* t)
          (*xid-wrap-failure* nil)
          (*statement-snapshot-override* nil))
      (dolist (real-p '(nil t))
        (let* ((*backend* (make-backend :state :in-progress :command-id 7
                                        :xid (when real-p (1- *next-xid*))
                                        :virtual-reader-xid (unless real-p -1)))
               (*active-xids* (when real-p (list (backend-xid *backend*))))
               (token (make-snapshot-registration))
               (owner *backend*)
               (prepare (symbol-function 'prepare-xid-wraparound-for-statement))
               (checks 0))
          (flet ((start (advance expected-checks)
                   (setf checks 0)
                   (unwind-protect
                        (progn
                          (setf (symbol-function 'prepare-xid-wraparound-for-statement)
                                (lambda (backend)
                                  (when (eq backend owner) (incf checks))
                                  (funcall prepare backend)))
                          (statement-start token advance))
                     (setf (symbol-function 'prepare-xid-wraparound-for-statement) prepare)
                     (rove:ok (= expected-checks checks)))))
            ;; The coordinator is waiting for this transaction to drain.
            (unwind-protect
                 (let ((snapshot (sb-ext:with-timeout 5 (start nil 0))))
                   (rove:ok (eq snapshot (snapshot-registration-snapshot token)))
                   (rove:ok (= (snapshot-xmax snapshot) *next-xid*))
                   (rove:ok (= 7 (snapshot-curcid snapshot)))
                   (rove:ok (= 1 *active-snapshots*)))
              (release-snapshot-registration token))
            (let ((*xid-wrap-failure* t))
              (flet ((check-failure (advance expected-checks)
                       (unwind-protect
                            (progn
                              (rove:ok (handler-case (progn (start advance expected-checks) nil)
                                         (pg-error (condition)
                                           (and (fatal-error-p condition)
                                                (string= "XX001" (pg-error-sqlstate condition))))))
                              (rove:ok (not (snapshot-registration-active-p token)))
                              (rove:ok (= 7 (backend-command-id *backend*))))
                         (release-snapshot-registration token))))
                (check-failure nil 0)
                (check-failure t 1)
                (let ((*statement-snapshot-override* (backend-snapshot *backend*)))
                  (check-failure nil 1))
                (setf (backend-isolation-level *backend*) :repeatable-read)
                (check-failure nil 1)
                (setf (backend-isolation-level *backend*) :read-committed
                      (backend-xid *backend*) nil
                      (backend-virtual-reader-xid *backend*) nil)
                (check-failure nil 1)))
            (rove:ok (zerop *active-snapshots*)))))))

(rove:deftest snapshot-drain-notifies-only-requested-transitions
    (let* ((*active-snapshots* 0)
           (*active-snapshot-set* (make-hash-table :test #'eq))
           (*snapshot-drain-requested-p* nil)
           (*snapshot-cv* (sb-thread:make-waitqueue))
           (*snapshot-cv-mutex* (sb-thread:make-mutex))
           (queue *snapshot-cv*)
           (mutex *snapshot-cv-mutex*)
           (ready (sb-thread:make-semaphore))
           (first (make-snapshot-registration))
           (second (make-snapshot-registration)))
      (flet ((register (token)
               (sb-thread:with-mutex (*xid-lock*)
                 (register-active-snapshot (make-snapshot-struct :xmin 1 :xmax 2) token)))
             (waiter ()
               ;; A timeout is a failure here. Production's bounded retry
               ;; would conceal a missing notification.
               (sb-thread:with-mutex (mutex)
                 (sb-thread:signal-semaphore ready)
                 (sb-thread:condition-wait queue mutex :timeout 5))))
        (register first)
        (sb-thread:with-mutex (mutex)
          ;; An unconditional broadcast would recursively acquire MUTEX.
          (release-snapshot-registration first)
          (rove:ok (not (request-snapshot-drain-notification))))
        (register first)
        (register second)
        (let ((workers (loop repeat 2 collect (sb-thread:make-thread #'waiter))))
          (unwind-protect
               (progn
                 (dotimes (i 2)
                   (rove:ok (sb-thread:wait-on-semaphore ready :timeout 5)))
                 (sb-thread:with-mutex (mutex)
                   (rove:ok (request-snapshot-drain-notification))
                   (release-snapshot-registration first)
                   (rove:ok *snapshot-drain-requested-p*))
                 (release-snapshot-registration second)
                 (rove:ok (not *snapshot-drain-requested-p*))
                 (dolist (worker workers)
                   (rove:ok (sb-thread:join-thread worker :timeout 6 :default nil))))
            (sb-thread:with-mutex (mutex)
              (sb-thread:condition-broadcast queue))
            (dolist (worker workers)
              (when (sb-thread:thread-alive-p worker)
                (sb-thread:join-thread worker :timeout 6 :default nil))))))))
