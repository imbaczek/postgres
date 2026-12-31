;;;; follow-controller-tests.lisp -- Follow worker startup, configuration, and publication fencing tests.

(in-package #:pg-physical-tests)

(deftest configuration-publication-acquisition-handoff-keeps-interrupts-masked
    (let ((tag (gensym "CONFIG-HANDOFF-"))
          (target sb-thread:*current-thread*)
          (mutex pg::*physical-follow-generation-lock*)
          (acquired nil) (masked nil) (body-ran nil) (after-ran nil) (delivery nil))
      (unwind-protect
           (progn
             (sb-int:encapsulate
              'sb-thread:grab-mutex tag
              (lambda (original &rest arguments)
                (multiple-value-prog1 (apply original arguments)
                  (when (and (eq target sb-thread:*current-thread*)
                             (eq mutex (first arguments)) (not acquired)
                             (sb-thread:holding-mutex-p mutex))
                    (setf acquired t masked (not sb-sys:*interrupts-enabled*))
                    (sb-thread:interrupt-thread
                     target
                     (lambda ()
                       (setf delivery (list body-ran after-ran (sb-thread:holding-mutex-p mutex)))
                       (throw 'configuration-grab-handoff :interrupted)))))))
             (ok (equal '(:interrupted t t (t t nil))
                        (list (catch 'configuration-grab-handoff
                                (pg::call-with-physical-follow-generation-publication
                                 (lambda () (setf body-ran t))
                                 (lambda () (setf after-ran t))))
                              acquired masked delivery))))
        (sb-int:unencapsulate 'sb-thread:grab-mutex tag)
        (sb-sys:without-interrupts
          (when (sb-thread:holding-mutex-p mutex) (sb-thread:release-mutex mutex)))))
  )

(deftest configuration-publication-generation-wait-remains-cancellable
    (let ((mutex pg::*physical-follow-generation-lock*)
          (thread nil) (waiting nil) (body-ran nil) (cleanup nil) (joined nil))
      (unwind-protect
           (progn
             (sb-thread:with-mutex (mutex)
               (setf thread
                     (sb-thread:make-thread
                      (lambda ()
                        (catch 'cancel-configuration-wait
                          (pg::call-with-physical-follow-generation-publication
                           (lambda () (setf body-ran t))
                           (lambda ()
                             (setf cleanup
                                   (list (not sb-sys:*interrupts-enabled*)
                                         (sb-thread:holding-mutex-p mutex)))))))
                      :name "configuration generation waiter"))
               (loop repeat 1000
                     when (eq mutex (sb-thread::thread-waiting-for thread))
                       do (setf waiting t) (return)
                     do (sleep 0.001))
               (sb-thread:interrupt-thread
                thread (lambda () (throw 'cancel-configuration-wait :cancelled)))
               (setf joined (sb-thread:join-thread thread :timeout 2 :default :pending)))
             (ok waiting)
             (ok (eq :cancelled joined))
             (ok (not body-ran))
             (ok (equal '(t nil) cleanup)))
        (when thread (sb-thread:join-thread thread :timeout 2 :default :cleanup-timeout)))))

(deftest configuration-publication-generation-wait-respects-outer-mask
    ;; As in FAIL-RELOAD-SERVICE, defer cancellation through the peer wakeup.
    (let ((mutex pg::*physical-follow-generation-lock*)
          (thread nil) (waiting nil) (trace nil) (delivery nil) (joined nil))
      (unwind-protect
           (progn
             (sb-thread:with-mutex (mutex)
               (setf thread
                     (sb-thread:make-thread
                      (lambda ()
                        (catch 'cancel-masked-publication
                          (sb-sys:without-interrupts
                            (pg::call-with-physical-follow-generation-publication
                             (lambda () (push :published trace))
                             (lambda () (push :released trace)))
                            (push :woke-peer trace))))
                      :name "masked generation waiter"))
               (loop repeat 1000
                     when (eq mutex (sb-thread::thread-waiting-for thread))
                       do (setf waiting t) (return)
                     do (sleep 0.001))
               (sb-thread:interrupt-thread
                thread (lambda ()
                         (setf delivery (list trace (sb-thread:holding-mutex-p mutex)))
                         (throw 'cancel-masked-publication :cancelled))))
             (setf joined (sb-thread:join-thread thread :timeout 2 :default :pending))
             (ok waiting)
             (ok (eq joined :cancelled))
             (ok (equal delivery '((:woke-peer :released :published) nil))))
        (when thread (sb-thread:join-thread thread :timeout 2 :default :cleanup-timeout)))))

(deftest configuration-publication-follow-wait-defers-interruption-through-wake
    (let ((thread nil) (waiting nil) (body-ran nil) (after-ran nil)
                       (delivery nil) (pending nil) (joined nil))
      (unwind-protect
           (progn
             (sb-thread:with-mutex (pg::*physical-follow-lock*)
               (setf thread
                     (sb-thread:make-thread
                      (lambda ()
                        (catch 'cancel-configuration-publication
                          (pg::call-with-physical-follow-generation-publication
                           (lambda ()
                             (sb-thread:with-mutex (pg::*physical-follow-lock*)
                               (setf body-ran t)))
                           (lambda ()
                             (setf after-ran
                                   (and (not sb-sys:*interrupts-enabled*)
                                        (not (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*))
                                        (not (sb-thread:holding-mutex-p pg::*physical-follow-lock*))))))))
                      :name "configuration follow waiter"))
               (loop repeat 1000
                     when (eq pg::*physical-follow-lock* (sb-thread::thread-waiting-for thread))
                       do (setf waiting t) (return)
                     do (sleep 0.001))
               (sb-thread:interrupt-thread
                thread
                (lambda ()
                  (setf delivery
                        (list body-ran after-ran
                              (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*)
                              (sb-thread:holding-mutex-p pg::*physical-follow-lock*)))
                  (throw 'cancel-configuration-publication :cancelled)))
               (setf pending (eq :pending (sb-thread:join-thread thread :timeout 0.05 :default :pending))))
             (setf joined (sb-thread:join-thread thread :timeout 2 :default :pending))
             (ok waiting)
             (ok pending)
             (ok (eq :cancelled joined))
             (ok (equal '(t t nil nil) delivery)))
        (when thread (sb-thread:join-thread thread :timeout 2 :default :cleanup-timeout)))))

(deftest configuration-publication-preserves-values-and-rejects-inverted-locks
    (let ((after-count 0))
      (ok (equal '(17 nil 23)
                 (multiple-value-list
                  (pg::call-with-physical-follow-generation-publication
                   (lambda () (values 17 nil 23)) (lambda () (incf after-count))))))
      (ok (null (multiple-value-list
                 (pg::call-with-physical-follow-generation-publication
                  (lambda () (values)) (lambda () (incf after-count))))))
      (ok (eq :body-error
              (catch 'body-error
                (pg::call-with-physical-follow-generation-publication
                 (lambda () (throw 'body-error :body-error))
                 (lambda () (incf after-count))))))
      (ok (= 3 after-count))
      (dolist (mutex (list pg::*physical-follow-generation-lock* pg::*physical-follow-lock*
                           pg::*startup-configuration-lock* pg::*wal-sender-lock* pg::*wal-lock*))
        (dolist (masked '(nil t))
          (let ((called nil))
            (flet ((attempt ()
                     (sb-thread:with-mutex (mutex)
                       (ok (intake-fails-p
                            (lambda ()
                              (pg::call-with-physical-follow-generation-publication
                               (lambda () (setf called t)) (lambda () (setf called t))))))
                       (ok (sb-thread:holding-mutex-p mutex)))))
              (if masked (sb-sys:without-interrupts (attempt)) (attempt)))
            (ok (not called)))))))

(deftest worker-publication-first-mutex-wait-remains-interruptible
    (dolist (generation-p '(nil t))
      (let ((mutex (if generation-p pg::*physical-follow-generation-lock* pg::*physical-follow-lock*))
            (thread nil) (waiting nil) (body-ran nil) (delivery-locks nil) (joined nil))
        (unwind-protect
             (progn
               (sb-thread:with-mutex (mutex)
                 (setf thread
                       (sb-thread:make-thread
                        (lambda ()
                          (catch 'worker-lock-cancel
                            (pg::call-with-physical-follow-worker-publication
                             generation-p (lambda () (setf body-ran t)))))
                        :name "worker publication first lock waiter"))
                 (loop repeat 1000
                       when (eq mutex (sb-thread::thread-waiting-for thread))
                         do (setf waiting t) (return)
                       do (sleep 0.001))
                 (sb-thread:interrupt-thread
                  thread
                  (lambda ()
                    (setf delivery-locks
                          (list (sb-thread:holding-mutex-p pg::*physical-follow-lock*)
                                (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*)))
                    (throw 'worker-lock-cancel :cancelled)))
                 (setf joined (sb-thread:join-thread thread :timeout 2 :default :pending)))
               (ok waiting)
               (ok (eq :cancelled joined))
               (ok (not body-ran))
               (ok (equal '(nil nil) delivery-locks)))
          (when thread
            (sb-thread:join-thread thread :timeout 2 :default :cleanup-timeout))))))

(deftest worker-publication-second-mutex-wait-defers-interruption-through-release
    (let ((thread nil) (waiting nil) (body-ran nil)
                       (delivery-locks nil) (pending nil) (joined nil))
      (unwind-protect
           (progn
             (sb-thread:with-mutex (pg::*physical-follow-lock*)
               (setf thread
                     (sb-thread:make-thread
                      (lambda ()
                        (catch 'worker-lock-cancel
                          (pg::call-with-physical-follow-worker-publication
                           t (lambda () (setf body-ran t)))))
                      :name "worker publication second lock waiter"))
               (loop repeat 1000
                     when (eq pg::*physical-follow-lock* (sb-thread::thread-waiting-for thread))
                       do (setf waiting t) (return)
                     do (sleep 0.001))
               (sb-thread:interrupt-thread
                thread
                (lambda ()
                  (setf delivery-locks
                        (list (sb-thread:holding-mutex-p pg::*physical-follow-lock*)
                              (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*)))
                  (throw 'worker-lock-cancel :cancelled)))
               (setf pending (eq :pending (sb-thread:join-thread thread :timeout 0.05 :default :pending))))
             (setf joined (sb-thread:join-thread thread :timeout 2 :default :pending))
             (ok waiting)
             (ok pending)
             (ok (eq :cancelled joined))
             (ok body-ran)
             (ok (equal '(nil nil) delivery-locks)))
        (when thread
          (sb-thread:join-thread thread :timeout 2 :default :cleanup-timeout)))))

(defun exercise-follow-worker-start (kind fail-p)
  "Pause a task-owned start and report publication, delivery and child completion."
  (let* ((entered (sb-thread:make-semaphore))
         (resume (sb-thread:make-semaphore))
         (event-lock (sb-thread:make-mutex))
         (baseline (sb-thread:list-all-threads))
         (names '(pg::physical-follow-operation-run pg::physical-follow-receiver-loop
                  pg::physical-follow-replay-loop))
         (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
         (point (if (eq kind :operation)
                    (if (eq fail-p :published) :after-controller-worker-publication
                        :after-controller-worker-create)
                    (case fail-p
                      (:created :after-follow-worker-create)
                      ((t) :after-follow-receiver-create)
                      (otherwise :after-follow-runtime-publication))))
         (children nil) (events nil) (caller nil) (result nil)
         (masked nil) (deferred nil) (interrupt-published nil) (final-owner nil)
         (delivery-locks nil)
         (joined nil))
    (labels ((record-child (object)
               (sb-thread:with-mutex (event-lock)
                 (push (list sb-thread:*current-thread* object) events))
               :ran)
             (stop-owned-thread (thread)
               (when (and thread (sb-thread:thread-alive-p thread))
                 (sb-thread:interrupt-thread thread
                                             (lambda () (sb-thread:return-from-thread :test-cleanup))))
               (when thread
                 (ignore-errors (sb-thread:join-thread thread :timeout 2 :default :cleanup-timeout)))))
      (unwind-protect
           (progn
             (dolist (name names) (setf (symbol-function name) #'record-child))
             (setf caller
                   (sb-thread:make-thread
                    (lambda ()
                      (setf result
                            (catch 'worker-start-interrupt
                              (handler-case
                                  (let ((pg::*physical-follow-operation* nil)
                                        (pg::*physical-follow-runtime* nil)
                                        (pg::*physical-follow-desired* nil)
                                        (pg::*physical-follow-manual-reservation* nil)
                                        (pg::*physical-follow-controller-blocked-p* nil)
                                        (pg::*physical-follow-controller-stopping-p* nil)
                                        (pg::*live-operation-depth* 0)
                                        (pg::*physical-follow-test-hook*
                                          (lambda (at)
                                            (when (eq at point)
                                              (setf masked (not sb-sys:*interrupts-enabled*)
                                                    children
                                                    (remove-if-not
                                                     (lambda (thread)
                                                       (and (not (member thread baseline))
                                                            (member (sb-thread:thread-name thread)
                                                                    '("native follow transition"
                                                                      "native physical WAL receiver"
                                                                      "native physical WAL replay")
                                                                    :test #'string=)))
                                                     (sb-thread:list-all-threads)))
                                              (sb-thread:signal-semaphore entered)
                                              (sb-thread:wait-on-semaphore resume)
                                              (when fail-p (error "worker start cut"))))))
                                    (unwind-protect
                                         (if (eq kind :operation)
                                             (pg::physical-follow-start-operation "127.0.0.1" 5432 "start")
                                             (sb-thread:with-mutex (pg::*physical-follow-command-lock*)
                                               (pg::physical-follow-launch-workers
                                                '(1 "127.0.0.1" 5432 "start") t)))
                                      (setf final-owner
                                            (if (eq kind :operation) pg::*physical-follow-operation*
                                                pg::*physical-follow-runtime*)))
                                    :completed)
                                (error (condition) (list :error (princ-to-string condition)))))))
                    :name "follow start test caller"))
             (unless (sb-thread:wait-on-semaphore entered :timeout 5)
               (error "worker start did not reach the test point"))
             (unless fail-p
               (sb-thread:interrupt-thread
                caller
                (lambda ()
                  (setf delivery-locks (list (sb-thread:holding-mutex-p pg::*physical-follow-lock*)
                                             (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*))
                        interrupt-published
                        (not (null (if (eq kind :operation) pg::*physical-follow-operation*
                                       pg::*physical-follow-runtime*))))
                  (throw 'worker-start-interrupt :interrupted)))
               (setf deferred (eq :pending (sb-thread:join-thread caller :timeout 0.05 :default :pending))))
             (sb-thread:signal-semaphore resume)
             (sb-thread:join-thread caller :timeout 3 :default :caller-timeout)
             (setf joined
                   (loop for child in children
                         collect (not (eq :child-timeout (sb-thread:join-thread child :timeout 1 :default :child-timeout)))))
             (list :result result :masked masked :deferred deferred :published interrupt-published
                   :owner final-owner :children (length children) :runs (length events)
                   :joined joined :delivery-locks delivery-locks))
        (sb-thread:signal-semaphore resume)
        (stop-owned-thread caller)
        (dolist (child children) (stop-owned-thread child))
        (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry)))))))

(deftest follow-worker-start-defers-interruption-until-owners-and-gates-are-published
    (dolist (kind '(:operation :runtime))
      (let ((report (exercise-follow-worker-start kind nil)))
        (ok (getf report :masked))
        (ok (getf report :deferred))
        (ok (getf report :published))
        (ok (equal '(nil nil) (getf report :delivery-locks)))
        (ok (eq :interrupted (getf report :result)))
        (ok (getf report :owner))
        (ok (= (if (eq kind :operation) 1 2) (getf report :children)))
        (ok (= (getf report :children) (getf report :runs)))
        (ok (every #'identity (getf report :joined))))))

(deftest failed-follow-worker-start-releases-created-children-without-running-them
    (dolist (kind '(:operation :runtime))
      (dolist (cut (if (eq kind :runtime) '(t :created :published) '(t :published)))
        (let ((report (exercise-follow-worker-start kind cut)))
          (ok (eq :error (first (getf report :result))))
          (ok (null (getf report :owner)))
          (ok (= (if (and (eq kind :runtime) (member cut '(:created :published))) 2 1)
                 (getf report :children)))
          (ok (zerop (getf report :runs)))
          (ok (every #'identity (getf report :joined)))))))

(deftest manual-history-publication-joins-an-inflight-controller-before-store-work
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root store))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((operation (pg::make-physical-follow-operation))
              (pg::*physical-follow-operation* operation)
              (pg::*physical-follow-controller-blocked-p* nil)
              (pg::*physical-follow-controller-stopping-p* nil)
              (select (symbol-function 'pg::physical-store-select-history))
              (peer nil) (observed nil))
         (unwind-protect
              (progn
                (setf peer (sb-thread:make-thread
                            (lambda ()
                              (loop until (pg::physical-follow-operation-cancelled-p operation)
                                    do (sleep 0.001)))
                            :name "history selection old controller")
                      (pg::physical-follow-operation-thread operation) peer
                      (symbol-function 'pg::physical-store-select-history)
                      (lambda (&rest args)
                        (setf observed
                              (list (pg::physical-follow-operation-cancelled-p operation)
                                    (not (sb-thread:thread-alive-p peer))
                                    pg::*physical-follow-controller-blocked-p*))
                        (apply select args)))
                (ok (= 2 (pg::physical-recovery-select-history
                          2 (store-history-text 1 216) (store-history-eor 216 2 1))))
                (ok (equal '(t t t) observed))
                (ok (not pg::*physical-recovery-failed-p*)))
           (setf (pg::physical-follow-operation-cancelled-p operation) t)
           (when peer (sb-thread:join-thread peer :timeout 2 :default :cleanup-timeout))
           (setf (symbol-function 'pg::physical-store-select-history) select))))))

(deftest manual-history-publication-fences-source-change-before-notification
    (dolist (unwind-p '(nil t))
      (call-with-promotion-fixture
       (lambda (root store)
         (declare (ignore root))
         (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
         (let* ((pg::*sync-replication-state* (pg::make-sync-replication-state :source-id :source-a))
                (pg::*wal-sender-registry* (make-hash-table :test #'eq))
                (pg::*backend* nil)
                (owner (pg::make-backend :pid 913 :replication-mode :physical))
                (names '(pg::physical-store-select-history pg::physical-recovery-write-control
                         pg::terminate-backend))
                (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
                (events nil))
           (flet ((record (phase)
                    (push (list phase (not sb-sys:*interrupts-enabled*)
                                (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*))
                          events)))
             (unwind-protect
                  (progn
                    (pg::wal-sender-register owner :source-a)
                    (setf (symbol-function 'pg::physical-store-select-history)
                          (lambda (&rest args)
                            (record :select)
                            (apply (cdr (assoc 'pg::physical-store-select-history saved)) args))
                          (symbol-function 'pg::physical-recovery-write-control)
                          (lambda (&rest args)
                            (record :control)
                            (apply (cdr (assoc 'pg::physical-recovery-write-control saved)) args))
                          (symbol-function 'pg::terminate-backend)
                          (lambda (backend)
                            (record :notify)
                            (unless (eq backend owner) (error "wrong retired owner"))
                            (when unwind-p (throw 'history-retired :retired))))
                    (let ((result
                            (catch 'history-retired
                              (pg::physical-recovery-select-history
                               2 (store-history-text 1 216) (store-history-eor 216 2 1)))))
                      (ok (eql (if unwind-p :retired 2) result)))
                    (ok (equal '((:select t t) (:control t t) (:notify t nil))
                               (reverse events)))
                    (ok (= 2 (pg::physical-store-selected-timeline store)))
                    (ok (zerop (hash-table-count pg::*wal-sender-registry*)))
                    (ok (not (eq :source-a (pg::sync-replication-state-source-id
                                            pg::*sync-replication-state*))))
                    (ok (not pg::*physical-recovery-failed-p*)))
               (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry))))))))))

(deftest recovery-join-fences-only-when-a-live-transition-owner-times-out
    (let* ((pg::*physical-recovery-failed-p* nil)
           (finish (sb-thread:make-semaphore))
           (worker (sb-thread:make-thread (lambda () (sb-thread:wait-on-semaphore finish)))))
      (unwind-protect
           (progn
             (ok (intake-fails-p (lambda () (pg::join-recovery-worker worker "receiver" :timeout 0.005))))
             (ok (not pg::*physical-recovery-failed-p*))
             (ok (intake-fails-p (lambda ()
                                   (pg::join-recovery-worker worker "configured follow"
                                                             :timeout 0.005 :fence-on-timeout-p t))))
             (ok pg::*physical-recovery-failed-p*))
        (sb-thread:signal-semaphore finish)
        (sb-thread:join-thread worker))
      (let ((pg::*physical-recovery-failed-p* nil))
        (pg::join-recovery-worker worker "configured follow" :fence-on-timeout-p t)
        (ok (not pg::*physical-recovery-failed-p*))
        (ok (intake-fails-p (lambda () (pg::join-recovery-worker sb-thread:*current-thread* "self")))))))

(defun call-with-controller-publication-test-locks (function)
  "Supply component-test ownership and hold the command and reload mutexes."
  (let ((pg::*live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
        (pg::*backend* nil))
    (sb-thread:with-mutex (pg::*physical-follow-command-lock*)
      (sb-thread:with-mutex (pg::*reload-run-lock*)
        (funcall function)))))

(deftest controller-publication-rejects-lock-inversion
    (let ((pg::*physical-receive-store* (pg::%make-physical-store)))
      (call-with-controller-publication-test-locks
       (lambda ()
         (dolist (lock (list pg::*physical-follow-generation-lock* pg::*physical-follow-lock*
                             pg::*startup-configuration-lock* pg::*wal-sender-lock* pg::*wal-lock*
                             (pg::physical-store-mutex pg::*physical-receive-store*)))
           (let ((entered nil))
             (sb-thread:with-mutex (lock)
               (ok (intake-fails-p
                    (lambda ()
                      (pg::with-physical-follow-controller-publication (obsolete)
                        (setf entered t)))))
               (ok (sb-thread:holding-mutex-p lock)))
             (ok (not entered))))))))

(deftest controller-intent-and-active-publication-use-one-fenced-commit-boundary
    (let* ((pg::*sync-replication-state* (pg::make-sync-replication-state :source-id :source-a))
           (pg::*wal-sender-registry* (make-hash-table :test #'eq))
           (save (symbol-function 'pg::physical-follow-save-config))
           (terminate (symbol-function 'pg::terminate-backend))
           (owner (pg::make-backend :pid 912 :replication-mode :physical))
           (operation nil) (events nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-follow-save-config)
                   (lambda (config)
                     (let* ((state (pg::physical-follow-controller-state config))
                            (phase (getf (fifth config) :phase))
                            (stage (if (getf state :preparing) :intent phase)))
                       (when stage
                         (push (list stage (not sb-sys:*interrupts-enabled*)
                                     (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*))
                               events)))
                     (funcall save config))
                   (symbol-function 'pg::terminate-backend)
                   (lambda (backend)
                     (push (list :notify (not sb-sys:*interrupts-enabled*)
                                 (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*)
                                 (and operation
                                      (getf (pg::physical-follow-operation-context operation) :committed))
                                 (eq backend owner))
                           events)))
             (call-with-controller-intent
              (lambda (root store current view entry snapshot)
                (declare (ignore root store snapshot))
                (pg::wal-sender-register owner :source-a)
                (let ((anchor (copy-list (getf entry :request))))
                  (setf (getf anchor :history-text) (getf view :history-text)
                        (getf anchor :eor-octets)
                        (coerce (store-history-eor (getf view :fork) 2 1) 'list))
                  (let ((active (pg::physical-follow-operation-publish current view entry anchor)))
                    (ok (eq :active (getf (fifth active) :phase)))
                    (ok (getf (pg::physical-follow-operation-context current) :committed))
                    (ok (equal active (pg::physical-follow-read-config))))))
              :before-intent (lambda (current) (setf operation current)))
             (ok (equal '((:intent t t) (:pending t t) (:active t t) (:notify t nil t t))
                        (reverse events)))
             (ok (zerop (hash-table-count pg::*wal-sender-registry*))))
        (setf (symbol-function 'pg::physical-follow-save-config) save
              (symbol-function 'pg::terminate-backend) terminate))))

(deftest controller-publication-fence-wait-remains-interruptible
    (let ((lock pg::*physical-follow-generation-lock*)
          (thread nil) (entered nil) (result nil) (waiting nil))
      (sb-thread:grab-mutex lock)
      (unwind-protect
           (progn
             (setf thread
                   (sb-thread:make-thread
                    (lambda ()
                      (setf result
                            (catch 'cancel-publication-wait
                              (call-with-controller-publication-test-locks
                               (lambda ()
                                 (pg::with-physical-follow-controller-publication (obsolete)
                                   (setf entered t))))
                              :unexpected-success)))))
             (loop with deadline = (+ (get-internal-real-time)
                                      (* 3 internal-time-units-per-second))
                   until (or (setf waiting (eq lock (sb-thread::thread-waiting-for thread)))
                             (not (sb-thread:thread-alive-p thread))
                             (> (get-internal-real-time) deadline))
                   do (sleep 0.001))
             (ok waiting)
             (sb-thread:interrupt-thread
              thread (lambda () (throw 'cancel-publication-wait :cancelled)))
             (ok (not (eq :blocked (sb-thread:join-thread thread :timeout 3 :default :blocked))))
             (ok (eq :cancelled result))
             (ok (not entered)))
        (when (sb-thread:holding-mutex-p lock) (sb-thread:release-mutex lock))
        (when thread (sb-thread:join-thread thread)))))

(deftest controller-publication-finishes-markers-and-notifications-before-interruption
    (let* ((owner (pg::make-backend :pid 911))
           (owners (list owner))
           (ready (sb-thread:make-semaphore))
           (resume (sb-thread:make-semaphore))
           (terminate (symbol-function 'pg::terminate-backend))
           (thread nil) (committed nil) (notified nil) (observed nil) (result nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::terminate-backend)
                   (lambda (backend)
                     (setf notified
                           (and (eq backend owner) committed
                                (not sb-sys:*interrupts-enabled*)
                                (not (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*))
                                (not (sb-thread:holding-mutex-p pg::*wal-sender-lock*))))))
             (setf thread
                   (sb-thread:make-thread
                    (lambda ()
                      (setf result
                            (catch 'cancel-controller-publication
                              (call-with-controller-publication-test-locks
                               (lambda ()
                                 (pg::with-physical-follow-controller-publication (obsolete)
                                   (setf obsolete owners)
                                   (sb-thread:signal-semaphore ready)
                                   (unless (sb-thread:wait-on-semaphore resume :timeout 3)
                                     (error "publication barrier expired"))
                                   (setf committed t))))
                              :unexpected-success)))))
             (ok (sb-thread:wait-on-semaphore ready :timeout 3))
             (sb-thread:interrupt-thread
              thread (lambda ()
                       (setf observed (list committed notified))
                       (throw 'cancel-controller-publication :cancelled)))
             (ok (eq :pending (sb-thread:join-thread thread :timeout 0.05 :default :pending)))
             (sb-thread:signal-semaphore resume)
             (ok (not (eq :blocked (sb-thread:join-thread thread :timeout 3 :default :blocked))))
             (ok (eq :cancelled result))
             (ok (equal '(t t) observed))
             (ok committed)
             (ok notified))
        (sb-thread:signal-semaphore resume)
        (when thread (sb-thread:join-thread thread))
        (setf (symbol-function 'pg::terminate-backend) terminate))))

(deftest controller-publication-masks-effects-and-notifies-after-fence-release
    (let* ((owner (pg::make-backend :pid 909))
           (owners (list owner))
           (terminate (symbol-function 'pg::terminate-backend))
           (events nil) (committed nil) (result nil)
           (pg::*live-operation-quiescence-owner-thread* sb-thread:*current-thread*))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::terminate-backend)
                   (lambda (backend)
                     (push (list :notify (not sb-sys:*interrupts-enabled*)
                                 (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*)
                                 committed (eq owner backend)) events)))
             (sb-thread:with-mutex (pg::*physical-follow-command-lock*)
               (sb-thread:with-mutex (pg::*reload-run-lock*)
                 (setf result
                       (multiple-value-list
                        (pg::with-physical-follow-controller-publication (obsolete)
                          (push (list :body (not sb-sys:*interrupts-enabled*)
                                      (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*))
                                events)
                          (setf obsolete owners committed t)
                          (values :active :extra))))))
             (ok (equal '(:active :extra) result))
             (ok (equal '((:body t t) (:notify t nil t t)) (reverse events)))
             (ok (not (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*))))
        (setf (symbol-function 'pg::terminate-backend) terminate))))

(deftest controller-publication-discharges-notifications-on-nonlocal-exit
    (let* ((owner (pg::make-backend :pid 910))
           (owners (list owner))
           (terminate (symbol-function 'pg::terminate-backend))
           (notified nil)
           (pg::*live-operation-quiescence-owner-thread* sb-thread:*current-thread*))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::terminate-backend)
                   (lambda (backend)
                     (setf notified
                           (and (eq backend owner)
                                (not sb-sys:*interrupts-enabled*)
                                (not (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*))))))
             (sb-thread:with-mutex (pg::*physical-follow-command-lock*)
               (sb-thread:with-mutex (pg::*reload-run-lock*)
                 (ok (eq :escaped
                         (catch 'publication-exit
                           (pg::with-physical-follow-controller-publication (obsolete)
                             (setf obsolete owners)
                             (throw 'publication-exit :escaped)))))))
             (ok notified)
             (ok (not (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*))))
        (setf (symbol-function 'pg::terminate-backend) terminate))))
