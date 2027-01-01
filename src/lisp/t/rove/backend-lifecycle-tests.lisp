;;;; Isolated backend lifecycle regression.
(in-package #:pg)

(rove:deftest vacuum-clog-cache-keys-terminal-status-by-full-xid
    (let* ((raw-reader (symbol-function 'clog-get))
           (*clog-terminal-status-cache* (make-clog-terminal-status-cache))
           (old-xid 42)
           (new-xid (+ old-xid +xid-cycle+))
           (new-status +clog-in-progress+)
           (reads nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'clog-get)
                   (lambda (xid)
                     (push xid reads)
                     (if (= xid old-xid) +clog-aborted+ new-status)))
             (rove:ok (= (clog-get-for-visibility old-xid) +clog-aborted+))
             (rove:ok (= (clog-get-for-visibility new-xid) +clog-in-progress+))
             (setf new-status +clog-committed+)
             (rove:ok (= (clog-get-for-visibility new-xid) +clog-committed+))
             (rove:ok (= (clog-get-for-visibility old-xid) +clog-aborted+))
             (rove:ok (= (clog-get-for-visibility new-xid) +clog-committed+))
             (rove:ok (equal reads (list new-xid new-xid old-xid))
                      "Both hot statuses are cached, without aliasing equal low XID bits")
             (rove:ok (= (clog-get-for-visibility 43) +clog-committed+))
             (rove:ok (= (clog-get-for-visibility 44) +clog-committed+))
             (rove:ok (= (clog-get-for-visibility new-xid) +clog-committed+))
             (rove:ok (equal reads (list 44 43 new-xid new-xid old-xid))
                      "The hashed pair survives eviction from the hot pairs")
             (rove:ok (= (clog-get-for-visibility old-xid) +clog-aborted+))
             (rove:ok (eql (first reads) old-xid)
                      "A collision does not reuse a status from a different epoch"))
        (setf (symbol-function 'clog-get) raw-reader))))

(rove:deftest xid-abort-status-recheck-after-release
    (let ((status-reader (symbol-function 'clog-get-for-visibility))
          (active-reader (symbol-function 'xid-active-p)))
      (unwind-protect
           (loop for (statuses active expected)
                   in (list (list (list +clog-aborted+) nil t)
                            (list (list +clog-committed+) nil nil)
                            (list (list +clog-in-progress+) t nil)
                            (list (list +clog-in-progress+ +clog-committed+) nil nil)
                            (list (list +clog-in-progress+ +clog-aborted+) nil t)
                            (list (list +clog-in-progress+ +clog-in-progress+) nil t)
                            (list (list +clog-in-progress+ 3) nil nil))
                 do (setf (symbol-function 'xid-active-p) (constantly active)
                          (symbol-function 'clog-get-for-visibility)
                          (lambda (xid)
                            (declare (ignore xid))
                            (assert statuses)
                            (pop statuses)))
                    (rove:ok (eql (xid-aborted-p 100) expected))
                    (rove:ok (null statuses)))
        (setf (symbol-function 'clog-get-for-visibility) status-reader
              (symbol-function 'xid-active-p) active-reader))))

(rove:deftest vacuum-removes-aborted-inserts-across-horizon
    (let ((status-reader (symbol-function 'clog-get-for-visibility))
          (active-reader (symbol-function 'xid-active-p)))
      (unwind-protect
           (progn
             (setf (symbol-function 'clog-get-for-visibility)
                   (lambda (xid)
                     (case xid
                       ((102 105) +clog-aborted+)
                       ((103 104) +clog-in-progress+)
                       (otherwise +clog-committed+)))
                   (symbol-function 'xid-active-p)
                   (lambda (xid) (member xid '(103 105))))
             (rove:ok (tuple-prunable-p 102 0 100) "aborted insert newer than horizon")
             (rove:ok (not (tuple-prunable-p 103 0 100)) "active insert is protected")
             (rove:ok (tuple-prunable-p 104 0 100) "crash-left insert is removable")
             (rove:ok (not (tuple-prunable-p 105 0 100)) "abort published before XID release")
             (rove:ok (not (tuple-prunable-p 98 100 100)) "delete at horizon is protected")
             (rove:ok (tuple-prunable-p 98 99 100) "older committed delete is removable"))
        (setf (symbol-function 'clog-get-for-visibility) status-reader
              (symbol-function 'xid-active-p) active-reader))))

(rove:deftest test-unregister-backend-clears-query-state
    (let ((backend (make-backend)))
      (begin-backend-query-execution backend)
      (setf (backend-cancel-pending backend) t)
      (unregister-backend backend)
      (rove:ok (and (not (backend-executing backend))
                    (not (backend-cancel-pending backend)))
               "backend teardown clears query state even if query cleanup was interrupted")))

(rove:deftest deferred-cancel-follows-one-query-generation
    (dolist (start (list 0 most-positive-fixnum))
      (let* ((*backend-registry* (make-hash-table :test #'eql))
             (*live-operation-pending-cancel-requests* nil)
             (backend (make-backend :pid 101 :cancel-key 202 :query-generation start))
             (packet (concatenate '(vector (unsigned-byte 8))
                                  (u32-to-bytes +cancel-request-code+)
                                  (u32-to-bytes 101) (u32-to-bytes 202))))
        (setf (gethash 101 *backend-registry*) backend)
        (flet ((queue ()
                 (sb-thread:with-mutex (*live-operation-lock*)
                   (let ((target (capture-live-operation-cancel-target packet)))
                     (when target (push target *live-operation-pending-cancel-requests*))
                     target)))
               (deliver ()
                 (sb-thread:with-mutex (*live-operation-lock*)
                   (apply-pending-live-operation-cancel-requests))))
          (rove:ok (null (queue)))
          (begin-backend-query-execution backend)
          (rove:ok (queue))
          (end-backend-query-execution backend)
          (deliver)
          (rove:ok (not (backend-cancel-pending backend)))
          (begin-backend-query-execution backend)
          (rove:ok (queue))
          (end-backend-query-execution backend)
          (begin-backend-query-execution backend)
          (deliver)
          (rove:ok (not (backend-cancel-pending backend)))
          (rove:ok (queue))
          (deliver)
          (rove:ok (backend-cancel-pending backend))
          (end-backend-query-execution backend)))))

(cl-spec:defgenerator query-owner-close-arguments ()
  (list (make-query-execution-owner)))

(cl-spec:defspec-function close-query-execution-owner
  "Closing an owner retires its reload claim and is safe to repeat."
  (:args (owner (type query-execution-owner)))
  (:args-generator query-owner-close-arguments)
  (:returns (member t))
  (:post
   (and (query-execution-owner-closed-p owner)
        (not (member owner (query-execution-owner-reload-state) :test #'eq))
        (close-query-execution-owner owner))))

(cl-spec:defproperty query-owner-contexts-remain-isolated
    ((left (range integer -1000 1000)) (right (range integer -1000 1000)))
  (:about call-with-query-execution-owner query-execution-owner-binding)
  (:trials (:normal 50))
  (let ((a (make-query-execution-owner))
        (b (make-query-execution-owner))
        (*query-parameter-values* #(9999)))
    (unwind-protect
         (progn
           (setf (query-execution-owner-binding a '*query-parameter-values*) (vector left)
                 (query-execution-owner-binding b '*query-parameter-values*) (vector right))
           (call-with-query-execution-owner
            a (lambda ()
                (when (hash-table-p *subquery-result-cache*)
                  (error "unused subquery cache was allocated"))
                (setf (gethash :saved (query-subquery-cache)) left)
                (incf (aref *query-parameter-values* 0))))
           (call-with-query-execution-owner
            b (lambda ()
                (unless (null (gethash :saved (query-subquery-cache)))
                  (error "another portal's cache became visible"))
                (setf (gethash :saved (query-subquery-cache)) right)))
           (and (= 9999 (aref *query-parameter-values* 0))
                (call-with-query-execution-owner
                 a (lambda ()
                     (and (= (gethash :saved *subquery-result-cache*) left)
                          (= (aref *query-parameter-values* 0) (1+ left)))))
                (call-with-query-execution-owner
                 b (lambda () (= (aref *query-parameter-values* 0) right)))))
      (close-query-execution-owner a)
      (close-query-execution-owner b))))

(rove:deftest query-owner-generated-lifecycle
    (let* ((data (cl-spec:result-data
                  (cl-spec:check-function 'close-query-execution-owner :trials 50 :seed 42)))
           (passed (eq :passed (getf data :status))))
      (rove:ok passed (if passed "query owner close Function Spec passed"
                          (format nil "~s" data))))
  (unit-check-property 'query-owner-contexts-remain-isolated))

(rove:deftest query-owner-slice-retains-retry-cleanup
    (let ((owner (make-query-execution-owner))
          (attempts 0))
      (unwind-protect
           (progn
             (rove:ok
              (equal '(1 2)
                     (multiple-value-list
                      (with-query-execution-owner (owner)
                        (let ((token (list :private)))
                          (setf *query-parameter-values* token)
                          (query-execution-owner-add-cleanup
                           owner (lambda ()
                                   (unless (eq token *query-parameter-values*)
                                     (error "lost portal binding"))
                                   (when (= 1 (incf attempts))
                                     (error "retry cleanup"))))
                          (with-query-execution-owner (owner)
                            (values 1 2)))))))
             (multiple-value-bind (closed failures) (close-query-execution-owner owner)
               (rove:ok (not closed))
               (rove:ok (= 1 (length failures)))
               (rove:ok (= 1 attempts)))
             (rove:ok (close-query-execution-owner owner))
             (rove:ok (= 2 attempts)))
        (close-query-execution-owner owner))))

(cl-spec:defproperty iterator-registry-survives-arbitrary-close-order
    ((size (range integer 1 80)) (stride (range integer 1 97)))
  (:about make-sql-iterator close-sql-iterator)
  (:trials (:normal 50))
  (let* ((*sql-open-iterators* (make-sql-iterator-registry))
         (registry *sql-open-iterators*)
         (released 0)
         (live (loop repeat size collect
                                 (make-sql-iterator #'values nil (lambda () (incf released)))))
         (snapshot (open-sql-iterators registry)))
    (loop for victim = (and live (nth (mod stride (length live)) live))
          while live
          do (let ((*sql-open-iterators* (make-sql-iterator-registry)))
               (close-sql-iterator victim)
               (close-sql-iterator victim)
               (assert (zerop (sql-iterator-registry-count *sql-open-iterators*))))
             (setf live (delete victim live))
             (assert (= (length live) (sql-iterator-registry-count registry)))
             (assert (null (set-exclusive-or live (open-sql-iterators registry)))))
    (and (= size released (length snapshot))
         (notany #'sql-iterator-next-function snapshot)
         (every #'null (sql-iterator-registry-items registry)))))

(rove:deftest iterator-registry-closes-across-nested-queries
    (unit-check-property 'iterator-registry-survives-arbitrary-close-order)
  (let* ((*sql-open-iterators* (make-sql-iterator-registry))
         (released 0)
         (child (make-sql-iterator #'values))
         (parent nil)
         (pulls 0))
    (setf parent
          (make-sql-iterator
           (lambda () (incf pulls))
           (lambda ()
             (close-sql-iterator child)
             (sql-iterator-next-after-poll parent)
             (close-sql-iterator parent)
             (error "close failed"))
           (lambda () (incf released))))
    (let ((*sql-open-iterators* (make-sql-iterator-registry)))
      (rove:ok (handler-case (close-sql-iterator parent) (simple-error () t)))
      (close-sql-iterator parent))
    (rove:ok (= 1 released))
    (rove:ok (zerop pulls))
    (rove:ok (null (sql-iterator-next-function child)))
    (rove:ok (null (open-sql-iterators *sql-open-iterators*)))))

(rove:deftest query-owner-retains-distinct-snapshot
    (let ((*active-snapshot-set* (make-hash-table :test #'eq))
          (*active-snapshots* 0)
          (owner (make-query-execution-owner))
          (saved nil))
      (unwind-protect
           (progn
             (with-statement-snapshot
                 (source (lambda (registration)
                           (make-snapshot 17 :register registration)))
               (setf saved (query-execution-owner-pin-snapshot owner source))
               (rove:ok (not (eq source saved)))
               (rove:ok (= 2 *active-snapshots*))
               (rove:ok (= 17 (snapshot-curcid saved))))
             (rove:ok (= 1 *active-snapshots*))
             (rove:ok (gethash saved *active-snapshot-set*))
             (call-with-query-execution-owner
              owner (lambda ()
                      (rove:ok (eq *current-snapshot* saved))
                      (rove:ok
                       (member (query-execution-owner-snapshot-registration owner)
                               *statement-snapshot-registrations*))))
             (close-query-execution-owner owner)
             (rove:ok (zerop *active-snapshots*))
             (rove:ok (zerop (hash-table-count *active-snapshot-set*))))
        (close-query-execution-owner owner))))

(rove:deftest query-owner-reload-waits-with-admission-open
    (let* ((owner (make-query-execution-owner))
           (waiting (sb-thread:make-semaphore :count 0))
           (finished (sb-thread:make-semaphore :count 0))
           (ran nil)
           (worker
             (sb-thread:make-thread
              (lambda ()
                (let ((*query-execution-owner-reload-wait-hook*
                        (lambda (owners)
                          (when (member owner owners)
                            (sb-thread:signal-semaphore waiting)))))
                  (unwind-protect
                       (call-with-live-operation-reload (lambda () (setf ran t)))
                    (sb-thread:signal-semaphore finished))))
              :name "query owner reload test")))
      (unwind-protect
           (progn
             (rove:ok (sb-thread:wait-on-semaphore waiting :timeout 5))
             (rove:ok (not ran))
             (rove:ok
              (call-with-live-operation-lock (lambda () *live-operation-admission-open*)))
             (with-live-operation (rove:ok (not ran)))
             (close-query-execution-owner owner)
             (rove:ok (sb-thread:wait-on-semaphore finished :timeout 5))
             (sb-thread:join-thread worker :timeout 5)
             (rove:ok ran))
        (close-query-execution-owner owner)
        (sb-thread:join-thread worker :timeout 5))))

(rove:deftest reload-waits-only-for-captured-executable-owners
    ;; Run an observer between census and wait. The cancellation checkpoint
    ;; reports whether reload would sleep without relying on thread timing.
    (flet ((wait-state (owners)
             (catch 'wait-state
               (wait-for-query-execution-owners owners (lambda () (throw 'wait-state :waiting)))
               :retry)))
      (let* ((*query-execution-owners* (make-hash-table :test #'eq))
             (first (make-query-execution-owner))
             (second (make-query-execution-owner))
             (later nil))
        (unwind-protect
             (let ((owners (query-execution-owner-reload-state t)))
               (close-query-execution-owner (make-query-execution-owner))
               (rove:ok (eq :waiting (wait-state owners)))
               (setf later (make-query-execution-owner))
               (close-query-execution-owner first)
               (rove:ok (eq :waiting (wait-state owners)))
               (mark-query-execution-owner-data-only second)
               (rove:ok (eq :retry (wait-state owners)))
               (rove:ok (eq :waiting (wait-state (query-execution-owner-reload-state t)))))
          (when later (close-query-execution-owner later))
          (close-query-execution-owner second)
          (close-query-execution-owner first)))))

(rove:deftest query-owner-reload-notifies-all-requested-waiters
    (let* ((*query-execution-owners* (make-hash-table :test #'eq))
           (*query-owner-wakeup-requested-p* nil)
           (*query-execution-owner-lock* (sb-thread:make-mutex))
           (*query-execution-owner-cv* (sb-thread:make-waitqueue))
           (lock *query-execution-owner-lock*)
           (queue *query-execution-owner-cv*)
           (ready (sb-thread:make-semaphore))
           (owner (make-query-execution-owner))
           (workers nil))
      (flet ((waiter ()
               (sb-thread:with-mutex (lock)
                 (sb-thread:signal-semaphore ready)
                 (sb-thread:condition-wait queue lock :timeout 5))))
        (unwind-protect
             (progn
               ;; Closing with no request must not touch the wait queue.
               (let ((*query-execution-owner-cv* nil))
                 (close-query-execution-owner (make-query-execution-owner)))
               (dotimes (i 2)
                 (push (sb-thread:make-thread #'waiter) workers)
                 (rove:ok (sb-thread:wait-on-semaphore ready :timeout 5)))
               ;; A cancelled reload must leave any shared wakeup request intact.
               (catch 'cancel
                 (wait-for-query-execution-owners (list owner) (lambda () (throw 'cancel nil))))
               (rove:ok *query-owner-wakeup-requested-p*)
               (mark-query-execution-owner-data-only owner)
               (rove:ok (not *query-owner-wakeup-requested-p*))
               (dolist (worker workers)
                 (rove:ok (sb-thread:join-thread worker :timeout 6 :default nil))))
          (sb-thread:with-mutex (lock)
            (sb-thread:condition-broadcast queue))
          (dolist (worker workers)
            (when (sb-thread:thread-alive-p worker)
              (sb-thread:join-thread worker :timeout 6 :default nil)))
          (close-query-execution-owner owner)))))

(rove:deftest query-owner-self-reload-queues-without-waiting
    (let ((owner (make-query-execution-owner)) (*reload-requests* 0) (ran nil))
      (unwind-protect
           (progn
             (rove:ok
              (handler-case
                  (progn
                    (call-with-live-operation-reload (lambda () (setf ran t)))
                    nil)
                (error () t)))
             (rove:ok (not ran))
             (rove:ok (eq :queued (reload)))
             (rove:ok (reload-request-p +reload-request-code+))
             (rove:ok (reload-request-p +reload-request-configuration+)))
        (close-query-execution-owner owner))))

(rove:deftest set-and-set-config-share-local-scope-and-validation
    (let ((*startup-installed-configuration*
            (make-startup-configuration :settings (startup-default-settings (uiop:temporary-directory)))))
      (dolist (case '(("application_name" "probe" "probe")
                      ("TimeZone" "Europe/Warsaw" "Europe/Warsaw")
                      ("search_path" "pg_catalog" "pg_catalog")
                      ("synchronous_commit" "local" "local")
                      ("work_mem" "2048kB" "2MB")
                      ("temp_file_limit" "64kB" "64kB")
                      ("enable_indexonlyscan" "off" "off")
                      ("enable_partition_pruning" "off" "off")
                      ("pg_trgm.similarity_threshold" "0.61" "0.61")))
        (destructuring-bind (name value expected) case
          (dolist (local-p '(t nil))
            (dolist (method '(:set :function))
              (let* ((*backend* (make-backend :startup-user "postgres" :explicit t :state :in-progress))
                     (initial (sql-setting-value name)))
                (rove:ng (equal initial expected))
                (if (eq method :set)
                    (exec-set (make-broadcast-stream) (list :name name :value value :local-p local-p))
                    (rove:ok (equal expected (set-config-value name value (or local-p +null+)))))
                (rove:ok (equal expected (sql-setting-value name)))
                (session-finish-transaction-settings t)
                (rove:ok (equal (if local-p initial expected) (sql-setting-value name))))))))
      (let* ((*backend* (make-backend))
             (initial (sql-setting-value "work_mem")))
        (flet ((try-local (value)
                 (exec-set (make-broadcast-stream) (list :name "work_mem" :value value :local-p t))))
          (try-local "2MB")
          (rove:ok (equal initial (sql-setting-value "work_mem")))
          (rove:ok (signals-sqlstate-p "22023" (try-local "invalid")))
          (rove:ok (null (backend-settings-transaction-start *backend*)))))))

(cl-spec:defproperty transaction-settings-first-write
    ((explicit (member nil t)) (commit (member nil t))
                               (local-first (member nil t)) (local-last (member nil t)))
  (:about command-begin begin-query-transaction session-remember-settings
          session-finish-transaction-settings)
  (:trials (:normal 64))
  (let ((*backend* (make-backend)) (*catalog* (make-catalog)))
    (session-set-application-name "initial")
    (if explicit
        (command-begin (make-broadcast-stream) nil)
        (begin-query-transaction :read-only nil))
    (let ((deferred (null (backend-settings-transaction-start *backend*))))
      (session-set-application-name "first" local-first)
      (let ((saved (backend-settings-transaction-start *backend*)))
        (session-set-application-name "last" local-last)
        (let ((same (eq saved (backend-settings-transaction-start *backend*))))
          (finish-backend-transaction *backend* commit)
          (unless commit (restore-session-settings nil))
          (and deferred same saved
               (equal "initial" (gethash "application_name" saved))
               (null (backend-settings-transaction-start *backend*))
               (equal (cond ((not commit) "initial")
                            ((not local-last) "last")
                            (local-first "initial")
                            (t "first"))
                      (backend-application-name *backend*))))))))

(rove:deftest implicit-packet-error-restores-custom-setting
    (flet ((check-rollback (failure expected)
             (let* ((*backend* (make-backend))
                    (*catalog* (make-bootstrap-catalog))
                    (sql (concatenate 'string
                                      "SELECT set_config('regression.setting','changed',false); "
                                      failure)))
               (session-set-extra-setting "regression.setting" "initial")
               (rove:ok (equal expected
                               (handler-case
                                   (execute-simple-query-statements (make-broadcast-stream)
                                                                    (parse-statements sql))
                                 (pg-error (e) (pg-error-sqlstate e)))))
               (rove:ok (eq :idle (backend-state *backend*)))
               (rove:ok (null (backend-settings-transaction-start *backend*)))
               (rove:ok (equal "initial" (gethash "regression.setting" (backend-settings *backend*)))))))
      (check-rollback "SELECT 1 / 0" "22012")
      (check-rollback "SET TIME ZONE 'Invalid/Timezone'" "22023")))

(rove:deftest transaction-settings-undo-is-deferred
    (unit-check-property 'transaction-settings-first-write :seed 7342)
  (let ((*backend* (make-backend)) (*catalog* (make-catalog)))
    (begin-query-transaction :read-only t)
    (setf (backend-application-name *backend*) "stale")
    (let ((effective (session-effective-application-name)))
      (finish-backend-transaction *backend* t)
      (rove:ok (equal effective (backend-application-name *backend*))))))

(rove:deftest extended-portal-captures-its-own-bindings
    (let* ((*query-parameter-values* #(:outer))
           (*datum-origin-capture* t)
           (portal (make-extended-portal :statement (make-extended-statement :types #(:int4))
                                         :values #(42) :result-columns '(:column) :result-formats '(1))))
      (dolist (suppress '(nil t))
        (let ((owner (make-extended-portal-execution-owner portal :suppress-datum-origins suppress)))
          (unwind-protect
               (call-with-query-execution-owner
                owner (lambda ()
                        (rove:ok (equalp #(:int4) *query-parameter-types*))
                        (rove:ok (equalp #(42) *query-parameter-values*))
                        (rove:ok (equal '(1) *select-result-formats*))
                        (rove:ok (equal '(:column) *select-expected-result-columns*))
                        (rove:ok *select-suppress-description*)
                        (rove:ok (eq (not suppress) *datum-origin-capture*))))
            (close-query-execution-owner owner)))
        (rove:ok (equalp #(:outer) *query-parameter-values*))
        (rove:ok *datum-origin-capture*))))

(rove:deftest query-owner-resumes-bindings-after-unwind
    (let* ((*query-parameter-values* :outer)
           (owner (make-query-execution-owner
                   :bindings (list (cons '*query-parameter-values* :saved)))))
      (unwind-protect
           (progn
             (rove:ok
              (equal (multiple-value-list
                      (call-with-query-execution-owner
                       owner (lambda ()
                               (values *query-parameter-values*
                                       (setf *query-parameter-values* :updated)))))
                     '(:saved :updated)))
             (rove:ok (eq *query-parameter-values* :outer))
             (rove:ok
              (eq (catch 'exit-pull
                    (call-with-query-execution-owner
                     owner (lambda ()
                             (let ((previous *query-parameter-values*))
                               (setf *query-parameter-values* :unwound)
                               (throw 'exit-pull previous)))))
                  :updated))
             (rove:ok (eq *query-parameter-values* :outer))
             (rove:ok
              (eq (call-with-query-execution-owner
                   owner (lambda () *query-parameter-values*))
                  :unwound)))
        (close-query-execution-owner owner))))

(rove:deftest query-owner-data-only-retains-live-bindings
    (let ((owner (make-query-execution-owner))
          (closed nil))
      (unwind-protect
           (progn
             (mark-query-execution-owner-data-only owner)
             ;; A materialized cursor can stay open while reload changes capture order.
             (let* ((bindings (query-execution-owner-bindings owner))
                    (names (reverse (svref bindings 0)))
                    (values (reverse (subseq bindings 1))))
               (setf (query-execution-owner-bindings owner)
                     (concatenate 'simple-vector (list names) values)))
             (setf (query-execution-owner-binding owner '*select-result-formats*) :binary)
             (call-with-query-execution-owner
              owner (lambda ()
                      (rove:ok (eq :binary *select-result-formats*))
                      (setf *select-result-formats* :text)
                      (query-execution-owner-add-cleanup
                       owner (lambda () (setf closed *select-result-formats*)))))
             (rove:ok (eq :text (query-execution-owner-binding owner '*select-result-formats*))))
        (close-query-execution-owner owner))
      (rove:ok (eq :text closed))))

(rove:deftest query-owner-close-inside-callback-does-not-save-state
    (let* ((*session-query-owner-scratch* (list nil))
           (owner (make-query-execution-owner))
           (bindings (query-execution-owner-bindings owner))
           (index (query-owner-binding-index bindings '*subquery-result-cache*))
           (original-cache (svref bindings index))
           (closed 0))
      (unwind-protect
           (progn
             (call-with-query-execution-owner
              owner (lambda ()
                      (make-sql-iterator (lambda () (values nil nil))
                                         (lambda () (incf closed)))
                      (close-query-execution-owner owner)
                      (setf *subquery-result-cache* (make-hash-table :test #'eq))))
             (rove:ok (= closed 1))
             (rove:ok (query-execution-owner-closed-p owner))
             (rove:ok (null (query-execution-owner-bindings owner)))
             (rove:ok (eq (svref bindings index) original-cache))
             (rove:ok (close-query-execution-owner owner)))
        (close-query-execution-owner owner))))

(rove:deftest query-owner-reuses-only-retired-bindings
    (let* ((*session-query-owner-scratch* (list (vector :old-layout)))
           (*query-parameter-values* (vector 41))
           (first (make-query-execution-owner :defer-temp-p t))
           (bindings (query-owner-binding-vector first))
           (second nil)
           (third nil))
      (unwind-protect
           (progn
             (rove:ok (eq *query-parameter-values*
                          (query-execution-owner-binding first '*query-parameter-values*)))
             (rove:ok (close-query-execution-owner first))
             (rove:ok (eq bindings (car *session-query-owner-scratch*)))
             (rove:ok (every #'null bindings))
             (let ((*query-parameter-values* (vector 42)))
               (setf second (make-query-execution-owner))
               (rove:ok (eq bindings (query-owner-binding-vector second)))
               (rove:ok (eq *query-parameter-values*
                            (query-execution-owner-binding second '*query-parameter-values*))))
             (setf third (make-query-execution-owner))
             (rove:ng (eq bindings (query-owner-binding-vector third)))
             (rove:ok (eq *query-parameter-values*
                          (query-execution-owner-binding third '*query-parameter-values*)))
             (close-query-execution-owner third)
             (rove:ok (equalp #(42) (query-execution-owner-binding second '*query-parameter-values*))))
        (dolist (owner (list first second third))
          (when owner (close-query-execution-owner owner))))))

(rove:deftest query-owner-failed-closer-retains-snapshot-and-census
    (let ((*session-query-owner-scratch* (list nil))
          (*active-snapshot-set* (make-hash-table :test #'eq))
          (*active-snapshots* 0)
          (owner (make-query-execution-owner))
          (calls 0))
      (unwind-protect
           (progn
             (query-execution-owner-acquire-snapshot
              owner (lambda (registration) (make-snapshot 9 :register registration)))
             (query-execution-owner-add-cleanup
              owner
              (lambda ()
                ;; A closer may inspect the census: no registry mutex is held.
                (query-execution-owner-reload-state)
                (when (= (incf calls) 1) (error "retry this closer"))))
             (rove:ok (not (close-query-execution-owner owner)))
             (rove:ok (null (car *session-query-owner-scratch*)))
             (rove:ok (= 1 *active-snapshots*))
             (rove:ok (member owner (query-execution-owner-reload-state)))
             (rove:ok (close-query-execution-owner owner))
             (rove:ok (car *session-query-owner-scratch*))
             (rove:ok (zerop *active-snapshots*))
             (rove:ok (= 2 calls))
             (rove:ok (close-query-execution-owner owner))
             (rove:ok (= 2 calls)))
        (close-query-execution-owner owner))))

(rove:deftest query-owner-retries-interrupted-snapshot-release
    (let* ((*active-snapshot-set* (make-hash-table :test #'eq))
           (*active-snapshots* 0)
           (owner (make-query-execution-owner))
           (token (query-execution-owner-snapshot-registration owner))
           (seen nil))
      (unwind-protect
           (progn
             (query-execution-owner-acquire-snapshot
              owner (lambda (registration) (make-snapshot 9 :register registration)))
             (let ((*wal-test-after-snapshot-release-mark-hook*
                     (lambda (registration)
                       (push registration seen)
                       (unless (cdr seen) (error 'sb-ext:timeout)))))
               (multiple-value-bind (closed failures) (close-query-execution-owner owner)
                 (rove:ok (not closed))
                 (rove:ok (= 1 (length failures)))
                 (rove:ok (typep (first failures) 'sb-ext:timeout)))
               (rove:ok (snapshot-registration-releasing-p token))
               ;; Run the saved retry alone so the normal final release cannot mask a lost token.
               (let ((retries (query-execution-owner-cleanup-functions owner)))
                 (rove:ok (= 1 (length retries)))
                 (funcall (first retries)))
               (rove:ok (equal seen (list token token)))
               (rove:ok (not (snapshot-registration-releasing-p token)))
               (rove:ok (close-query-execution-owner owner))
               (rove:ok (zerop *active-snapshots*))))
        (close-query-execution-owner owner))))

(rove:deftest query-owner-fatal-closer-propagates-after-stabilization
    (let ((owner (make-query-execution-owner)) (calls 0) (caught nil))
      (unwind-protect
           (progn
             (query-execution-owner-add-cleanup
              owner
              (lambda ()
                (when (= (incf calls) 1)
                  (ereport-fatal "57P01" "injected backend termination"))))
             (handler-case (close-query-execution-owner owner)
               (pg-error (condition) (setf caught condition)))
             (rove:ok (and caught (fatal-error-p caught)))
             (rove:ok (eq :cleanup-pending (query-execution-owner-state owner)))
             (rove:ok (member owner (query-execution-owner-reload-state)))
             (rove:ok (close-query-execution-owner owner))
             (rove:ok (= calls 2)))
        (close-query-execution-owner owner))))

(rove:deftest query-owner-backend-close-attempts-all-before-fatal
    (let* ((*active-snapshot-set* (make-hash-table :test #'eq))
           (*active-snapshots* 0)
           (*backend* (make-backend))
           (a (make-query-execution-owner))
           (b (make-query-execution-owner))
           (owners (remove-if-not
                    (lambda (owner) (eq *backend* (query-execution-owner-backend owner)))
                    (query-execution-owner-reload-state)))
           (fatal-calls 0) (other-calls 0) (caught nil))
      (unwind-protect
           (progn
             (dolist (owner owners)
               (query-execution-owner-acquire-snapshot
                owner (lambda (registration) (make-snapshot 13 :register registration))))
             (query-execution-owner-add-cleanup
              (first owners)
              (lambda ()
                (when (= (incf fatal-calls) 1)
                  (ereport-fatal "57P01" "injected first-owner termination"))))
             (query-execution-owner-add-cleanup (second owners) (lambda () (incf other-calls)))
             (handler-case (close-query-execution-owners-for-backend *backend*)
               (pg-error (condition) (setf caught condition)))
             (rove:ok (and caught (fatal-error-p caught)))
             (rove:ok (and (query-execution-owner-closed-p a)
                           (query-execution-owner-closed-p b)))
             (rove:ok (= fatal-calls 2))
             (rove:ok (= other-calls 1))
             (rove:ok (zerop *active-snapshots*)))
        (close-query-execution-owner a)
        (close-query-execution-owner b))))

(rove:deftest query-owner-count-follows-retention-retry-and-terminal-cleanup
    (let* ((*query-execution-owners* (make-hash-table :test #'eq))
           (*backend* (make-backend))
           (peer (make-backend))
           (held (make-query-execution-owner))
           (retry (make-query-execution-owner))
           (other (make-query-execution-owner :backend peer))
           (attempts 0))
      (unwind-protect
           (progn
             (mark-query-execution-owner-data-only held)
             (query-execution-owner-add-cleanup
              retry (lambda () (when (< (incf attempts) 3) (error "retry cleanup"))))
             (rove:ok (equal (list retry)
                             (close-query-execution-owners-for-backend *backend* (list held))))
             (rove:ok (= 2 (backend-query-owner-count *backend*)))
             (rove:ok (null (close-query-execution-owners-for-backend *backend* (list held))))
             (rove:ok (and (query-execution-owner-closed-p retry)
                           (not (query-execution-owner-closed-p held))))
             (close-query-execution-owner retry)
             (rove:ok (= 1 (backend-query-owner-count *backend*)))
             (retire-query-execution-owners-for-backend *backend*)
             (rove:ok (zerop (backend-query-owner-count *backend*)))
             (rove:ok (null (close-query-execution-owners-for-backend *backend*)))
             (rove:ok (and (= 1 (backend-query-owner-count peer))
                           (equal (list other) (query-execution-owner-reload-state)))))
        (retire-query-execution-owners-for-backend *backend*)
        (retire-query-execution-owners-for-backend peer))))

(rove:deftest query-owner-partial-snapshot-acquisition-is-discoverable
    (let* ((*active-snapshot-set* (make-hash-table :test #'eq))
           (*active-snapshots* 0)
           (*backend* (make-backend))
           (owner (make-query-execution-owner)))
      (unwind-protect
           (progn
             (rove:ok
              (handler-case
                  (progn
                    (query-execution-owner-acquire-snapshot
                     owner
                     (lambda (registration)
                       (make-snapshot 11 :register registration)
                       (error "interrupted after snapshot publication")))
                    nil)
                (error () t)))
             (rove:ok (= 1 *active-snapshots*))
             (rove:ok (null (close-query-execution-owners-for-backend *backend*)))
             (rove:ok (query-execution-owner-closed-p owner))
             (rove:ok (null (query-execution-owner-backend owner)))
             (rove:ok (zerop *active-snapshots*)))
        (close-query-execution-owner owner))))

(rove:deftest savepoint-setting-restore-refreshes-backend-state
    (let* ((*backend* (make-backend :settings (make-hash-table :test #'equal)))
           (settings (backend-settings *backend*)))
      (session-set-application-name "outer")
      (session-assign-descriptor-setting "temp_file_limit" "64kB")
      (setf (gethash '(:source "synchronous_commit") settings) nil)
      (let ((quota (backend-query-temp-quota *backend*))
            (bindings (session-capture-savepoint-settings settings)))
        (session-set-application-name "inner" t)
        (session-set-synchronous-commit "off" t)
        (session-assign-descriptor-setting "temp_file_limit" "0" t)
        (rove:ok (zerop (query-temp-quota-limit quota)))
        (rove:ok (equal "inner" (backend-application-name *backend*)))
        (session-restore-savepoint-settings *backend* bindings)
        (rove:ok (= 65536 (query-temp-quota-limit quota)))
        (rove:ok (equal "outer" (backend-application-name *backend*)))
        (rove:ok (equal '(nil t)
                        (multiple-value-list (gethash '(:source "synchronous_commit") settings))))
        (rove:ok (not (nth-value 1 (gethash "synchronous_commit" settings))))
        (rove:ok (not (nth-value 1 (gethash '(:local "temp_file_limit") settings)))))))

(rove:deftest session-reports-follow-settings-restoration
    (let* ((*backend* (make-backend))
           (stream (make-broadcast-stream))
           (reported (backend-reported-settings *backend*)))
      (session-report-parameters stream)
      (let ((original (gethash "search_path" reported))
            (bindings (session-capture-savepoint-settings (backend-settings *backend*))))
        (rove:ok (equal original (session-search-path)))
        (set-session-search-path "before_restore")
        (let ((*session-setting-reports-suppressed-p* t))
          (session-report-parameters stream))
        (rove:ok (equal original (gethash "search_path" reported)))
        (session-report-parameters stream)
        (rove:ok (equal "before_restore" (gethash "search_path" reported)))
        (let ((*session-setting-specs-by-name*
                (index-setting-descriptors
                 (list (make-startup-setting-descriptor "datestyle" :user :datestyle "ISO, YMD")))))
          (session-report-parameters stream)
          (rove:ok (equal "ISO, YMD" (gethash "DateStyle" reported))))
        (session-report-parameters stream)
        (rove:ok (equal "ISO, MDY" (gethash "DateStyle" reported)))
        (session-restore-savepoint-settings *backend* bindings)
        (session-report-parameters stream)
        (rove:ok (equal original (gethash "search_path" reported)))
        (session-set-extra-setting "datestyle" "ISO, DMY")
        (session-report-parameters stream)
        (rove:ok (equal "ISO, DMY" (gethash "DateStyle" reported)))
        (session-reset-all-settings)
        (session-report-parameters stream)
        (rove:ok (equal "ISO, MDY" (gethash "DateStyle" reported))))))

(rove:deftest savepoint-settings-capture-first-change-at-each-level
    (let* ((*backend* (make-backend :settings (make-hash-table :test #'equal)))
           (outer (make-backend-savepoint :session-setting-bindings :deferred))
           (middle (make-backend-savepoint :session-setting-bindings :deferred))
           (inner (make-backend-savepoint :session-setting-bindings :deferred)))
      (session-set-application-name "initial")
      (setf (backend-savepoints *backend*) (list middle outer))
      (session-restore-savepoint-settings *backend* :deferred)
      (rove:ok (eq :deferred (backend-savepoint-session-setting-bindings outer)))
      (session-set-application-name "middle" t)
      (rove:ok (eq (backend-savepoint-session-setting-bindings outer)
                   (backend-savepoint-session-setting-bindings middle)))
      (push inner (backend-savepoints *backend*))
      (session-set-application-name "inner")
      (session-restore-savepoint-settings *backend* (backend-savepoint-session-setting-bindings inner))
      (rove:ok (equal "middle" (backend-application-name *backend*)))
      (session-restore-savepoint-settings *backend* (backend-savepoint-session-setting-bindings outer))
      (rove:ok (equal "initial" (backend-application-name *backend*)))))

(rove:deftest backend-temp-quotas-follow-session-lifetime
    (let* ((*query-temp-file-limit-bytes* 512)
           (first (make-backend))
           (second (make-backend))
           (quota (backend-query-temp-quota first))
           (other (backend-query-temp-quota second)))
      (rove:ok (not (eq quota other)))
      (setf (gethash "temp_file_limit" (backend-settings first)) 3)
      (refresh-backend-query-temp-quota first)
      (rove:ok (= 3072 (query-temp-quota-limit quota)))
      (rove:ok (= 512 (query-temp-quota-limit other)))
      (remhash "temp_file_limit" (backend-settings first))
      (rove:ok (eq quota (backend-query-temp-quota first)))
      (rove:ok (= 512 (query-temp-quota-limit quota)))
      (rove:ok (not (eq (backend-query-temp-quota nil) (backend-query-temp-quota nil))))))

(rove:deftest query-owner-quota-includes-ordinary-scopes
    (let* ((*backend* (make-backend))
           (*query-temp-file-limit-bytes* 100000)
           (*query-temp-directory*
             (merge-pathnames
              (format nil "pg-owner-quota-~d-~d/" (sb-posix:getpid) (random 1000000))
              (uiop:temporary-directory)))
           (owner (make-query-execution-owner))
           (quota (backend-query-temp-quota *backend*))
           (used 0))
      (ensure-directories-exist *query-temp-directory*)
      (unwind-protect
           (progn
             (call-with-query-execution-owner
              owner (lambda ()
                      (let ((spool (make-query-row-spool 0)))
                        (query-row-spool-append spool (make-string 128 :initial-element #\x))
                        (query-row-spool-seal spool))))
             (setf used (query-temp-quota-used-bytes quota)
                   *query-temp-file-limit-bytes* (1+ used))
             (rove:ok (plusp used))
             (rove:ok
              (handler-case
                  (with-query-temp-files ()
                                         (rove:ok (eq quota *query-temp-quota*))
                                         (let ((spool (make-query-row-spool 0)))
                                           (query-row-spool-append spool (make-string 128 :initial-element #\y))
                                           (query-row-spool-seal spool))
                                         nil)
                (pg-error (condition) (string= (pg-error-sqlstate condition) "53400"))))
             (rove:ok (= used (query-temp-quota-used-bytes quota)))
             (close-query-execution-owner owner)
             (rove:ok (zerop (query-temp-quota-used-bytes quota))))
        (close-query-execution-owner owner)
        (uiop:delete-directory-tree *query-temp-directory* :validate t :if-does-not-exist :ignore))))

(rove:deftest query-owner-pending-temp-cleanup-retains-shared-charge
    (let* ((*backend* (make-backend))
           (*query-temp-pending-cleanups* nil)
           (*query-temp-directory*
             (merge-pathnames
              (format nil "pg-owner-pending-~d-~d/" (sb-posix:getpid) (random 1000000))
              (uiop:temporary-directory)))
           (*error-output* (make-string-output-stream))
           (owner (make-query-execution-owner))
           (quota (backend-query-temp-quota *backend*))
           (unlink (symbol-function 'unlink-query-temp-file)))
      (ensure-directories-exist *query-temp-directory*)
      (unwind-protect
           (progn
             (call-with-query-execution-owner
              owner (lambda ()
                      (let ((spool (make-query-row-spool 0)))
                        (query-row-spool-append spool "pending charge")
                        (query-row-spool-seal spool))))
             (setf (symbol-function 'unlink-query-temp-file)
                   (lambda (path) (declare (ignore path)) (error "injected unlink failure")))
             (close-query-execution-owner owner)
             (rove:ok (plusp (query-temp-quota-used-bytes quota)))
             (rove:ok (= 1 (getf (query-temp-pending-cleanup-status) :records)))
             (setf (symbol-function 'unlink-query-temp-file) unlink)
             (retry-pending-query-temp-cleanup)
             (rove:ok (zerop (query-temp-quota-used-bytes quota)))
             (rove:ok (zerop (getf (query-temp-pending-cleanup-status) :records))))
        (setf (symbol-function 'unlink-query-temp-file) unlink)
        (close-query-execution-owner owner)
        (retry-pending-query-temp-cleanup)
        (uiop:delete-directory-tree *query-temp-directory* :validate t :if-does-not-exist :ignore))))

(rove:deftest deferred-query-owner-promotes-with-original-directory
    (let* ((directory (uiop:temporary-directory))
           (owner (let ((*query-temp-directory* directory))
                    (make-query-execution-owner :defer-temp-p t))))
      (unwind-protect
           (let ((*query-temp-directory* nil))
             (call-with-query-execution-owner-context
              owner
              (lambda ()
                (rove:ok (null (query-execution-owner-temp-owner owner)))
                (rove:ok (handler-case (with-query-execution-owner (owner) nil)
                           (error (condition)
                             (search "cannot enter the general executor" (princ-to-string condition))))))
              t)
             (with-query-execution-owner (owner)
               (rove:ok (eq directory *query-temp-directory*)))
             (let ((scope (query-execution-owner-temp-owner owner)))
               (rove:ok scope)
               (with-query-execution-owner (owner)
                 (rove:ok (eq scope *query-temp-cleanup-owner*)))
               (rove:ok (close-query-execution-owner owner))
               (rove:ok (eq :resolved (query-temp-cleanup-owner-state scope)))))
        (close-query-execution-owner owner))))

(rove:deftest query-owner-private-directory-is-not-restored-after-close
    (let* ((*query-temp-directory* nil)
           (*query-temp-instance-directory*
             (merge-pathnames
              (format nil "pg-owner-private-~d-~d/" (sb-posix:getpid) (random 1000000))
              (uiop:temporary-directory)))
           (owner (make-query-execution-owner))
           (directory nil)
           (temporary (query-execution-owner-temp-owner owner)))
      (ensure-directories-exist *query-temp-instance-directory*)
      (sb-posix:chmod (namestring *query-temp-instance-directory*) #o700)
      (unwind-protect
           (progn
             (call-with-query-execution-owner
              owner
              (lambda ()
                (let ((spool (make-query-row-spool 0)))
                  (query-row-spool-append spool "private directory")
                  (query-row-spool-seal spool)
                  (setf directory (query-temp-cleanup-owner-directory temporary)))))
             (rove:ok (and directory (probe-file directory)))
             (rove:ok (close-query-execution-owner owner))
             (rove:ok (not (probe-file directory)))
             (rove:ok (eq :resolved (query-temp-cleanup-owner-state temporary)))
             (rove:ok (null (query-temp-cleanup-owner-directory temporary)))
             (rove:ok (not (query-temp-owner-unresolved-p temporary))))
        (close-query-execution-owner owner)
        (uiop:delete-directory-tree *query-temp-instance-directory*
                                    :validate t :if-does-not-exist :ignore))))

(rove:deftest show-all-checks-inherited-settings-visibility
    (let* ((*catalog* (make-catalog))
           (settings (make-hash-table :test #'equal))
           (*startup-installed-configuration* (make-startup-configuration :settings settings))
           (*show-all-setting-descriptions*
             (loop for entry in *show-all-setting-descriptions*
                   when (member (first entry) '("data_directory" "work_mem") :test #'equal)
                     collect entry)))
      (setf (gethash "data_directory" settings) (list :value "/tmp/test-show-all")
            (gethash "pg_monitor" (catalog-roles *catalog*))
            (make-pg-role :name "pg_monitor" :oid 3373))
      (let ((*backend* (make-backend :startup-user "show_all_reader")))
        (rove:ok (equal (mapcar #'first (show-result-rows "all")) '("work_mem"))))
      (let ((*backend* (make-backend :startup-user "pg_monitor")))
        (rove:ok (equal (mapcar #'first (show-result-rows "all"))
                        '("data_directory" "work_mem")))
        (rove:ok (equal (second (first (show-result-rows "all"))) "/tmp/test-show-all")))))

(rove:deftest show-all-omits-uninstalled-startup-defaults
    (let ((*catalog* (make-catalog))
          (*backend* (make-backend :startup-user "postgres"))
          (*pgdata* #p"/tmp/")
          (*physical-recovery-state* nil)
          (*startup-installed-configuration* nil))
      (let ((rows (show-result-rows "all")))
        (rove:ok (equal (second (assoc "work_mem" rows :test #'equal)) "4MB"))
        (rove:ok (null (assoc "effective_wal_level" rows :test #'equal)))
        (rove:ok (null (assoc "synchronous_commit" rows :test #'equal))))
      (setf (gethash "synchronous_commit" (backend-settings *backend*)) "off")
      (rove:ok (equal (second (assoc "synchronous_commit" (show-result-rows "all") :test #'equal))
                      "off"))))

(defun call-with-select-portal-test (function)
  (let* ((*catalog* (make-bootstrap-catalog))
         (*backend* (make-backend :explicit t))
         (*extended-query-state* (extended-query-state-for-backend *backend*))
         (*active-snapshot-set* (make-hash-table :test #'eq))
         (*active-snapshots* 0)
         (*active-xids* nil) (*next-xid* 100)
         (*xid-wrap-failure* nil) (*xid-wrap-pending* nil)
         (*physical-recovery-state* nil) (*wal-ready* nil)
         (prepare (symbol-function 'prepare-xid-wraparound-for-statement))
         (path (merge-pathnames
                (format nil "pg-select-fetch-~d-~d" (sb-posix:getpid) (random 1000000))
                (uiop:temporary-directory))))
    (session-set-synchronous-commit "on")
    (set-backend-state *backend* :in-progress)
    (unwind-protect
         (progn
           (setf (symbol-function 'prepare-xid-wraparound-for-statement)
                 (lambda (backend) (declare (ignore backend))))
           (with-open-file (stream path :direction :io :element-type '(unsigned-byte 8)
                                        :if-exists :supersede :if-does-not-exist :create)
             (funcall function stream)))
      (setf (symbol-function 'prepare-xid-wraparound-for-statement) prepare)
      (forget-extended-query-state *backend*)
      (when (probe-file path) (delete-file path)))))

(defun select-portal-test-frames (stream)
  (finish-output stream)
  (file-position stream 0)
  (loop for (type length payload) = (multiple-value-list (read-message-frame stream))
        while type unless (= type (char-code #\S))
        collect (cons (code-char type) payload)))

(rove:deftest volatile-scalar-evaluator-restores-caller-snapshot
    (call-with-select-portal-test
     (lambda (stream)
       (declare (ignore stream))
       (let* ((*statement-statistics-store* nil)
              (routine (make-pg-routine :language :sql :argument-types '(:int4) :result-type :int4
                                        :volatility :volatile :source "SELECT $1 + 1 OFFSET 0")))
         (rove:ok (functionp (simple-sql-routine-evaluator routine)))
         (with-statement-snapshot (snapshot (lambda (registration) (statement-start registration t)))
           (let ((cid (backend-command-id *backend*))
                 (active *active-snapshots*))
             (rove:ok (= 6 (evaluate-scalar-sql-routine routine '(5) nil)))
             (rove:ok (= (1+ cid) (backend-command-id *backend*)))
             (rove:ok (eq snapshot (backend-snapshot *backend*)))
             (setf (backend-cancel-pending *backend*) t)
             (rove:ok (signals-sqlstate-p "57014" (evaluate-scalar-sql-routine routine '(2147483647) nil)))
             (let ((stable (copy-pg-routine routine)))
               (setf (pg-routine-volatility stable) :stable)
               (rove:ok (functionp (simple-sql-routine-evaluator stable)))
               (setf (backend-cancel-pending *backend*) t)
               (rove:ok (signals-sqlstate-p "57014" (evaluate-scalar-sql-routine stable '(2147483647) nil))))
             (rove:ok (= (+ cid 2) (backend-command-id *backend*)))
             (rove:ok (eq snapshot (backend-snapshot *backend*)))
             (rove:ok (= active *active-snapshots*))))))))

(rove:deftest select-portal-exact-boundary-and-per-fetch-counts
    (call-with-select-portal-test
     (lambda (stream)
       (extended-apply-operation
        stream '(:parse "s" "SELECT $1::text UNION ALL SELECT $1::text UNION ALL SELECT $1::text" (25)) #())
       (rove:ok (= 1 (backend-command-id *backend*)))
       (extended-apply-operation stream '(:bind "p" "s" () ((0 . 1)) ()) (string->bytes "v"))
       (let* ((portal (gethash "p" (extended-query-state-portals *extended-query-state*)))
              (execution (extended-select-execution-for portal))
              (plan (extended-select-execution-plan execution))
              (snapshot (query-execution-owner-snapshot (extended-select-execution-owner execution))))
         (rove:ok (= 1 (snapshot-curcid snapshot)))
         (rove:ok (= 1 *active-snapshots*))
         (extended-apply-operation stream '(:execute "p" 3) #())
         (rove:ok (= 1 (backend-command-id *backend*)))
         (rove:ok (not (extended-select-execution-at-end-p execution)))
         (extended-apply-operation stream '(:sync) #())
         (rove:ok (eq portal (gethash "p" (extended-query-state-portals *extended-query-state*))))
         (extended-apply-operation stream '(:execute "p" -1) #())
         (rove:ok (= 2 (backend-command-id *backend*)))
         (rove:ok (eq plan (extended-select-execution-plan execution)))
         (extended-apply-operation stream '(:execute "p" 0) #())
         (rove:ok (= 3 (backend-command-id *backend*)))
         (extended-apply-operation stream '(:close #\S "s") #())
         (rove:ok (gethash "p" (extended-query-state-portals *extended-query-state*)))
         (extended-apply-operation stream '(:close #\P "p") #())
         (rove:ok (zerop *active-snapshots*)))
       (let ((frames (select-portal-test-frames stream)))
         (rove:ok (equal (mapcar #'car frames) '(#\1 #\2 #\D #\D #\D #\s #\Z #\C #\C #\3 #\3)))
         (rove:ok
          (every (lambda (frame) (equalp (cdr frame) (string->bytes (format nil "SELECT 0~c" (code-char 0)))))
                 (remove-if-not (lambda (frame) (char= (car frame) #\C)) frames)))))))

(rove:deftest select-portal-resume-emits-only-remaining-rows
    (call-with-select-portal-test
     (lambda (stream)
       (extended-apply-operation
        stream '(:parse "s" "SELECT $1::text UNION ALL SELECT $1::text UNION ALL SELECT $1::text" (25)) #())
       (extended-apply-operation stream '(:bind "p" "s" () ((0 . 1)) (1)) (string->bytes "z"))
       (extended-apply-operation stream '(:execute "p" 1) #())
       (extended-apply-operation stream '(:execute "p" 0) #())
       (let ((frames (select-portal-test-frames stream)))
         (rove:ok (equal (mapcar #'car frames) '(#\1 #\2 #\D #\s #\D #\D #\C)))
         (rove:ok (equalp (cdr (car (last frames)))
                          (string->bytes (format nil "SELECT 2~c" (code-char 0)))))))))

(rove:deftest select-portal-reused-bind-follows-simple-command-completion
    (call-with-select-portal-test
     (lambda (stream)
       (extended-apply-operation stream '(:parse "s" "SELECT 1" ()) #())
       (let ((execute (symbol-function 'execute-statement)) (write-cid nil))
         (unwind-protect
              (progn
                (setf (symbol-function 'execute-statement)
                      (lambda (output ast)
                        (declare (ignore output ast))
                        (with-statement-snapshot (snapshot #'statement-start)
                          (setf write-cid (backend-command-id *backend*)))))
                (execute-query-statements stream '((:type :update)) nil))
           (setf (symbol-function 'execute-statement) execute))
         (extended-apply-operation stream '(:bind "p" "s" () () ()) #())
         (let* ((portal (gethash "p" (extended-query-state-portals *extended-query-state*)))
                (owner (extended-select-execution-owner (extended-select-execution-for portal))))
           (rove:ok (< write-cid (snapshot-curcid (query-execution-owner-snapshot owner)))))))))

(rove:deftest select-portal-sync-publishes-used-command-id
    (call-with-select-portal-test
     (lambda (stream)
       (extended-apply-operation stream '(:parse "s" "SELECT 1" ()) #())
       (extended-apply-operation stream '(:bind "old" "s" () () ()) #())
       (let ((insert (symbol-function 'exec-insert))
             (write-cid (backend-command-id *backend*)))
         (unwind-protect
              (progn
                ;; Simulate a zero-row DML executor: ExecutorStart still uses its CID.
                (setf (symbol-function 'exec-insert)
                      (lambda (output ast) (declare (ignore output ast))))
                (let ((*statement-command-start-advance-p* nil))
                  (execute-statement stream '(:type :insert))))
           (setf (symbol-function 'exec-insert) insert))
         (extended-apply-operation stream '(:flush) #())
         (rove:ok (= write-cid (backend-command-id *backend*)))
         (extended-apply-operation stream '(:bind "before" "s" () () ()) #())
         (extended-apply-operation stream '(:sync) #())
         (rove:ok (= (1+ write-cid) (backend-command-id *backend*)))
         (extended-apply-operation stream '(:bind "after" "s" () () ()) #())
         (flet ((portal-cid (name)
                  (let* ((portal (gethash name (extended-query-state-portals *extended-query-state*)))
                         (owner (extended-select-execution-owner (extended-select-execution-for portal))))
                    (snapshot-curcid (query-execution-owner-snapshot owner)))))
           (rove:ok (= write-cid (portal-cid "old") (portal-cid "before")))
           (rove:ok (= (1+ write-cid) (portal-cid "after"))))
         (extended-apply-operation stream '(:sync) #())
         (rove:ok (= (1+ write-cid) (backend-command-id *backend*)))
         ;; Existing Parse/completion advancement consumes an earlier use logically.
         (note-backend-command-id-used)
         (extended-apply-operation stream '(:parse "later" "SELECT 2" ()) #())
         (let ((cid (backend-command-id *backend*)))
           (extended-apply-operation stream '(:sync) #())
           (rove:ok (= cid (backend-command-id *backend*))))
         (note-backend-command-id-used)
         (abort-transaction)
         (rove:ok (not (backend-used-command-id *backend*)))))))

(rove:deftest select-portal-sync-ignores-read-only-and-unexecuted-work
    (call-with-select-portal-test
     (lambda (stream)
       (extended-apply-operation stream '(:parse "s" "SELECT 1 UNION ALL SELECT 2" ()) #())
       (extended-apply-operation stream '(:bind "p" "s" () () ()) #())
       (let ((cid (backend-command-id *backend*)))
         (extended-apply-operation stream '(:sync) #())
         (rove:ok (= cid (backend-command-id *backend*)))
         (extended-apply-operation stream '(:execute "p" 1) #())
         (extended-apply-operation stream '(:sync) #())
         (extended-apply-operation stream '(:sync) #())
         (rove:ok (= cid (backend-command-id *backend*)))))
     ))

(rove:deftest select-portal-missing-name-diagnostic
    (call-with-select-portal-test
     (lambda (stream)
       (dolist (name '("edge_exact" ""))
         (dolist (operation (list (list :execute name 1) (list :describe #\P name)))
           (let ((condition
                   (handler-case (progn (extended-apply-operation stream operation #()) nil)
                     (pg-error (condition) condition))))
             (rove:ok (and condition (string= (pg-error-sqlstate condition) "34000")))
             (rove:ok (and condition
                           (string= (pg-error-message condition)
                                    (format nil "portal \"~a\" does not exist" name))))))))))

(rove:deftest select-portal-abort-keeps-identity-until-rollback
    (call-with-select-portal-test
     (lambda (stream)
       (extended-apply-operation stream '(:parse "s" "SELECT 1" ()) #())
       (extended-apply-operation stream '(:bind "p" "s" () () ()) #())
       (abort-transaction-block)
       (rove:ok (eq :aborted (backend-state *backend*)))
       (rove:ok (zerop *active-snapshots*))
       (dolist (operation '((:execute "p" 1) (:describe #\P "p") (:describe #\S "s")))
         (rove:ok
          (signals-sqlstate-p "25P02" (extended-apply-operation stream operation #()))))
       (abort-transaction)
       (rove:ok (not (gethash "p" (extended-query-state-portals *extended-query-state*)))))))

(rove:deftest select-portal-suspension-retains-deadline-until-sync
    (call-with-select-portal-test
     (lambda (stream)
       (extended-apply-operation stream '(:parse "s" "SELECT 1" ()) #())
       (extended-apply-operation stream '(:bind "p" "s" () () ()) #())
       (let* ((deadline (+ (get-internal-real-time) (* 10 internal-time-units-per-second)))
              (payload (concatenate '(vector (unsigned-byte 8))
                                    (string->bytes (format nil "p~c" (code-char 0)))
                                    (u32-to-bytes 1))))
         (setf (extended-query-state-statement-deadline *extended-query-state*) deadline)
         (handle-extended-query-frame stream (char-code #\E)
                                      (u32-to-bytes (+ 4 (length payload))) payload)
         (rove:ok (= deadline (extended-query-state-statement-deadline *extended-query-state*)))
         (handle-extended-query-frame
          stream (char-code #\S) (u32-to-bytes 4)
          (make-array 0 :element-type '(unsigned-byte 8)))
         (rove:ok (null (extended-query-state-statement-deadline *extended-query-state*)))
         (rove:ok (gethash "p" (extended-query-state-portals *extended-query-state*)))
         (setf (extended-query-state-statement-deadline *extended-query-state*)
               (1- (get-internal-real-time)))
         (handle-extended-query-frame stream (char-code #\E)
                                      (u32-to-bytes (+ 4 (length payload))) payload)
         (rove:ok (eq :aborted (backend-state *backend*)))
         (rove:ok (extended-query-state-ignore-until-sync *extended-query-state*))
         (rove:ok (zerop *active-snapshots*))))))

(rove:deftest extended-concurrent-index-is-a-standalone-utility
    (call-with-select-portal-test
     (lambda (stream)
       (let* ((*catalog* (make-catalog))
              (database (make-database :name "postgres" :oid 1))
              (command "DROP INDEX CONCURRENTLY IF EXISTS absent"))
         (setf (backend-database *backend*) "postgres"
               (gethash "postgres" (catalog-databases *catalog*)) database)
         (flet ((op (operation) (extended-apply-operation stream operation #()))
                (sqlstate (function)
                  (handler-case (progn (funcall function) nil)
                    (pg-error (condition) (pg-error-sqlstate condition)))))
           (op (list :parse "s" command nil))
           (op '(:bind "p" "s" () () ()))
           (rove:ok (equal "25001" (sqlstate (lambda () (op '(:execute "p" 0)))))
                    "a concurrent index utility is forbidden in an explicit block")
           (setf (backend-explicit *backend*) nil)
           (set-backend-state *backend* :idle)
           (op '(:execute "p" 0))
           (rove:ok (eq :idle (backend-state *backend*))
                    "standalone Execute completes without waiting for Sync")
           (rove:ok (equalp (string->bytes (concatenate 'string "DROP INDEX" (string #\Null)))
                            (cdr (assoc #\C (select-portal-test-frames stream))))
                    "Execute sends the command tag before Sync")
           (op '(:sync))
           (op '(:parse "read" "SELECT 1" ()))
           (op '(:bind "unexecuted" "read" () () ()))
           (op '(:bind "standalone" "s" () () ()))
           (op '(:execute "standalone" 0))
           (rove:ok (eq :idle (backend-state *backend*))
                    "Parse and Bind without prior Execute do not create a pipeline transaction")
           (op '(:sync))
           (op '(:bind "r" "read" () () ()))
           (op '(:execute "r" 0))
           (op '(:bind "again" "s" () () ()))
           (rove:ok (equal "25001" (sqlstate (lambda () (op '(:execute "again" 0)))))
                    "a prior query in the same cycle prevents the utility")
           (op '(:sync)))))))

(rove:deftest concurrent-index-utility-rejects-multi-statement-simple-query
    (call-with-select-portal-test
     (lambda (stream)
       (setf (backend-explicit *backend*) nil)
       (set-backend-state *backend* :idle)
       (let ((statements
               (parse-statements "SELECT 1; DROP INDEX CONCURRENTLY IF EXISTS absent")))
         (rove:ok (signals-sqlstate-p "25001" (execute-simple-query-statements stream statements)))
         (rove:ok (eq :idle (backend-state *backend*)))))))

(rove:deftest materialized-routine-record-projection-requires-identity
    (let* ((*datum-origin-capture* nil)
           (*query-plan-instrumentation-p* nil)
           (call '(:set-func "probe" nil :type :record :routine-signature ("probe")
                   :materialize-routine-set-p t :fields (("x" :int4) ("y" :text))))
           (targets '((:expr (:record-field (:col 1 :type :record) 0))
                      (:expr (:record-field (:col 1 :type :record) 1))))
           (source (list :project-set (list call) '(:result) 0)))
      (rove:ok (eq call (materialized-from-call (list :project targets source))))
      (rove:ok (null (materialized-from-call (list :project (cdr targets) source))))
      (rove:ok (null (materialized-from-call (list :project (reverse targets) source))))
      (let ((*datum-origin-capture* t))
        (rove:ok (null (materialized-from-call (list :project targets source)))))))

(rove:deftest procedural-token-cache-borrows-exact-source-tokens
    (let* ((*plpgsql-execute-cache* :pending)
           (sql (copy-seq "SELECT 12"))
           (first (plpgsql-execute-query-tokens sql))
           (second (plpgsql-execute-query-tokens "SELECT $1::bigint")))
      (rove:ok (eq first (plpgsql-execute-query-tokens (copy-seq sql))))
      (rove:ok (eq second (plpgsql-execute-query-tokens "SELECT $1::bigint")))
      (setf (char sql 8) #\9)
      (let ((changed (plpgsql-execute-query-tokens sql)))
        (rove:ok (not (eq first changed)))
        (rove:ok (equalp (parse-statements sql) (parse-statements sql :tokens changed)))
        (rove:ok (null (plpgsql-execute-query-tokens (make-string 4097 :initial-element #\x))))
        (rove:ok (rove:signals (plpgsql-execute-query-tokens "SELECT '") 'pg-error))
        (rove:ok (eq changed (plpgsql-execute-query-tokens sql)))
        (rove:ok (not (eq first (plpgsql-execute-query-tokens "SELECT 12")))))))

(rove:deftest procedural-execute-syntax-cache-owns-templates
    (let* ((*plpgsql-execute-cache* :pending)
           (sql "SELECT 'owned'::text, $1")
           (statements (parse-plpgsql-execute-statements sql t))
           (entry (nth-value 1 (plpgsql-execute-query-tokens sql)))
           (template (plpgsql-execute-cache-entry-return-query-syntax entry))
           (literal (second (second (getf (first (getf (first statements) :targets)) :expr)))))
      (rove:ok (consp template))
      (rove:ok (not (eq template statements)))
      (rove:ok (null (plpgsql-execute-cache-entry-syntax entry)))
      (setf (char literal 0) #\x)
      (let ((next (parse-plpgsql-execute-statements sql t)))
        (rove:ok (equalp next (parse-statements sql :return-query-p t)))
        (rove:ok (not (eq next template))))
      (rove:ok (equalp (parse-plpgsql-execute-statements sql nil)
                       (parse-statements sql :return-query-p nil)))
      (rove:ok (consp (plpgsql-execute-cache-entry-syntax entry)))
      (rove:ok (not (eq template (plpgsql-execute-cache-entry-syntax entry))))
      (let ((*plpgsql-source* sql))
        (rove:ok (equalp (parse-plpgsql-execute-statements sql t)
                         (parse-statements sql :return-query-p t))))
      (rove:ok (eq template (plpgsql-execute-cache-entry-return-query-syntax entry)))
      (let* ((nested "SELECT (SELECT $1)")
             (first (parse-plpgsql-execute-statements nested t))
             (entry (nth-value 1 (plpgsql-execute-query-tokens nested))))
        (rove:ok (eq :uncacheable (plpgsql-execute-cache-entry-return-query-syntax entry)))
        (rove:ok (equalp first (parse-plpgsql-execute-statements nested t))))))

(rove:deftest procedural-call-syntax-cache-shares-templates-across-invocations
    (let* ((*select-plpgsql-execute-cache* :pending)
           (sql "CALL public.p12_example($1, NULL)")
           (statements (let ((*plpgsql-execute-cache* :pending))
                         (parse-plpgsql-execute-statements sql t)))
           (entry (car *select-plpgsql-execute-cache*))
           (template (plpgsql-execute-cache-entry-return-query-syntax entry)))
      (rove:ok (consp template))
      (rove:ok (null (plpgsql-execute-cache-entry-syntax entry)))
      (setf (second (first (getf (first statements) :arguments))) 99)
      (let* ((*plpgsql-execute-cache* :pending)
             (next (parse-plpgsql-execute-statements sql t)))
        (rove:ok (eq entry (car *select-plpgsql-execute-cache*)))
        (rove:ok (equalp next (parse-statements sql :return-query-p t)))
        (rove:ok (not (eq (getf (first next) :name) (getf (first template) :name))))
        (rove:ok (equalp (parse-plpgsql-execute-statements sql nil) (parse-statements sql)))
        (rove:ok (consp (plpgsql-execute-cache-entry-syntax entry)))
        (rove:ok (not (eq template (plpgsql-execute-cache-entry-syntax entry))))
        (parse-plpgsql-execute-statements "CALL public.other($1, NULL)" t)
        (parse-plpgsql-execute-statements "CALL public.third($1, NULL)" t)
        (rove:ok (not (or (eq entry (car *select-plpgsql-execute-cache*))
                          (eq entry (cdr *select-plpgsql-execute-cache*))))))))

(rove:deftest view-ddl-parsing-preserves-query-source
    (destructuring-bind (create replace drop)
        (parse-statements
         "CREATE VIEW public.v (a) AS SELECT 1 /* retained */;
CREATE OR REPLACE VIEW v AS WITH x AS (SELECT 2) SELECT * FROM x;
DROP VIEW IF EXISTS v, w CASCADE")
      (rove:ok (eq :create-view (getf create :type)))
      (rove:ok (equal "public" (sql-relation-name-schema (getf create :name))))
      (rove:ok (equal "v" (sql-relation-name-name (getf create :name))))
      (rove:ok (equal '("a") (getf create :aliases)))
      (rove:ok (equal "SELECT 1 /* retained */" (getf create :source)))
      (rove:ok (eq :select (getf (getf replace :query) :type)))
      (rove:ok (getf replace :replace))
      (rove:ok (equal '(:type :drop-view :names ("v" "w") :if-exists t :cascade t)
                      drop))))

(rove:deftest merge-plan-preserves-arm-scopes-and-returning-action-correlation
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "merge_scope_test"))
           (database (make-database :oid 80 :name "merge_scope_test"))
           (target (make-pg-class
                    :oid 81 :name "target" :relfilenode 91
                    :columns (vector (make-pg-column :name "id" :attnum 1 :type :int4))))
           (prefix "MERGE INTO target t USING (VALUES (1)) s(id) ON t.id = s.id "))
      (setf (gethash "merge_scope_test" (catalog-databases *catalog*)) database
            (gethash "target" (database-tables database)) target)
      (flet ((prepare (suffix)
               (plan-dml-subqueries
                (analyze-dml-subqueries
                 (first (parse-statements (concatenate 'string prefix suffix))) :deparse-p t))))
        (let* ((plan (prepare
                      "WHEN MATCHED THEN UPDATE SET id = s.id
                       WHEN NOT MATCHED BY TARGET THEN INSERT (id) VALUES (s.id)
                       WHEN NOT MATCHED BY SOURCE AND t.id > 0 THEN DELETE
                       RETURNING merge_action(), (SELECT merge_action())"))
               (arms (getf plan :arms))
               (descriptor (first (getf plan :sublinks))))
          (rove:ok (equal '(:update :insert :delete) (mapcar (lambda (arm) (getf arm :action)) arms)))
          (rove:ok (equal '(1) (getf (second arms) :attnums)))
          (rove:ok (equal '(:text :text) (mapcar (lambda (column) (getf column :type))
                                                 (getf plan :returning))))
          (rove:ok (and (sql-subplan-plan descriptor) (equal '(1) (sql-subplan-depths descriptor)))))
        (dolist (suffix '("WHEN NOT MATCHED BY TARGET AND t.id = 1 THEN DO NOTHING"
                          "WHEN NOT MATCHED BY SOURCE AND s.id = 1 THEN DO NOTHING"))
          (rove:ok (signals-sqlstate-p "42P01" (prepare suffix))))
        (rove:ok (signals-sqlstate-p "42601" (prepare "WHEN MATCHED THEN DO NOTHING WHEN MATCHED THEN DELETE"))))))

(rove:deftest stored-view-relation-reference-resolves-by-oid
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "view_test"))
           (database (make-database :oid 80 :name "view_test"))
           (original (make-pg-class
                      :oid 81 :name "renamed" :relfilenode 91
                      :columns (vector (make-pg-column :name "renamed_column" :attnum 1 :type :int4)
                                       (make-pg-column :name "added_column" :attnum 2 :type :int4))))
           (replacement (make-pg-class :oid 82 :name "original" :columns #() :relfilenode 92))
           (definition
             (make-pg-view-definition
              :query (list :type :select :from
                           (make-sql-derived-relation
                            :query (list :type :select :from
                                         (make-view-relation-reference :oid 81 :name "original"
                                                                       :attributes '((1 "old_column"))))))
              :source "SELECT * FROM (SELECT * FROM original) AS nested"
              :dependencies '((81))))
           (restored (view-definition-from-sexp (view-definition-to-sexp definition)))
           (derived (getf (pg-view-definition-query restored) :from))
           (reference (getf (sql-derived-relation-query derived) :from)))
      (setf (gethash "view_test" (catalog-databases *catalog*)) database
            (gethash "renamed" (database-tables database)) original
            (gethash "original" (database-tables database)) replacement)
      (let ((source (prepare-select-source reference nil 0)))
        (rove:ok (eq original (getf source :table)))
        (rove:ok (equal "original" (getf source :name)))
        (rove:ok (= 2 (getf source :width)))
        (let ((columns (select-relation-columns (select-source-scope-relation source))))
          (rove:ok (equal '("old_column") (mapcar #'select-column-name columns)))
          (rove:ok (equal '(1) (mapcar #'select-column-attnum columns)))))))

(rove:deftest nested-stored-view-expansion-and-cycle-detection
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "view_test"))
           (database (make-database :oid 80 :name "view_test")))
      (setf (gethash "view_test" (catalog-databases *catalog*)) database)
      (flet ((install-view (oid name sql)
               (multiple-value-bind (prepared bound)
                   (analyze-view-query (first (parse-statements sql)))
                 (declare (ignore prepared))
                 (setf (gethash name (database-tables database))
                       (make-pg-class
                        :oid oid :name name
                        :columns (vector (make-pg-column :name "a" :attnum 1 :type :int4))
                        :view-definition (make-pg-view-definition :query bound :source sql))))))
        (install-view 81 "inner_view" "SELECT 42")
        (install-view 82 "outer_view" "SELECT a FROM inner_view")
        (let* ((query (first (parse-statements
                              "WITH inner_view AS (SELECT 0 AS a) SELECT a FROM outer_view")))
               (prepared (prepare-select query))
               (outer (first (getf prepared :relations)))
               (inner (first (getf (getf outer :subquery-prepared) :relations))))
          (rove:ok (= 82 (pg-class-oid (getf outer :table))))
          (rove:ok (= 81 (pg-class-oid (getf inner :table))))
          (rove:ok (equal "a" (getf (first (getf prepared :targets)) :name))))
        (install-view 81 "inner_view" "SELECT a FROM outer_view")
        (rove:ok (signals-sqlstate-p "42P17" (prepare-select (first (parse-statements "SELECT * FROM outer_view"))))))))

(rove:deftest view-catalog-entries-are-skipped-by-heap-maintenance
    (let* ((*catalog* (make-catalog))
           (*physical-replay-seen-relfilenodes* (make-hash-table :test #'eql))
           (database (make-database :name "view_test" :oid 80))
           (view (make-pg-class :name "v" :oid 81 :columns #()
                                :view-definition (make-pg-view-definition
                                                  :query '(:type :select)))))
      (setf (gethash "view_test" (catalog-databases *catalog*)) database
            (gethash "v" (database-tables database)) view)
      (physical-replay-create-heap-forks *catalog*)
      (vacuum-all-relations-for-xid-wraparound 100)
      (rove:ok (zerop (hash-table-count *physical-replay-seen-relfilenodes*)))
      (rove:ok (eq view (gethash "v" (database-tables database))))))

(rove:deftest view-definition-captures-attribute-dependencies
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "view_test"))
           (database (make-database :oid 80 :name "view_test"))
           (base (make-pg-class :oid 81 :name "base" :relfilenode 91
                                :columns (vector
                                          (make-pg-column :name "a" :attnum 1 :type :int4)
                                          (make-pg-column :name "b" :attnum 2 :type :int4)
                                          (make-pg-column :name "c" :attnum 3 :type :int4)))))
      (setf (gethash "view_test" (catalog-databases *catalog*)) database
            (gethash "base" (database-tables database)) base)
      (multiple-value-bind (prepared bound dependencies attributes)
          (analyze-view-query
           (first (parse-statements "SELECT a FROM base WHERE EXISTS (SELECT 1 WHERE base.b > 0)")))
        (declare (ignore prepared bound))
        (rove:ok (equal '(81) dependencies))
        (rove:ok (equal '((81 1) (81 2)) attributes)))))

(rove:deftest sql-routine-select-binder-retains-object-and-argument-identities
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "routine_bind"))
           (database (make-database :oid 80 :name "routine_bind"))
           (base (make-pg-class :oid 81 :name "base" :relfilenode 91
                                :columns (vector (make-pg-column :attnum 1 :name "n" :type :int4))))
           (routine (make-pg-routine :oid 83 :schema "public" :name "bound"
                                     :argument-types '(:int4) :argument-names '("delta")
                                     :result-type :int4))
           (seed (make-pg-routine :oid 84 :schema "public" :name "seed"
                                  :language :sql :source "SELECT 1" :result-type :int4))
           (statement (first (parse-statements
                              "CREATE FUNCTION bound(delta int) RETURNS int BEGIN ATOMIC
                             SELECT nextval('counter'), seed();
                             SELECT n + delta FROM base;
                             END"))))
      (setf (gethash "routine_bind" (catalog-databases *catalog*)) database
            (gethash "base" (database-tables database)) base
            (gethash (pg-routine-signature seed) (database-routines database)) seed
            (gethash "counter" (database-sequences database)) (make-pg-sequence :oid 82 :name "counter"))
      (let* ((body (bind-sql-routine-body routine (getf statement :sql-body)))
             (bound (second (second (pg-sql-routine-body-syntax body))))
             (found nil))
        (rove:ok (equal '(81) (pg-sql-routine-body-relation-dependencies body)))
        (rove:ok (equal '((81 1 :int4 -1)) (pg-sql-routine-body-attribute-dependencies body)))
        (rove:ok (equal '(82) (pg-sql-routine-body-sequence-dependencies body)))
        (rove:ok (equal '(84) (pg-sql-routine-body-routine-dependencies body)))
        (map-view-query-syntax
         (lambda (node)
           (when (equal node '(:parameter 1 :routine-argument-name "delta")) (setf found t))
           node)
         bound)
        (rove:ok found))
      (let* ((body (bind-sql-routine-body routine '(:return (:column nil "delta"))))
             (return (first (second (pg-sql-routine-body-syntax body)))))
        (rove:ok (eq :return (getf return :type)))
        (rove:ok (equal '(:parameter 1 :routine-argument-name "delta")
                        (getf (first (getf (getf return :query) :targets)) :expr))))
      (rove:ok (signals-sqlstate-p "42P13" (bind-sql-routine-body routine '(:return (:cast (:const "x") :text -1)))))))

(rove:deftest sql-routine-dml-binder-retains-target-source-and-attributes
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "routine_bind"))
           (database (make-database :oid 80 :name "routine_bind"))
           (*sql-routine-parse-context* (make-pg-routine :name "bound"
                                                         :argument-types '(:int4)
                                                         :argument-names '("delta")))
           (*query-parameter-types* #(:int4))
           (statement (first (parse-statements
                              "INSERT INTO dest(n) SELECT n + delta FROM src RETURNING dest.n"))))
      (setf (gethash "routine_bind" (catalog-databases *catalog*)) database)
      (loop for (name oid) in '(("src" 81) ("dest" 82))
            do (setf (gethash name (database-tables database))
                     (make-pg-class :oid oid :name name :relfilenode (+ oid 10)
                                    :columns (vector (make-pg-column :attnum 1 :name "n" :type :int4)
                                                     (make-pg-column :attnum 2 :name "untouched" :type :text)))))
      (multiple-value-bind (prepared bound relations attributes) (analyze-bound-routine-dml statement)
        (declare (ignore prepared))
        (rove:ok (= (view-relation-reference-oid (getf bound :table)) 82))
        (rove:ok (equal (sort relations #'<) '(81 82)))
        (rove:ok (and (= (length attributes) 2)
                      (member '(81 1 :int4 -1) attributes :test #'equal)
                      (member '(82 1 :int4 -1) attributes :test #'equal)))
        (let ((found nil))
          (map-view-query-syntax
           (lambda (node)
             (when (equal node '(:parameter 1 :routine-argument-name "delta")) (setf found t))
             node)
           bound)
          (rove:ok found)))
      (dolist (sql '("UPDATE dest SET n = src.n + delta FROM src WHERE dest.n = src.n"
                     "DELETE FROM dest USING src WHERE dest.n = src.n + delta"))
        (multiple-value-bind (prepared bound relations attributes)
            (analyze-bound-routine-dml (first (parse-statements sql)))
          (declare (ignore prepared))
          (rove:ok (= (view-relation-reference-oid (getf bound :table)) 82))
          (rove:ok (equal (sort relations #'<) '(81 82)))
          (rove:ok (and (= (length attributes) 2)
                        (member '(81 1 :int4 -1) attributes :test #'equal)
                        (member '(82 1 :int4 -1) attributes :test #'equal))
                   (format nil "~a attributes: ~s" sql attributes))))))

(rove:deftest bound-routine-dml-target-resolves-by-oid
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "routine_bind"))
           (database (make-database :oid 80 :name "routine_bind"))
           (column (make-pg-column :attnum 1 :name "n" :type :int4 :typmod -1))
           (renamed (make-pg-class :oid 81 :name "renamed" :columns (vector column)))
           (replacement (make-pg-class :oid 82 :name "original" :columns (vector column)))
           (reference (make-view-relation-reference :oid 81 :name "original"
                                                    :attributes '((1 "n" :int4 -1)))))
      (setf (gethash "routine_bind" (catalog-databases *catalog*)) database
            (gethash "renamed" (database-tables database)) renamed
            (gethash "original" (database-tables database)) replacement)
      (rove:ok (eq renamed (lookup-sql-user-relation reference)))
      (let ((changed (copy-pg-column column)))
        (setf (pg-column-name changed) "other"
              (pg-class-columns renamed) (vector changed))
        (rove:ok (eq renamed (lookup-sql-user-relation reference)))
        (setf (pg-column-type changed) :int8)
        (rove:ok (signals-sqlstate-p "0A000" (lookup-sql-user-relation reference))))
      (remhash "renamed" (database-tables database))
      (rove:ok (null (lookup-sql-user-relation reference)))))

(rove:deftest bound-view-retains-native-scalar-overloads-through-catalog-codec
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "view_test"))
           (query (first (parse-statements
                          "SELECT substring('alphabet'::text, 2), pg_backend_pid(),
                                format('%s', 'value'), jsonb_build_object(), jsonb_build_array(2),
                                width_bucket(2, ARRAY[1, 3]), unnest(ARRAY[1, 2])")))
           (bindings nil))
      (setf (gethash "view_test" (catalog-databases *catalog*))
            (make-database :oid 80 :name "view_test"))
      (multiple-value-bind (prepared bound relations attributes sequences routines) (analyze-view-query query)
        (declare (ignore prepared relations attributes sequences))
        (rove:ok (null routines))
        (let* ((view (make-pg-view-definition :query bound))
               (loaded (view-definition-from-sexp (view-definition-to-sexp view))))
          (map-view-query-syntax
           (lambda (node) node) (pg-view-definition-query loaded)
           (lambda (node copy)
             (when (and (consp node) (eq (first node) :func))
               (push (cons (second node) (getf (cdddr node) :view-routine-binding)) bindings))
             copy))
          (rove:ok (equal (cdr (assoc "substring" bindings :test #'equal)) '(:native-scalar :text :int4)))
          (dolist (expected '(("pg_backend_pid" :native-scalar)
                              ("format" :native-scalar :text :variadic-any)
                              ("jsonb_build_object" :native-scalar)
                              ("jsonb_build_array" :native-scalar :variadic-any)
                              ("width_bucket" :native-scalar :anycompatible :anycompatiblearray)
                              ("unnest" :native-scalar :anyarray)))
            (rove:ok (equal (assoc (car expected) bindings :test #'equal) expected)))))
      (let* ((raw (list :func "substring" '((:const "alphabet") (:const "2"))
                        :view-routine-binding '(:native-scalar :text :int4)))
             (call (analyze-scalar-call-site raw nil)))
        (rove:ok (equal (eval-expr call #()) "lphabet")))))

(rove:deftest bound-view-retains-native-aggregate-window-oids-through-catalog-codec
    (let ((*catalog* (make-catalog))
          (*backend* (make-backend :database "view_test")))
      (setf (gethash "view_test" (catalog-databases *catalog*))
            (make-database :oid 80 :name "view_test"))
      (dolist (test '(("SELECT count(*)" "count" 2803)
                      ("SELECT count(*) OVER ()" "count" 2803)
                      ("SELECT count(7) OVER ()" "count" 2147)
                      ("SELECT row_number() OVER ()" "row_number" 3100)
                      ("SELECT array_agg(7)" "array_agg" 2335)
                      ("SELECT array_agg(ARRAY[7])" "array_agg" 4053)))
        (destructuring-bind (sql name oid) test
          (multiple-value-bind (prepared bound relations attributes sequences routines)
              (analyze-view-query (first (parse-statements sql)))
            (declare (ignore prepared relations attributes sequences))
            (rove:ok (null routines))
            (let* ((view (make-pg-view-definition :query bound))
                   (loaded (view-definition-from-sexp (view-definition-to-sexp view)))
                   (bindings nil))
              (map-view-query-syntax
               #'identity (pg-view-definition-query loaded)
               (lambda (node copy)
                 (when (and (consp node) (eq (first node) :func) (equal (second node) name))
                   (push (getf (cdddr node) :view-routine-binding) bindings))
                 copy))
              (rove:ok (equal bindings (list (list :native-aggregate-window oid))))))))))

(rove:deftest native-set-execution-requires-the-saved-signature
    (let* ((legacy '(:set-func "generate_series"
                     ((:const 2 :type :int4) (:const 3 :type :int4))
                     :type :int4 :typmod -1))
           (bound (append legacy '(:builtin-argument-types (:int4 :int4))))
           (unavailable (append legacy '(:builtin-argument-types (:int2 :int2)))))
      (dolist (call (list bound legacy))
        (let ((next (make-sql-set-function-iterator call #())))
          (rove:ok (equal (multiple-value-list (funcall next)) '(2 t)))
          (rove:ok (equal (multiple-value-list (funcall next)) '(3 t)))))
      (rove:ok (rove:signals (make-sql-set-function-iterator unavailable #()) 'pg-error))))

(rove:deftest page-visibility-cache-does-not-hide-tuple-state
    (dolist (base '(0 #xf0000000))
      (let* ((*next-xid* (+ base 110))
             (columns (vector (make-pg-column :type :int4)))
             (snapshot (make-snapshot-struct :xmin (+ base 100) :xmax *next-xid* :curcid 2))
             (delete-xid (+ base 105))
             (insert (form-heap-tuple #(7) columns +frozen-xid+ 0 0 0 1))
             (invalid (copy-seq insert))
             (deleted (form-heap-tuple #(7) columns +frozen-xid+ delete-xid 1 0 1))
             (width (length insert)))
        (page-set-u16 invalid +heap-tuple-infomask-off+ +heap-xmin-invalid+)
        (let* ((page (concatenate '(vector (unsigned-byte 8)) insert invalid deleted))
               (state (make-heap-page-visibility))
               (reader (lambda (offset xid) (heap-page-item-visibility page offset snapshot xid state))))
          (rove:ok (funcall reader 0 delete-xid))
          (rove:ok (eql (heap-page-visibility-cached-xmin state) +frozen-xid+))
          (rove:ok (funcall reader 0 delete-xid))
          (rove:ok (funcall reader 0 nil))
          (rove:ok (null (funcall reader width nil)))
          (rove:ok (null (funcall reader (* 2 width) delete-xid)))
          (let ((*next-xid* (1+ *next-xid*)))
            (rove:ok (funcall reader 0 nil)))))))

(rove:deftest page-visibility-reuses-only-committed-deletes
    (let* ((*next-xid* 80)
           (*clog-terminal-status-cache* (make-clog-terminal-status-cache))
           (columns (vector (make-pg-column :type :int4)))
           (snapshot (make-snapshot-struct :xmin 39 :xmax *next-xid* :xip '(39) :curcid 2))
           (state (make-heap-page-visibility)))
      ;; Supply two terminal statuses without changing pg_xact.
      (setf (svref *clog-terminal-status-cache* 0) 37
            (svref *clog-terminal-status-cache* 1) +clog-committed+
            (svref *clog-terminal-status-cache* 2) 38
            (svref *clog-terminal-status-cache* 3) +clog-aborted+)
      (flet ((visible (xmax cid &optional self)
               (let ((tuple (form-heap-tuple #(4) columns +frozen-xid+ xmax cid 0 1)))
                 (heap-page-item-visibility tuple 0 snapshot self state))))
        (rove:ng (visible 37 0))
        (rove:ok (eql 37 (heap-page-visibility-cached-xmax state)))
        (rove:ng (visible 37 3 40))
        ;; The same raw XIDs require command ID checks for our own delete.
        (rove:ok (visible 37 2 37))
        (rove:ng (visible 37 1 37))
        (rove:ok (visible 38 0))
        (rove:ok (visible 39 0))
        (rove:ok (visible 80 0))
        (rove:ok (visible 0 0))
        (rove:ok (eql 0 (heap-page-visibility-cached-xmax state)))
        (rove:ng (visible 37 0))
        (rove:ng (heap-page-visibility-cached-xmax (reset-heap-page-visibility state))))))

(rove:deftest scan-terminal-status-cache-preserves-page-visibility
    (let* ((*next-xid* 110)
           (columns (vector (make-pg-column :type :int4)))
           (snapshot (make-snapshot-struct :xmin 102 :xmax *next-xid* :xip '(102) :curcid 2))
           (cache (make-clog-terminal-status-cache))
           (read-status (symbol-function 'clog-get))
           (reads nil))
      (flet ((visible (xmin xmax)
               (let* ((tuple (form-heap-tuple #(7) columns xmin xmax 0 0 1))
                      (state (make-heap-page-visibility)))
                 (heap-page-item-visibility tuple 0 snapshot nil state cache))))
        (unwind-protect
             (progn
               (setf (symbol-function 'clog-get)
                     (lambda (xid)
                       (push xid reads)
                       (if (= xid 103) +clog-aborted+ +clog-committed+)))
               (rove:ok (visible 100 0))
               (rove:ok (not (visible 100 101)))
               (rove:ok (visible 100 0))
               (rove:ok (not (visible 102 0)))
               (rove:ok (not (visible 103 0)))
               (rove:ok (not (visible 103 0)))
               (rove:ok (equal (reverse reads) '(100 101 103))))
          (setf (symbol-function 'clog-get) read-status)))))

(rove:deftest sequential-reader-moves-across-empty-and-filtered-pages
    (let* ((columns (vector (make-pg-column :type :varchar :typmod -1 :attnum 1)))
           (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1))
           (page (page-init (make-page))))
      (flet ((insert-key (key &optional (xmin +frozen-xid+))
               (page-add-item page (form-heap-tuple (vector key) columns xmin 0 0 0 0)))
             (reject (&rest args)
               (declare (ignore args))
               (values nil t)))
        (insert-key "1")
        (multiple-value-bind (pull move) (make-visible-heap-page-reader page columns snapshot)
          (rove:ok (equalp #("1") (funcall pull)))
          (rove:ng (nth-value 1 (funcall pull)))
          ;; A sequential scan can refill the same storage for the next block.
          (page-init page)
          (rove:ok (eq pull (funcall move page nil nil)))
          (rove:ng (nth-value 1 (funcall pull)))
          (insert-key "invisible" 100)
          (insert-key "2")
          (insert-key "3")
          (funcall move page #'reject nil)
          (rove:ng (nth-value 1 (funcall pull)))
          (funcall move page nil nil)
          (rove:ok (equalp #("2") (funcall pull)))
          (rove:ok (equalp #("3") (funcall pull)))
          (rove:ng (nth-value 1 (funcall pull)))))))

(rove:deftest scan-visibility-reset-discards-page-proofs
    (let ((state (make-heap-page-visibility (list 42))))
      (setf (heap-page-visibility-cached-xmin state) 42
            (heap-page-visibility-cached-reference state) 43)
      (rove:ok (eq state (reset-heap-page-visibility state)))
      (rove:ng (heap-page-visibility-cached-xmin state))
      (rove:ng (heap-page-visibility-cached-reference state))
      (rove:ng (car (heap-page-visibility-committed-xid-cache state)))))

(cl-spec:defproperty inline-text-comparison-matches-decoded-order
    ((size (range integer 0 170)) (offset (range integer 0 7))
                                  (seed (range integer 0 1023)))
  (:about make-inline-varlena-page-predicate)
  (:trials (:normal 160))
  (let* ((columns (vector (make-pg-column :type (aref #(:int2 :int4 :int8) (mod seed 3))) (make-pg-column :type :text)))
         (alphabet "aΩ字🦉")
         (prefix (make-string size :initial-element (char alphabet (mod seed 4))))
         (value (concatenate 'string prefix (if (oddp seed) "é" "")))
         (tuple (form-heap-tuple (vector offset value) columns +frozen-xid+ 0 0 0 1))
         (limit (+ offset (length tuple)))
         (page (make-array (+ limit 5) :element-type '(unsigned-byte 8) :initial-element 255)))
    (replace page tuple :start1 offset)
    (loop for key in (list value prefix (concatenate 'string prefix "e")
                           (concatenate 'string prefix "🥁") "ä")
          for predicate = (make-inline-varlena-page-predicate
                           columns 1 (make-text-filter-comparison key #'signum))
          always (multiple-value-bind (order handled)
                     (funcall predicate page offset limit (page-u16 tuple +heap-tuple-infomask-off+))
                   (and handled (= order (signum (sql-string-compare value key))))))))

#+(or x86-64 arm64)
(cl-spec:defproperty packed-prefix-stops-at-first-unequal-word
    ((size (range integer 0 257)) (offset (range integer 0 7))
                                  (split (range integer 0 258)))
  (:about equal-packed-word-prefix)
  (:trials (:normal 256))
  (let ((a (make-array size :element-type '(unsigned-byte 8) :initial-element 7))
        (b (make-array (+ offset size) :element-type '(unsigned-byte 8) :initial-element 7)))
    (when (< split size) (setf (aref b (+ offset split)) 8))
    (= (equal-packed-word-prefix a b offset size)
       #+arm64 (if (plusp offset) 0 (* 8 (floor (min split size) 8)))
       #-arm64 (* 8 (floor (min split size) 8)))))

#+(or x86-64 arm64)
(rove:deftest packed-prefix-word-boundaries
    (unit-check-property 'packed-prefix-stops-at-first-unequal-word)
  (dolist (size '(31 32 33 63 64 65))
    (let* ((a (make-array size :element-type '(unsigned-byte 8) :initial-element 7))
           (b (copy-seq a)))
      (rove:ok (= (equal-packed-word-prefix a b 0 size) (* 8 (floor size 8))))
      (loop for index from 7 below size by 8
            do (setf (aref b index) 8)
               (rove:ok (= (equal-packed-word-prefix a b 0 size) (- index 7)))
               (setf (aref b index) 7)))))

(rove:deftest inline-text-filter-compares-validated-utf8
    (unit-check-property 'inline-text-comparison-matches-decoded-order)
  (let* ((columns (vector (make-pg-column :type :text)))
         (tuple (form-heap-tuple #("字Ω") columns +frozen-xid+ 0 0 0 1))
         (mask (page-u16 tuple +heap-tuple-infomask-off+))
         (scalar (make-inline-varlena-page-predicate
                  columns 0 (make-text-filter-comparison "a" #'zerop)))
         (ascii (make-inline-varlena-page-predicate
                 columns 0 (lambda (&rest args) (declare (ignore args)) (error "not ASCII")))))
    (flet ((handled (predicate)
             (nth-value 1 (funcall predicate tuple 0 (length tuple) mask))))
      (rove:ok (handled scalar))
      (rove:ok (not (handled ascii)))
      ;; A mismatching first character must not hide an invalid suffix.
      (setf (aref tuple (1- (length tuple))) #xff)
      (rove:ok (not (handled scalar))))))

#+(or x86-64 arm64)
(cl-spec:defproperty scan-text-prefix-preserves-suffix
    ((size (range integer 32 200)) (offset (range integer 0 7))
                                   (code (member 233 937 20013 129417)))
  (:about make-scan-text-reader)
  (:trials (:normal 96))
  (let* ((read-field (make-scan-text-reader))
         (prefix (make-string size :initial-element (code-char code)))
         (sample (string->bytes (concatenate 'string prefix "字abc")))
         (expected (concatenate 'string prefix "存Ω🦉"))
         (page (string->bytes (concatenate 'string (make-string offset :initial-element #\x)
                                           expected "!")))
         (first (funcall read-field sample 0 (length sample))))
    (fill sample 0)
    (fill first #\x)
    (let ((second (funcall read-field page offset (1- (length page)))))
      (and (string= second expected)
           (progn (fill second #\y)
                  (string= expected (funcall read-field page offset (1- (length page)))))))))

#+(or x86-64 arm64)
(rove:deftest scan-text-prefix-validates-each-suffix
    (unit-check-property 'scan-text-prefix-preserves-suffix :seed 128)
  ;; The matching eight-byte word ends one byte into a three-byte scalar.
  (let* ((read-field (make-scan-text-reader))
         (text (make-string 32 :initial-element #\字))
         (page (string->bytes text)))
    (rove:ok (= 63 (utf8-prefix-boundary page 64)))
    (rove:ok (string= text (funcall read-field page 0 (length page))))
    (dolist (end '(64 65))
      (rove:ok (rove:signals (funcall read-field page 0 end) 'sb-int:character-decoding-error)))
    (setf (aref page 64) #xff)
    (rove:ok (rove:signals (funcall read-field page 0 (length page)) 'sb-int:character-decoding-error))))

#+(or x86-64 arm64)
(rove:deftest scan-text-scratch-follows-the-current-prefix
    (let* ((reader (make-scan-text-reader t))
           (sample (make-string 96 :initial-element #\字))
           (a (copy-seq sample)) (b (copy-seq sample))
           (bad (string->bytes sample)))
      (setf (char a 72) #\λ (char b 72) #\🦉)
      (flet ((read-text (text)
               (let* ((page (string->bytes text))
                      (value (funcall reader page 0 (length page))))
                 (rove:ok (string= value text))
                 value)))
        (let ((first (read-text sample)))
          (rove:ok (eq first (read-text a)))
          (rove:ok (eq first (read-text b)))
          ;; Restore the changed character when the shared prefix grows.
          (let ((later (copy-seq sample)))
            (setf (char later 80) #\λ)
            (rove:ok (eq first (read-text later)))
            (rove:ok (eq first (read-text b))))
          ;; The same matched word can precede a different scalar count.
          (rove:ok (not (eq first (read-text (subseq b 0 90)))))
          (read-text a)
          (read-text (make-string 96 :initial-element #\A))
          (read-text b)
          ;; An unrelated wide value may overwrite the entire scratch buffer.
          (read-text (make-string 96 :initial-element #\β))
          (read-text a)
          (setf (aref bad 218) #xff)
          (rove:ok (rove:signals (funcall reader bad 0 (length bad)) 'sb-int:character-decoding-error))
          (read-text b)
          (read-text sample)))))

(rove:deftest text-filter-rechecks-split-utf8-characters
    (dolist (width '(31 32 33 63 64 65))
      (let* ((prefix (make-string width :initial-element #\x))
             (literal (string->bytes (concatenate 'string prefix "字Ω")))
             (compare (make-octet-span-comparison literal #'zerop t))
             (copy (copy-seq literal)))
        (rove:ok (funcall compare copy 0 (length copy)))
        (dolist (extra '(1 2))
          (rove:ok (not (nth-value 1 (funcall compare copy 0 (+ width extra))))))
        (setf (aref copy (+ width 1)) #xc0)
        (rove:ok (not (nth-value 1 (funcall compare copy 0 (length copy))))))))

(rove:deftest inline-text-projection-reads-canonical-join-key
    (dolist (layout '(((:int4 :varchar) 1 0 -17 -17)
                      ((:varchar :int2) 0 1 -32768 -32768)
                      ((:varchar :int8) 0 1 -9223372036854775808 -9223372036854775808)
                      ((:int4 :varchar :int2 :int8) 1 3 -23 -23)
                      ((:varchar :text :int4) 0 2 -17 nil)))
      (destructuring-bind (types text-slot key-slot key expected) layout
        (let* ((columns (map 'vector (lambda (type) (make-pg-column :type type)) types))
               (predicate (make-inline-varlena-page-predicate columns text-slot (constantly t)))
               (key-reader (make-inline-text-key-reader columns text-slot key-slot))
               (scalar (make-inline-integer-reader columns text-slot key-slot))
               (row (map 'vector (lambda (type) (if (eq type :text) "middle" 7)) types)))
          (setf (aref row key-slot) key)
          (dolist (length '(0 1 2 7 8 126 127))
            (setf (aref row text-slot) (make-string length :initial-element #\a))
            (let* ((tuple (form-heap-tuple row columns +frozen-xid+ 0 0 0 1))
                   (page (concatenate '(vector (unsigned-byte 8)) #(1 2 3) tuple)))
              (multiple-value-bind (matched handled)
                  (funcall predicate page 3 (length page)
                           (page-u16 tuple +heap-tuple-infomask-off+))
                (rove:ok matched)
                (rove:ok handled)
                (rove:ok (eql expected (and scalar (funcall scalar page 3 (length page)))))
                (rove:ok (eql expected (and key-reader
                                            (aref (funcall key-reader page 3 (length page))
                                                  key-slot)))))))))))

(rove:deftest integer-aggregate-reader-distinguishes-null-from-zero
    (let ((columns (vector (make-pg-column :type :int2)
                           (make-pg-column :type :int8))))
      (multiple-value-bind (reader fallback)
          (make-aggregate-value-reader (make-pg-class :columns columns) 1 nil nil)
        (dolist (row (list #(1 0) (vector +null+ -9223372036854775808) (vector 42 +null+)))
          (let ((tuple (form-heap-tuple row columns +frozen-xid+ 0 0 0 1)))
            (multiple-value-bind (value handled)
                (funcall reader tuple 0 (length tuple) (page-u16 tuple +heap-tuple-infomask-off+))
              (rove:ok (eq handled (not (find +null+ row))))
              (rove:ok (eql (aref row 1)
                            (if handled value (funcall fallback tuple 0 (length tuple)))))))))))

(rove:deftest page-filter-match-decodes-the-integer-join-key
    (dolist (payload-type '(:int8 :varchar))
      (let* ((columns (vector (make-pg-column :name "payload" :attnum 1 :type payload-type)
                              (make-pg-column :name "key" :attnum 2 :type :int4)))
             (payload (if (eq payload-type :varchar) (make-string 127 :initial-element #\p)
                          (- (ash 1 63))))
             (layout (make-fixed-heap-row-layout columns)))
        (dolist (key (if layout (list -17) (list -17 +null+)))
          (let* ((tuple (form-heap-tuple (vector payload key) columns +frozen-xid+ 0 0 0 1))
                 (page (concatenate '(vector (unsigned-byte 8)) #(1 2 3) tuple))
                 (projected (decode-page-filter-match page columns 3 (length page) layout 1))
                 (full (decode-page-filter-match page columns 3 (length page) layout nil)))
            (rove:ok (eql key (aref projected 1)))
            (rove:ok (eq +null+ (aref projected 0)))
            (rove:ok (equalp payload (aref full 0)))
            (rove:ok (eql key (aref full 1))))))))

(cl-spec:defproperty leading-integer-page-test-matches-sql
    ((value (range integer -32768 32767)) (limit (range integer -32768 32767)))
  (:about bind-leading-integer-comparison make-column-page-predicate make-integer-column-page-predicate)
  (:trials (:normal 100))
  (loop for type in '(:int2 :int4 :int8)
        for bits in '(15 31 63)
        for bound = (ash 1 bits)
        for columns = (vector (make-pg-column :type :int2) (make-pg-column :type type)
                              (make-pg-column :type :varchar))
        for term = (list :binop ">=" (list :col 2 :type type) (list :const limit :type :int4) :type :bool)
        always
        (multiple-value-bind (slot accept) (bind-leading-integer-comparison term)
          (let ((predicate (make-column-page-predicate columns slot accept nil))
                (rejector (make-integer-column-page-predicate columns slot accept t)))
            (loop for row in (list (vector 1 value "payload") (vector +null+ value "payload")
                                   (vector 1 +null+ "payload") (vector 1 (- bound) "payload")
                                   (vector 1 (1- bound) "payload"))
                  for tuple = (form-heap-tuple row columns +frozen-xid+ 0 0 0 1)
                  for page = (concatenate '(vector (unsigned-byte 8)) #(1 2 3) tuple)
                  for mask = (page-u16 tuple +heap-tuple-infomask-off+)
                  always
                  (multiple-value-bind (match handled)
                      (funcall predicate page 3 (length page) mask)
                    (multiple-value-bind (accepted rejected)
                        (funcall rejector page 3 (length page) mask)
                      (and (not accepted)
                           (if (find +null+ row)
                               (not (or handled rejected))
                               (and handled (eql match (eval-expr term row))
                                    (eql rejected (not match))))))))))))

(rove:deftest integer-page-predicate-checks-tuple-boundaries
    (dolist (type '(:int2 :int4 :int8))
      (let* ((column (make-pg-column :type type))
             (columns (vector column))
             (tuple (form-heap-tuple #(1) columns +frozen-xid+ 0 0 0 1))
             (end (+ (maxalign +size-of-heap-tuple-header+) (column-fixed-size column))))
        (dolist (adaptive '(nil t))
          (let ((predicate (make-integer-column-page-predicate columns 0 #'plusp adaptive)))
            (rove:ok (signals-sqlstate-p "XX001" (funcall predicate tuple 0 (1- end) 0))))))))

(cl-spec:defproperty unary-integer-prefilter-matches-sql
    ((value (range integer -32767 32767)) (limit (range integer -32768 32767)))
  (:about bind-unary-integer-prefilter bind-leading-integer-comparison)
  (:trials (:normal 100))
  (loop for type in '(:int2 :int4 :int8)
        for name in '("abs" "int4abs" "int8not")
        for column = (list :col 2 :type type)
        for call = (list :func name (list column) :type type :builtin-argument-types (list type))
        for constant = (list :const limit :type :int4)
        always
        (loop for op in '("=" "<>" "<" ">" "<=" ">=")
              always
              (loop for arguments in (list (list call constant) (list constant call))
                    for term = (list :binop op (first arguments) (second arguments) :type :bool)
                    always
                    (multiple-value-bind (slot accept) (bind-leading-integer-comparison term)
                      (and (eql slot 1)
                           (eql (funcall accept value) (true-p (eval-expr term (vector 0 value))))))))))

(rove:deftest unary-integer-prefilter-needs-native-binding
    (unit-check-property 'unary-integer-prefilter-matches-sql)
  (let ((call '(:func "abs" ((:col 1 :type :int4)) :type :int4))
        (signature '(:builtin-argument-types (:int4))))
    (flet ((bind (expr)
             (bind-leading-integer-comparison
              (list :binop "=" expr '(:const 3 :type :int4) :type :bool))))
      (rove:ok (null (bind call)))
      (rove:ok (null (bind (append call '(:builtin-argument-types (:int8))))))
      (rove:ok (null (bind (append call signature '(:routine-signature ("abs" :int4))))))
      (multiple-value-bind (slot accept) (bind (append call signature))
        (rove:ok (eql slot 0))
        (rove:ok (funcall accept -3))
        (rove:ok (not (funcall accept -4)))
        (rove:ok (signals-sqlstate-p "22003" (funcall accept -2147483648)))))))

(rove:deftest unary-integer-page-filter-preserves-unknown
    (let* ((columns (vector (make-pg-column :type :int4)))
           (call '(:func "abs" ((:col 1 :type :int4)) :type :int4 :builtin-argument-types (:int4)))
           (term (list :binop "=" call '(:const 3 :type :int4) :type :bool))
           (zero '(:const 0 :type :int4))
           (division (list :binop "/" '(:const 1 :type :int4) zero :type :int4))
           (qual (list :and term (list :binop ">" division zero :type :bool) :type :bool)))
      (multiple-value-bind (slot accept row-test) (bind-leading-integer-comparison qual)
        (let ((rejector (make-integer-column-page-predicate columns slot accept t)))
          (rove:ok (null row-test))
          (dolist (value (list -4 -3 +null+))
            (let* ((row (vector value))
                   (tuple (form-heap-tuple row columns +frozen-xid+ 0 0 0 1))
                   (mask (page-u16 tuple +heap-tuple-infomask-off+))
                   (reject (nth-value 1 (funcall rejector tuple 0 (length tuple) mask))))
              (rove:ok (eql reject (eql value -4)))
              (if reject
                  (rove:ok (not (true-p (eval-expr qual row))))
                  (rove:ok (signals-sqlstate-p "22012" (eval-expr qual row))))))))))

(cl-spec:defproperty integer-scan-conjunction-matches-where
    ((value (range integer -32768 32767)) (limit (range integer -32768 32767)))
  (:about bind-integer-scan-conjunction make-integer-conjunction-rejector make-integer-scalar-reader)
  (:trials (:normal 64))
  (loop for type in '(:int2 :int4 :int8)
        for column = (list :col 2 :type type)
        for key = '(:col 1 :type :int4)
        for first = (list :binop "=" key '(:const 0 :type :int4) :type :bool)
        for lower = (list :binop "<=" (list :const limit :type :int4) column :type :bool)
        for upper = (list :binop "<" column '(:const 20000 :type :int8) :type :bool)
        for qual = (list :and (list :and first lower :type :bool) upper :type :bool)
        for columns = (vector (make-pg-column :type :int4) (make-pg-column :type type))
        always
        (multiple-value-bind (test bindings) (bind-integer-scan-conjunction qual t)
          (let ((rejector (make-integer-conjunction-rejector columns bindings)))
            (loop for row in (list (vector 0 value) (vector 0 limit) (vector 1 value)
                                   (vector +null+ value) (vector 0 +null+))
                  for tuple = (form-heap-tuple row columns +frozen-xid+ 0 0 0 1)
                  for mask = (page-u16 tuple +heap-tuple-infomask-off+)
                  for match = (true-p (eval-expr qual row))
                  always
                  (multiple-value-bind (accepted rejected)
                      (funcall rejector tuple 0 (length tuple) mask)
                    (and (eql (funcall test row) match)
                         (multiple-value-bind (read-value fallback)
                             (make-integer-scalar-reader (make-pg-class :columns columns) 1 qual)
                           (multiple-value-bind (scalar handled)
                               (funcall read-value tuple 0 (length tuple) mask)
                             (eql (if handled scalar (funcall fallback tuple 0 (length tuple)))
                                  (and match (aref row 1)))))
                         (not accepted)
                         (eql rejected (not (or match (find +null+ row)))))))))))

(rove:deftest integer-conjunction-respects-heap-layout
    (let* ((key (make-pg-column :type :int4))
           (columns (vector key key))
           (tuple (form-heap-tuple #(1 2) columns +frozen-xid+ 0 0 0 1))
           (limit (+ (maxalign +size-of-heap-tuple-header+) 4))
           (last (cons 1 #'minusp)))
      (flet ((check (first)
               (funcall (make-integer-conjunction-rejector columns (list (cons 0 first) last))
                        tuple 0 limit 0)))
        (rove:ok (nth-value 1 (check #'minusp)))
        (rove:ok (signals-sqlstate-p "XX001" (check #'plusp)))))
  (let* ((key (make-pg-column :type :int4))
         (columns (vector key (make-pg-column :type :varchar) key))
         (tuple (form-heap-tuple #(1 "payload" 2) columns +frozen-xid+ 0 0 0 1))
         (rejector (make-integer-conjunction-rejector columns (list (cons 0 #'plusp) (cons 2 #'minusp)))))
    (rove:ok (not (nth-value 1 (funcall rejector tuple 0 (length tuple)
                                        (page-u16 tuple +heap-tuple-infomask-off+)))))))

(rove:deftest leading-integer-filter-respects-and-order
    (unit-check-property 'leading-integer-page-test-matches-sql)
  (unit-check-property 'integer-scan-conjunction-matches-where)
  (let ((bound '(:binop "<" (:const 7 :type :int4) (:col 2 :type :int8) :type :bool))
        (unknown (list :binop "=" (list :const +null+ :type :int4) '(:col 1 :type :int4) :type :bool))
        (other '(:is-null (:col 1 :type :int4) :type :bool)))
    (dolist (qual (list (list :and other bound) (list :and unknown bound)
                        (list :or bound other) (list :and (list :or bound other) bound)))
      (rove:ok (null (bind-leading-integer-comparison qual))))
    (multiple-value-bind (slot accept)
        (bind-leading-integer-comparison (list :and (list :and bound other) unknown))
      (rove:ok (eql slot 1))
      (rove:ok (funcall accept 8))
      (rove:ok (not (funcall accept 7))))
    (let* ((zero '(:const 0 :type :int4))
           (division (list :binop "/" '(:const 1 :type :int4) zero :type :int4))
           (rhs (list :binop ">" division zero :type :bool))
           (qual (list :and bound rhs))
           (test (nth-value 2 (bind-leading-integer-comparison qual))))
      (rove:ok (null (bind-integer-scan-conjunction qual)))
      (rove:ok (null (bind-integer-scan-conjunction (list :and bound (list :or bound bound)))))
      (rove:ok (not (funcall test #(1 7))))
      (rove:ok (handler-case (funcall test (vector 1 +null+))
                 (pg-error (condition) (equal "22012" (pg-error-sqlstate condition))))))))

(rove:deftest scalar-column-filter-matches-expression-evaluation
    (dolist (operator '("=" "<>" "<" "<=" ">" ">="))
      (dolist (reversed-p '(nil t))
        (dolist (constant '(7 :null))
          (let* ((column '(:col 2 :type :int8))
                 (literal (list :const (if (eq constant :null) +null+ constant) :type :int4))
                 (expression (list :binop operator
                                   (if reversed-p literal column) (if reversed-p column literal)
                                   :type :bool :typmod -1))
                 (filter (make-scalar-column-comparison-filter expression)))
            (rove:ok filter)
            (dolist (value '(5 7 9 :null))
              (let ((row (vector 0 (if (eq value :null) +null+ value))))
                (rove:ok (eql (funcall filter row)
                              (true-p (eval-expr expression row)))))))))))

(rove:deftest view-filter-pushdown-respects-limit-and-outer-joins
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "view_test"))
           (database (make-database :name "view_test" :oid 80))
           (columns (vector (make-pg-column :name "a" :attnum 1 :type :int4)))
           (base (make-pg-class :oid 81 :name "base" :columns columns :relfilenode 91)))
      (setf (gethash "view_test" (catalog-databases *catalog*)) database
            (gethash "base" (database-tables database)) base)
      (flet ((install-view (oid name sql)
               (multiple-value-bind (prepared query)
                   (analyze-view-query (first (parse-statements sql)))
                 (declare (ignore prepared))
                 (setf (gethash name (database-tables database))
                       (make-pg-class :oid oid :name name :columns columns
                                      :view-definition (make-pg-view-definition :query query))))))
        (install-view 82 "v" "SELECT a FROM base")
        (install-view 83 "limited" "SELECT a FROM base LIMIT 1"))
      (flet ((pushed-qual (sql name)
               (let* ((prepared (prepare-select (first (parse-statements sql))))
                      (view (find name (getf prepared :relations)
                                  :key (lambda (source) (getf source :name)) :test #'equal)))
                 (push-view-reference-filters prepared)
                 (values (getf (getf view :subquery-prepared) :where)
                         (getf prepared :where)))))
        (multiple-value-bind (inner outer)
            (pushed-qual "SELECT * FROM v WHERE a = 3" "v")
          (rove:ok (eq :binop (first inner)))
          (rove:ok (= 81 (getf (cddr (third inner)) :table-oid)))
          (rove:ok (null outer)))
        (rove:ok (null (pushed-qual "SELECT * FROM limited WHERE a = 3" "limited")))
        (rove:ok (null (pushed-qual
                        "SELECT base.a FROM base LEFT JOIN v ON base.a = v.a WHERE v.a = 3"
                        "v"))))))

(rove:deftest suspended-view-portal-retains-admitted-definition
    (call-with-select-portal-test
     (lambda (stream)
       (let* ((*catalog* (make-catalog))
              (database (make-database :name "view_test" :oid 80))
              (columns (vector (make-pg-column :name "a" :attnum 1 :type :int4))))
         (setf (backend-database *backend*) "view_test"
               (gethash "view_test" (catalog-databases *catalog*)) database)
         (flet ((make-definition (sql)
                  (make-pg-class
                   :oid 81 :name "v" :columns columns
                   :view-definition (make-pg-view-definition
                                     :query (first (parse-statements sql)) :source sql))))
           (let ((original (make-definition "SELECT 1 AS a UNION ALL SELECT 2"))
                 (replacement (make-definition "SELECT 9 AS a")))
             (setf (gethash "v" (database-tables database)) original)
             (extended-apply-operation stream '(:parse "s" "SELECT a FROM v" ()) #())
             (extended-apply-operation stream '(:bind "held" "s" () () ()) #())
             (extended-apply-operation stream '(:execute "held" 1) #())
             (sb-thread:join-thread
              (sb-thread:make-thread
               (lambda ()
                 (with-write-lock
                   (setf (gethash "v" (database-tables database)) replacement)))))
             (let* ((portal (gethash "held" (extended-query-state-portals *extended-query-state*)))
                    (execution (extended-select-execution-for portal))
                    (plan (extended-select-execution-plan execution)))
               (rove:ok (signals-sqlstate-p "42P01" (with-write-lock
                                                      (revalidate-select-relations
                                                       (getf (query-plan-prepared plan) :relations))))))
             (extended-apply-operation stream '(:execute "held" 0) #())
             (extended-apply-operation stream '(:bind "fresh" "s" () () ()) #())
             (extended-apply-operation stream '(:execute "fresh" 0) #())
             (let ((frames (select-portal-test-frames stream)))
               (rove:ok (find #\s frames :key #'car))
               (rove:ok (equal '(#\1 #\2 #\9)
                               (loop for (type . payload) in frames
                                     when (char= type #\D)
                                       collect (code-char (aref payload (1- (length payload))))))))))))))

(rove:deftest select-portal-implicit-sync-retires-owner
    (call-with-select-portal-test
     (lambda (stream)
       (setf (backend-explicit *backend*) nil
             (backend-implicit-query-block *backend*) t
             (extended-query-state-implicit-p *extended-query-state*) t)
       (extended-apply-operation stream '(:parse "s" "SELECT 1" ()) #())
       (extended-apply-operation stream '(:bind "p" "s" () () ()) #())
       (extended-apply-operation stream '(:execute "p" 1) #())
       (rove:ok (= 1 *active-snapshots*))
       (extended-apply-operation stream '(:sync) #())
       (rove:ok (eq :idle (backend-state *backend*)))
       (rove:ok (zerop *active-snapshots*))
       (rove:ok (zerop (hash-table-count (extended-query-state-portals *extended-query-state*)))))))

(defun complete-test-commit-receipt (xid source end accepted-function)
  (let ((receipt (%make-wal-commit-receipt xid source end (not (null end)))))
    (when accepted-function (funcall accepted-function receipt))
    (values end receipt)))

(rove:deftest select-portal-precommit-closes-before-wal-and-xid-release
    (call-with-select-portal-test
     (lambda (stream)
       (let ((wal (symbol-function 'wal-commit-transaction))
             (clog (symbol-function 'clog-set))
             (release (symbol-function 'release-xid))
             (events nil))
         (unwind-protect
              (progn
                (extended-apply-operation stream '(:parse "s" "SELECT 1" ()) #())
                (extended-apply-operation stream '(:bind "p" "s" () () ()) #())
                (let* ((portal (gethash "p" (extended-query-state-portals *extended-query-state*)))
                       (owner (extended-select-execution-owner (extended-select-execution-for portal))))
                  (query-execution-owner-add-cleanup owner (lambda () (push :owner events))))
                (setf (backend-xid *backend*) 777
                      (symbol-function 'wal-commit-transaction)
                      (lambda (xid after &key logical-changes terminal-durable-function source-id accepted-function
                                           local-durability)
                        (declare (ignore logical-changes))
                        (rove:ok (eq :flush local-durability))
                        (push :wal events)
                        (rove:ok (zerop *active-snapshots*))
                        (when (and *wal-ready* terminal-durable-function)
                          (funcall terminal-durable-function 140))
                        (funcall after (when *wal-ready* 140))
                        (rove:ok (eql (backend-xid *backend*) 777)
                                 "durable publication retains the transaction identity")
                        (rove:ok (not (member :release events))
                                 "storage apply precedes XID release")
                        (push :storage-applied events)
                        (complete-test-commit-receipt xid source-id (when *wal-ready* 140) accepted-function))
                      (symbol-function 'clog-set)
                      (lambda (&rest arguments) (declare (ignore arguments)))
                      (symbol-function 'release-xid)
                      (lambda (&rest arguments) (declare (ignore arguments)) (push :release events)))
                (commit-transaction)
                (rove:ok (equal (nreverse events) '(:owner :wal :storage-applied :release))))
           (setf (symbol-function 'wal-commit-transaction) wal
                 (symbol-function 'clog-set) clog
                 (symbol-function 'release-xid) release
                 (backend-xid *backend*) nil))))))

(rove:deftest commit-publication-failure-keeps-committed-cleanup
    (call-with-select-portal-test
     (lambda (stream)
       (declare (ignore stream))
       (let ((wal (symbol-function 'wal-commit-transaction))
             (clog (symbol-function 'clog-set))
             (release (symbol-function 'release-xid)))
         (unwind-protect
              (dolist (wal-ready '(nil t))
                (dolist (phase '(:before :clog :storage :success))
                  (let* ((*wal-ready* wal-ready)
                         (settings (make-hash-table :test #'equal))
                         (committed-p (and (not (eq phase :before))
                                           (or wal-ready (not (eq phase :clog)))))
                         (released nil))
                    (setf (backend-xid *backend*) 777
                          (backend-settings-transaction-start *backend*) settings
                          (symbol-function 'release-xid)
                          (lambda (xid &optional backend)
                            (declare (ignore backend))
                            (rove:ok (= xid 777))
                            (setf released t))
                          (symbol-function 'clog-set)
                          (lambda (&rest arguments)
                            (declare (ignore arguments))
                            (when (eq phase :clog) (error "CLOG publication failure")))
                          (symbol-function 'wal-commit-transaction)
                          (lambda (xid after &key logical-changes terminal-durable-function source-id accepted-function
                                               local-durability)
                            (declare (ignore logical-changes))
                            (rove:ok (eq :flush local-durability))
                            (when (eq phase :before) (error "before durable terminal"))
                            (when (and *wal-ready* terminal-durable-function)
                              (funcall terminal-durable-function 140))
                            (when *wal-ready* (clog-set xid +clog-committed+))
                            (funcall after (when *wal-ready* 140))
                            (when (eq phase :storage) (error "storage apply failure"))
                            (complete-test-commit-receipt xid source-id (when *wal-ready* 140)
                                                          accepted-function)))
                    (let ((failed (handler-case (progn (commit-transaction) nil)
                                    (error () t))))
                      (rove:ok (eql failed (not (eq phase :success)))))
                    (rove:ok (eql released (not (null committed-p))))
                    (if committed-p
                        (progn
                          (rove:ok (null (backend-xid *backend*)))
                          (rove:ok (null (backend-settings-transaction-start *backend*))
                                   "irreversible commit retires rollback settings"))
                        (progn
                          (rove:ok (= (backend-xid *backend*) 777))
                          (rove:ok (eq (backend-settings-transaction-start *backend*) settings))))
                    (setf (backend-xid *backend*) nil
                          (backend-settings-transaction-start *backend*) nil))))
           (setf (symbol-function 'wal-commit-transaction) wal
                 (symbol-function 'clog-set) clog
                 (symbol-function 'release-xid) release
                 (backend-xid *backend*) nil
                 (backend-settings-transaction-start *backend*) nil))))))

(rove:deftest commit-nonlocal-publication-exits-fail-stop
    (call-with-select-portal-test
     (lambda (stream)
       (declare (ignore stream))
       (let* ((directory (merge-pathnames
                          (format nil "pg-commit-exit-~d-~d/" (sb-posix:getpid) (random 1000000))
                          (uiop:temporary-directory)))
              (*query-temp-directory* directory)
              (*pgdata* (merge-pathnames "data/" directory))
              (*clog-stream* nil)
              (*wal-pending-page-publication-tail* nil)
              (*wal-ready* t)
              (*wal-pending-page-publication* nil)
              (*wal-output-stream* nil)
              (*wal-dirty-store* nil)
              (*wal-page-cache* (make-hash-table :test #'equal))
              (*wal-page-cache-xids* (make-hash-table :test #'equal))
              (names '(wal-append-running-xacts-under-lock wal-append-batch-start
                       wal-append-record wal-flush wal-slot-record-xid-commit-under-wal-lock
                       wal-primary-apply-page-spool wal-fail-stop clog-set clog-complete-reserved-commit-under-wal-lock release-xid))
              (saved (mapcar (lambda (name) (cons name (symbol-function name))) names)))
         (ensure-directories-exist *pgdata*)
         (clog-init :initialize t)
         (unwind-protect
              (dolist (phase '(:flush :slot :clog :apply :release))
                (let ((*wal-poisoned* nil)
                      (*clog-pending-commits* (make-hash-table :test #'eql))
                      (*wal-end-lsn* 100)
                      (*wal-durable-lsn* 100)
                      (statuses nil)
                      (released nil)
                      (fenced nil))
                  (setf (backend-frontend-output-suppressed-reason *backend*) nil
                        (backend-xid *backend*) 777
                        (backend-settings-transaction-start *backend*) (make-hash-table)
                        (symbol-function 'wal-append-running-xacts-under-lock)
                        (lambda (xid) (declare (ignore xid)))
                        (symbol-function 'wal-append-batch-start) (lambda () 100)
                        (symbol-function 'wal-append-record)
                        (lambda (&rest arguments)
                          (declare (ignore arguments))
                          (setf *wal-end-lsn* 140))
                        (symbol-function 'wal-flush)
                        (lambda ()
                          (when (eq phase :flush) (throw 'publication-exit :escaped))
                          (setf *wal-durable-lsn* *wal-end-lsn*))
                        (symbol-function 'wal-slot-record-xid-commit-under-wal-lock)
                        (lambda (&rest arguments)
                          (declare (ignore arguments))
                          (when (eq phase :slot) (throw 'publication-exit :escaped)))
                        (symbol-function 'clog-complete-reserved-commit-under-wal-lock)
                        (lambda (completion owner &key fsync)
                          (declare (ignore owner fsync))
                          (let ((xid (clog-commit-tag-xid (clog-commit-completion-tag completion))))
                            (unless (eq :materialized (clog-commit-completion-state completion))
                              (clog-set xid +clog-committed+)
                              (remhash (xid32-of xid) *clog-pending-commits*)
                              (setf (clog-commit-completion-state completion) :materialized))))
                        (symbol-function 'clog-set)
                        (lambda (xid status &key fsync)
                          (declare (ignore xid fsync))
                          (push status statuses)
                          (when (eq phase :clog) (throw 'publication-exit :escaped)))
                        (symbol-function 'wal-primary-apply-page-spool)
                        (lambda (&rest arguments)
                          (declare (ignore arguments))
                          (when (eq phase :apply) (throw 'publication-exit :escaped)))
                        (symbol-function 'release-xid)
                        (lambda (&rest arguments)
                          (declare (ignore arguments))
                          (setf released t)
                          (when (eq phase :release) (throw 'publication-exit :escaped)))
                        (symbol-function 'wal-fail-stop)
                        (lambda (condition)
                          (rove:ok (not (sb-thread:holding-mutex-p *wal-lock*))
                                   "publication fencing runs after releasing WAL")
                          (setf *wal-poisoned* t fenced t)
                          (error condition)))
                  (rove:ok
                   (eq :failed
                       (handler-case
                           (catch 'publication-exit (commit-transaction) :success)
                         (error () :failed)))
                   "a nonlocal publication exit becomes fail-stop, never success")
                  (rove:ok fenced)
                  (rove:ok (backend-frontend-output-suppressed-reason *backend*)
                           "fail-stop suppresses output even before the durable observer")
                  (rove:ok *wal-poisoned*)
                  (rove:ok released)
                  (rove:ok (null (backend-xid *backend*)))
                  (rove:ok (null (backend-settings-transaction-start *backend*)))
                  (rove:ok (not (member +clog-aborted+ statuses))
                           "indeterminate durability must not publish an abort")
                  (rove:ok (eql (eq phase :release)
                                (null *wal-pending-page-publication*))
                           "only a fully drained publication releases its owner")
                  (dispose-page-publication-test-owner *wal-pending-page-publication*)))
           (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry)))
           (dispose-page-publication-test-owner *wal-pending-page-publication*)
           (setf (backend-xid *backend*) nil
                 (backend-settings-transaction-start *backend*) nil)
           (when *clog-stream* (close *clog-stream*))
           (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))))

(rove:deftest committed-cleanup-preserves-first-error
    (let* ((backend (make-backend :xid 777))
           (original (make-condition 'simple-error :format-control "release failed"))
           (names '(release-xid finish-backend-transaction wal-fail-stop))
           (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
           (attempted nil)
           (fenced nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'release-xid)
                   (lambda (&rest arguments) (declare (ignore arguments)) (error original))
                   (symbol-function 'finish-backend-transaction)
                   (lambda (owner committed-p)
                     (rove:ok (eq owner backend))
                     (rove:ok committed-p)
                     (setf attempted t)
                     (error "secondary cleanup failure"))
                   (symbol-function 'wal-fail-stop)
                   (lambda (condition)
                     (rove:ok (not (sb-thread:holding-mutex-p *wal-lock*)))
                     (setf fenced condition)
                     (error condition)))
             (rove:ok (eq original
                          (handler-case (finish-committed-transaction backend 777)
                            (error (condition) condition))))
             (rove:ok attempted)
             (rove:ok (eq fenced original)
                      "cleanup failure must not replace the original release error"))
        (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry))))))

(rove:deftest transaction-wal-obligations-own-source-and-survive-detachment
    (let* ((*backend* (make-backend :state :in-progress :read-only nil))
           (*sync-replication-state* (make-sync-replication-state :source-id :first))
           (other (make-backend :state :in-progress :read-only nil)))
      (multiple-value-bind (context source) (prepare-backend-wal-obligation *backend*)
        (record-transaction-wal-boundary context source 80 t)
        (record-transaction-wal-boundary context source 60 t)
        (record-transaction-wal-boundary context source 100 nil)
        (rove:ok (= 80 (transaction-wal-obligation-catalog-end context)))
        (rove:ok (= 100 (transaction-wal-obligation-user-end context)))
        (rove:ok (null (backend-wal-obligation other)))
        (record-transaction-wal-boundary context source nil t)
        (rove:ok (= 80 (transaction-wal-obligation-catalog-end context)))
        (record-transaction-wal-boundary context :second 999 t)
        (record-transaction-wal-boundary context source 1000 nil)
        (rove:ok (transaction-wal-obligation-source-changed-p context))
        (rove:ok (= 80 (transaction-wal-obligation-catalog-end context)))
        (rove:ok (= 100 (transaction-wal-obligation-user-end context)))
        (let ((empty (prepare-backend-wal-obligation other)))
          (setf (sync-replication-state-source-id *sync-replication-state*) :replacement)
          (multiple-value-bind (again captured) (prepare-backend-wal-obligation other)
            (rove:ok (eq empty again))
            (record-transaction-wal-boundary again captured 7 t)
            (rove:ok (eq :replacement (transaction-wal-obligation-source-id again)))
            (rove:ok (not (transaction-wal-obligation-source-changed-p again)))))
        (reset-backend-transaction *backend*)
        (rove:ok (null (backend-wal-obligation *backend*)))
        (rove:ok (= 80 (transaction-wal-obligation-catalog-end context)))
        (rove:ok (not (eq context (prepare-backend-wal-obligation *backend*)))))))

(rove:deftest commit-captures-own-terminal-and-ignores-empty-preparation
    (let ((wal (symbol-function 'wal-commit-transaction))
          (clog (symbol-function 'clog-set))
          (release (symbol-function 'release-xid))
          (*wal-ready* t)
          (*wal-poisoned* nil)
          (*wal-end-lsn* 100)
          (*sync-replication-state* (make-sync-replication-state :source-id :own)))
      (unwind-protect
           (progn
             (setf (symbol-function 'clog-set)
                   (lambda (&rest arguments) (declare (ignore arguments)))
                   (symbol-function 'release-xid)
                   (lambda (&rest arguments) (declare (ignore arguments)))
                   (symbol-function 'wal-commit-transaction)
                   (lambda (xid after &key logical-changes terminal-durable-function source-id accepted-function
                                        local-durability)
                     (declare (ignore logical-changes))
                     (rove:ok (eq :flush local-durability))
                     (rove:ok (eq :own source-id))
                     (funcall terminal-durable-function 140)
                     (funcall after 140)
                     (setf *wal-end-lsn* 999)
                     (complete-test-commit-receipt xid source-id 140 accepted-function)))
             (dolist (writes '(nil t))
               (let* ((*backend* (make-backend :xid 777 :state :in-progress :read-only nil
                                               :dirty-relations (when writes '(123))))
                      (context (prepare-backend-wal-obligation *backend*)))
                 (setf (gethash "synchronous_commit" (backend-settings *backend*)) "on")
                 (rove:ok (eql writes (not (null (backend-own-wal-effects-p *backend*)))))
                 (commit-transaction)
                 (rove:ok (null (backend-wal-obligation *backend*)))
                 (rove:ok (eql (if writes 140 nil)
                               (transaction-wal-obligation-user-end context)))
                 (rove:ok (null (transaction-wal-obligation-catalog-end context)))
                 (rove:ok (eql (if writes :own nil)
                               (transaction-wal-obligation-source-id context))))))
        (setf (symbol-function 'wal-commit-transaction) wal
              (symbol-function 'clog-set) clog
              (symbol-function 'release-xid) release))))

(defun commit-policy-test-boundary-result (ddl-p xid-p &optional requested-policy)
  (let* ((*backend* (make-backend :xid (when xid-p 777) :state :in-progress
                                  :dirty-relations (when xid-p '(99))))
         (*wal-ready* t) (*wal-poisoned* nil)
         (*sync-replication-state* (make-sync-replication-state :source-id :policy-source))
         (names '(wal-commit-transaction clog-set release-xid wait-for-committed-wal-obligation synchronous-commit-policy))
         (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
         (local nil) (remote :not-called) (end nil) (captured nil))
    (unwind-protect
         (progn
           (setf (gethash "synchronous_commit" (backend-settings *backend*)) "remote_apply")
           (when (and requested-policy (not ddl-p))
             (setf (symbol-function 'synchronous-commit-policy) (lambda () requested-policy)
                   captured requested-policy))
           (when ddl-p
             (prepare-backend-final-ddl *backend*)
             (let ((context (backend-wal-obligation *backend*)))
               (when requested-policy
                 (setf (transaction-wal-obligation-ddl-policy context) requested-policy))
               (setf captured (transaction-wal-obligation-ddl-policy context))
               (record-final-ddl-wal-boundary context :policy-source 80))
             (session-set-synchronous-commit "local"))
           (setf (symbol-function 'clog-set)
                 (lambda (&rest arguments) (declare (ignore arguments)))
                 (symbol-function 'release-xid)
                 (lambda (&rest arguments) (declare (ignore arguments)))
                 (symbol-function 'wal-commit-transaction)
                 (lambda (xid after &key logical-changes terminal-durable-function
                                      source-id accepted-function local-durability)
                   (declare (ignore logical-changes))
                   (setf local local-durability)
                   (session-set-synchronous-commit "local")
                   (funcall terminal-durable-function 140)
                   (funcall after 140)
                   (complete-test-commit-receipt xid source-id 140 accepted-function))
                 (symbol-function 'wait-for-committed-wal-obligation)
                 (lambda (backend obligation mode &optional terminal)
                   (declare (ignore backend))
                   (setf remote mode
                         end (or terminal (transaction-wal-obligation-user-end obligation)))
                   :acknowledged))
           (commit-transaction)
           (list local remote end captured (backend-state *backend*)))
      (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry)))
      (setf (backend-xid *backend*) nil))))

(rove:deftest commit-policy-is-captured-before-publication-and-final-ddl
    (dolist (case '((nil t) (t t) (t nil)))
      (destructuring-bind (ddl-p xid-p) case
        (destructuring-bind (local remote end captured state)
            (commit-policy-test-boundary-result ddl-p xid-p)
          (rove:ok (eql (when xid-p :flush) local))
          (rove:ok (eq :apply remote))
          (rove:ok (= (if xid-p 140 80) end))
          (when ddl-p
            (rove:ok (eq :flush (commit-policy-local-durability captured)))
            (rove:ok (eq :apply (commit-policy-remote-wait captured))))
          (rove:ok (eq :idle state))))))

(rove:deftest final-ddl-forces-local-flush-without-adding-a-remote-wait
    (dolist (xid-p '(nil t))
      (let ((requested (%make-commit-policy :async nil)))
        (destructuring-bind (local remote end captured state)
            (commit-policy-test-boundary-result t xid-p requested)
          (declare (ignore end))
          (rove:ok (eq requested captured))
          (rove:ok (eq :async (commit-policy-local-durability requested)))
          (rove:ok (eql (when xid-p :flush) local))
          (rove:ok (null remote))
          (rove:ok (eq :idle state))))))

(rove:deftest remote-wait-forces-local-flush-for-an-internal-async-request
    (let ((requested (%make-commit-policy :async :apply)))
      (destructuring-bind (local remote end captured state)
          (commit-policy-test-boundary-result nil t requested)
        (rove:ok (eq :flush local))
        (rove:ok (eq :apply remote))
        (rove:ok (= 140 end))
        (rove:ok (eq requested captured))
        (rove:ok (eq :async (commit-policy-local-durability captured)))
        (rove:ok (eq :idle state)))))

(rove:deftest wal-commit-rejects-unsupported-local-policy-before-publication
    (dolist (ready-p '(nil t))
      (let ((*wal-ready* ready-p) (*wal-poisoned* nil)
                                  (*wal-end-lsn* 123) (called nil))
        (dolist (mode '(:invalid nil))
          (rove:ok
           (signals-sqlstate-p "XX000" (wal-commit-transaction 777 (lambda (end) (declare (ignore end)) (setf called t))
                                                               :source-id :policy-source
                                                               :local-durability mode
                                                               :terminal-durable-function (lambda (end)
                                                                                            (declare (ignore end))
                                                                                            (setf called t))
                                                               :accepted-function (lambda (receipt)
                                                                                    (declare (ignore receipt))
                                                                                    (setf called t)))))
          (rove:ok (not called))
          (rove:ok (= 123 *wal-end-lsn*))
          (rove:ok (not *wal-poisoned*))))))

(rove:deftest commit-receipt-validates-acceptance-without-inventing-wal-proof
    (dolist (case '((t 140 140 t) (nil nil nil nil)))
      (destructuring-bind (wal-ready-p end durable-end proof) case
        (let ((receipt (%make-wal-commit-receipt 44 :source-a end proof)))
          (rove:ok (eq receipt
                       (validate-wal-commit-receipt
                        receipt receipt 44 :source-a end durable-end wal-ready-p)))))))

(rove:deftest async-receipt-distinguishes-acceptance-from-durability
    (dolist (case '((:async nil nil t) (:async t 140 t)
                    (:flush t 140 t) (:flush nil nil nil)
                    (:async nil 140 nil) (:async t nil nil)
                    (:unknown nil nil nil)))
      (destructuring-bind (requirement proof durable-end valid-p) case
        (let* ((receipt (%make-wal-commit-receipt 44 :source-a 140 proof))
               (result
                 (handler-case
                     (eq receipt
                         (validate-wal-commit-receipt
                          receipt receipt 44 :source-a 140 durable-end t requirement))
                   (pg-error (condition)
                     (assert (fatal-error-p condition))
                     nil))))
          (rove:ok (eql valid-p result))))))

(rove:deftest commit-receipt-rejects-missing-and-inconsistent-facts
    (dolist (fault '(:missing :different-object :xid :source :end :proof :missing-durability :bad-terminal :absent-flush))
      (let* ((receipt (%make-wal-commit-receipt
                       (if (eq fault :xid) 45 44) (if (eq fault :source) :source-b :source-a)
                       (case fault (:end 141) (:bad-terminal 0) (t 140))
                       (not (member fault '(:proof :absent-flush)))))
             (accepted receipt)
             (returned (case fault (:missing nil)
                             (:different-object (%make-wal-commit-receipt 44 :source-a 140 t))
                             (t receipt)))
             (end (if (eq fault :bad-terminal) 0 140))
             (durable-end (case fault ((:missing-durability :absent-flush) nil) (:bad-terminal 0) (t 140))))
        (rove:ok (handler-case
                     (progn (validate-wal-commit-receipt returned accepted 44 :source-a end durable-end t) nil)
                   (pg-error (condition) (fatal-error-p condition)))))))

(rove:deftest commit-receipt-failure-closes-output-and-finishes-committed-cleanup
    (dolist (fault '(:missing :wrong-source :nonlocal :missing-durable-callback))
      (call-with-select-portal-test
       (lambda (stream)
         (let* ((*wal-ready* t) (*wal-poisoned* nil)
                                (names '(wal-commit-transaction clog-set release-xid validate-wal-commit-receipt))
                                (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
                                (validate (symbol-function 'validate-wal-commit-receipt))
                                (committed nil) (released nil) (outcome nil))
           (unwind-protect
                (progn
                  (setf (backend-stream *backend*) stream
                        (backend-xid *backend*) 777
                        (backend-dirty-relations *backend*) '(999)
                        (symbol-function 'clog-set)
                        (lambda (xid status &key fsync)
                          (declare (ignore xid fsync))
                          (setf committed (= status +clog-committed+)))
                        (symbol-function 'release-xid)
                        (lambda (&rest arguments) (declare (ignore arguments)) (setf released t))
                        (symbol-function 'validate-wal-commit-receipt)
                        (lambda (&rest arguments)
                          (when (eq fault :nonlocal) (throw 'receipt-check-exit :escaped))
                          (apply validate arguments))
                        (symbol-function 'wal-commit-transaction)
                        (lambda (xid after &key logical-changes terminal-durable-function source-id accepted-function
                                             local-durability)
                          (declare (ignore logical-changes))
                          (rove:ok (eq :flush local-durability))
                          (unless (eq fault :missing-durable-callback)
                            (funcall terminal-durable-function 140))
                          (when *wal-ready* (clog-set xid +clog-committed+))
                          (funcall after 140)
                          (let ((receipt (%make-wal-commit-receipt
                                          xid (if (eq fault :wrong-source) :wrong-source source-id) 140
                                          (not (eq fault :missing-durable-callback)))))
                            (funcall accepted-function receipt)
                            (values 140 (unless (eq fault :missing) receipt)))))
                  (setf outcome (handler-case
                                    (catch 'receipt-check-exit (commit-transaction) :returned)
                                  (pg-error (condition) (if (fatal-error-p condition) :fatal :ordinary-error))))
                  (rove:ok (eq outcome (if (eq fault :nonlocal) :escaped :fatal)))
                  (rove:ok committed)
                  (rove:ok released)
                  (rove:ok (null (backend-xid *backend*)))
                  (rove:ok (eq :idle (backend-state *backend*)))
                  (rove:ok (null (backend-wal-obligation *backend*)))
                  (rove:ok (backend-frontend-output-suppressed-p stream))
                  (rove:ok (not *wal-poisoned*))
                  (send-command-complete stream "COMMIT")
                  (rove:ok (zerop (file-length stream))))
             (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry)))
             (setf (backend-xid *backend*) nil)))))))

(rove:deftest no-wal-acceptance-tail-failure-is-terminal-after-direct-commit
    (dolist (fault '(:error :nonlocal))
      (call-with-select-portal-test
       (lambda (stream)
         (let* ((*wal-ready* nil) (*wal-poisoned* nil)
                                  (wal (symbol-function 'wal-commit-transaction))
                                  (clog (symbol-function 'clog-set))
                                  (release (symbol-function 'release-xid))
                                  (committed nil) (released nil) (outcome nil))
           (unwind-protect
                (progn
                  (setf (backend-stream *backend*) stream
                        (backend-xid *backend*) 777
                        (symbol-function 'clog-set)
                        (lambda (xid status &key fsync)
                          (declare (ignore xid fsync))
                          (setf committed (= status +clog-committed+)))
                        (symbol-function 'release-xid)
                        (lambda (&rest arguments) (declare (ignore arguments)) (setf released t))
                        (symbol-function 'wal-commit-transaction)
                        (lambda (xid after &rest options)
                          (let ((accepted (getf options :accepted-function)))
                            (setf (getf options :accepted-function)
                                  (lambda (receipt)
                                    (funcall accepted receipt)
                                    (if (eq fault :error)
                                        (error "no-WAL acceptance failure")
                                        (throw 'no-wal-acceptance-exit :escaped))))
                            (apply wal xid after options))))
                  (setf outcome (handler-case
                                    (catch 'no-wal-acceptance-exit (commit-transaction) :returned)
                                  (error () :failed)))
                  (rove:ok (eq outcome (if (eq fault :error) :failed :escaped)))
                  (rove:ok committed)
                  (rove:ok released)
                  (rove:ok (null (backend-xid *backend*)))
                  (rove:ok (eq :idle (backend-state *backend*)))
                  (rove:ok (not *wal-poisoned*))
                  (rove:ok (backend-frontend-output-suppressed-p stream))
                  (send-command-complete stream "COMMIT")
                  (rove:ok (zerop (file-length stream))))
             (setf (symbol-function 'wal-commit-transaction) wal
                   (symbol-function 'clog-set) clog
                   (symbol-function 'release-xid) release
                   (backend-xid *backend*) nil)))))))

(rove:deftest catalog-save-records-only-active-backend-durable-ends
    (let* ((names '(catalog-compute-oldest-relfrozenxid catalog-image-bytes wal-commit-catalog
                    clog-get clog-set wal-publish-abort release-xid))
           (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
           (*physical-recovery-state* nil)
           (*logical-event-apply-id* nil)
           (*sync-replication-state* (make-sync-replication-state :source-id :catalog))
           (*catalog-durable-generation* 0)
           (*catalog-oldest-relfrozenxid* 3)
           (*wal-catalog-flush-generation* 0)
           (*wal-end-lsn* 0)
           (aborted nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'clog-get)
                   (lambda (xid) (declare (ignore xid)) +clog-in-progress+)
                   (symbol-function 'clog-set)
                   (lambda (xid status &key fsync)
                     (declare (ignore xid fsync))
                     (setf aborted (eql status +clog-aborted+)))
                   (symbol-function 'wal-publish-abort)
                   (lambda (xid &optional parent)
                     (setf aborted (and (eql xid 777) (null parent))))
                   (symbol-function 'release-xid)
                   (lambda (&rest arguments) (declare (ignore arguments)))
                   (symbol-function 'catalog-compute-oldest-relfrozenxid) (lambda () 3)
                   (symbol-function 'catalog-image-bytes) (constantly (string->bytes ""))
                   (symbol-function 'wal-commit-catalog)
                   (lambda (bytes writer &key relation-deletes logical-event on-record-appended on-durable xid)
                     (declare (ignore bytes writer relation-deletes logical-event on-record-appended))
                     (rove:ok (eql xid 0))
                     (incf *wal-catalog-flush-generation*)
                     (when on-durable (funcall on-durable (when *wal-ready* 60)))
                     (setf *wal-end-lsn* 999)
                     999))
             (dolist (ready '(nil t))
               (dolist (state '(:idle :in-progress))
                 (let* ((*wal-ready* ready)
                        (*backend* (make-backend :state state :xid 777 :read-only nil)))
                   (save-catalog)
                   (let ((context (backend-wal-obligation *backend*)))
                     (if (and ready (eq state :in-progress))
                         (progn
                           (rove:ok (= 60 (transaction-wal-obligation-catalog-end context)))
                           (rove:ok (eq :catalog (transaction-wal-obligation-source-id context)))
                           (rove:ok (null (transaction-wal-obligation-user-end context))))
                         (rove:ok (null context)))
                     (rove:ok (= 777 (backend-xid *backend*)))
                     (setf aborted nil)
                     (abort-transaction)
                     (rove:ok aborted)
                     (when context
                       (rove:ok (= 60 (transaction-wal-obligation-catalog-end context))))
                     (rove:ok (null (backend-wal-obligation *backend*))))))))
        (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry))))))

(cl-spec:defproperty transaction-wal-obligation-keeps-one-source
    ((first-end (range integer 1 1000))
     (second-end (range integer 1 1000))
     (switch (range integer 0 1)))
  (:about record-transaction-wal-boundary)
  (:trials (:normal 100))
  (let ((context (make-transaction-wal-obligation))
        (changed (= switch 1)))
    (record-transaction-wal-boundary context :first first-end t)
    (record-transaction-wal-boundary context (if changed :second :first) second-end t)
    (record-transaction-wal-boundary context :first 2000 nil)
    (and (= (if changed first-end (max first-end second-end))
            (transaction-wal-obligation-catalog-end context))
         (eql changed (transaction-wal-obligation-source-changed-p context))
         (eq :first (transaction-wal-obligation-source-id context))
         (eql (if changed nil 2000) (transaction-wal-obligation-user-end context)))))

(rove:deftest generated-transaction-wal-obligation-source-fence
    (unit-check-property 'transaction-wal-obligation-keeps-one-source))

(rove:deftest transaction-wal-effects-include-empty-private-replacements
    (let* ((backend (make-backend :xid 777 :state :in-progress :read-only nil))
           (other (make-backend))
           (*wal-page-cache* (make-hash-table :test #'equal))
           (replacements (make-hash-table :test #'equal)))
      (setf (gethash '(99 0 :main) *wal-page-cache*) #()
            (backend-relation-replacements other) replacements
            (gethash '(123 :main) replacements) (make-relation-replacement :relfilenode 123))
      (rove:ok (not (backend-own-wal-effects-p backend)))
      (let ((private (make-hash-table :test #'equal)))
        (setf (backend-relation-replacements backend) private)
        (rove:ok (not (backend-own-wal-effects-p backend)))
        (setf (gethash '(456 :main) private) (make-relation-replacement :relfilenode 456))
        (rove:ok (backend-own-wal-effects-p backend))
        (clrhash private))
      (setf (backend-logical-change-bytes backend) 1)
      (rove:ok (backend-own-wal-effects-p backend))))

(rove:deftest plpgsql-termination-unlinks-internal-savepoints
    (let* ((backend (make-backend))
           (outer (list (make-backend-savepoint :name "outer")))
           (entered (sb-thread:make-semaphore))
           (finish (sb-thread:make-semaphore))
           (thread
             (sb-thread:make-thread
              (lambda ()
                (let ((*backend* backend))
                  (setf (backend-thread backend) sb-thread:*current-thread*
                        (backend-savepoints backend) outer)
                  (handler-case
                      (call-with-plpgsql-subtransaction
                       (lambda ()
                         (call-with-plpgsql-subtransaction
                          (lambda ()
                            (assert (= 3 (length (backend-savepoints backend))))
                            (sb-thread:signal-semaphore entered)
                            (sb-thread:wait-on-semaphore finish :timeout 5)))))
                    (pg-error (condition)
                      (list (pg-error-sqlstate condition)
                            (pg-error-severity condition)
                            (eq outer (backend-savepoints backend))))))))))
      (unwind-protect
           (progn
             (assert (sb-thread:wait-on-semaphore entered :timeout 5))
             (terminate-backend backend)
             (rove:ok (equal '("57P01" "FATAL" t)
                             (sb-thread:join-thread thread :timeout 10))))
        (sb-thread:signal-semaphore finish))))

(rove:deftest backend-termination-is-visible-before-interrupt-delivery
    (let* ((backend (make-backend :thread sb-thread:*current-thread*))
           (*backend* nil)
           (pending-reader (lambda () (backend-termination-pending backend)))
           (unexpected nil))
      (setf unexpected
            (handler-case
                (sb-sys:without-interrupts
                  (terminate-backend backend)
                  (rove:ok (funcall pending-reader)
                           "masked code sees termination before queued delivery")
                  (unwind-protect
                       (progn
                         (begin-backend-query-execution backend)
                         (rove:ok (funcall pending-reader)))
                    (end-backend-query-execution backend))
                  (rove:ok (funcall pending-reader)
                           "query cleanup does not consume pending termination")
                  (let ((*backend* backend))
                    (setf (backend-statement-deadline backend) 0
                          (backend-cancel-pending backend) t)
                    (let ((condition (handler-case (progn (check-for-interrupts) nil)
                                       (pg-error (condition) condition))))
                      (rove:ok (typep condition 'pg-error))
                      (rove:ok (equal "57P01" (pg-error-sqlstate condition)))
                      (rove:ok (equal "FATAL" (pg-error-severity condition))))
                    (rove:ok (not (funcall pending-reader))
                             "the target consumes termination when delivering FATAL"))
                  nil)
              (pg-error (condition) condition)))
      (rove:ok (null unexpected)
               "the queued interrupt does not deliver a second FATAL")))

(rove:deftest backend-interrupt-check-preserves-latched-failure-priority
    (let* ((*backend* (make-backend :termination-pending t :cancel-pending t
                                    :statement-deadline 0
                                    :frontend-output-suppressed-reason :unconfirmed))
           (*physical-slot-cold-cleanup-owner* *backend*))
      (flet ((sqlstate ()
               (handler-case (progn (check-for-interrupts) nil)
                 (pg-error (condition) (pg-error-sqlstate condition)))))
        (rove:ok (null (sqlstate)) "cold cleanup retains the pending interrupts")
        (let ((*physical-slot-cold-cleanup-owner* nil))
          (setf (backend-wal-failure *backend*) (make-condition 'simple-error))
          (rove:ok (null (sqlstate)) "a latched WAL failure takes precedence")
          (setf (backend-wal-failure *backend*) nil)
          (rove:ok (equal "08006" (sqlstate)) "frontend suppression takes precedence")
          (rove:ok (backend-termination-pending *backend*))
          (rove:ok (backend-cancel-pending *backend*))))))

(rove:deftest backend-termination-is-checked-before-reload-admission
    (dolist (entry '(wait-for-live-operation-admission try-enter-live-operation))
      (let* ((*backend* (make-backend :termination-pending t))
             (*live-operation-admission-open* nil)
             (*live-operation-drain-open* nil)
             (*live-operation-terminal-shutdown* nil)
             (*live-operation-check-cancel-p* t)
             (*live-operation-count* 0)
             (*live-operation-backend-counts* (make-hash-table :test #'eq)))
        (let ((condition (handler-case (progn (funcall entry nil *backend*) nil)
                           (pg-error (condition) condition))))
          (rove:ok (typep condition 'pg-error))
          (rove:ok (equal "57P01" (pg-error-sqlstate condition)))
          (rove:ok (equal "FATAL" (pg-error-severity condition))))
        (rove:ok (null (backend-termination-pending *backend*)))
        (rove:ok (zerop *live-operation-count*))
        (rove:ok (zerop (hash-table-count *live-operation-backend-counts*)))))
  (let* ((*backend* (make-backend :termination-pending t))
         (*live-operation-admission-open* t)
         (*live-operation-terminal-shutdown* nil)
         (*live-operation-check-cancel-p* nil))
    (wait-for-live-operation-admission nil *backend*)
    (rove:ok (backend-termination-pending *backend*)
             "cleanup admission defers delivery without consuming termination")))

(cl-spec:defproperty dispatch-preserves-results-and-releases-credit
    ((first (range integer -100 100)) (second (range integer -100 100)))
  (:about begin-backend-query-execution end-backend-query-execution)
  (:trials (:normal 50))
  (let ((*backend* (make-backend))
        (*live-operation-count* 0)
        (*live-operation-depth* 0)
        (*live-operation-admission-open* t)
        (*live-operation-backend-counts* (make-hash-table :test #'eq)))
    (let ((result (multiple-value-list
                   (catch 'dispatch-exit
                     (with-backend-query-execution (:cleanup :dispatch)
                       (assert (and (backend-executing *backend*)
                                    (backend-active-query-generation *backend*)
                                    (= 1 *live-operation-count*)))
                       (when (oddp first)
                         (throw 'dispatch-exit (values first second)))
                       (values first second))))))
      (and (equal result (list first second))
           (not (backend-executing *backend*))
           (zerop *live-operation-count*)
           (zerop (hash-table-count *live-operation-backend-counts*))
           (= 1 (backend-query-generation *backend*))))))

(cl-spec:defproperty frontend-credit-survives-transfer
    ((value (range integer -100 100)))
  (:about try-enter-frontend-frame adopt-frontend-frame-locked release-live-operation-credit)
  (:trials (:normal 50))
  (let* ((*backend-mutex-spins* 1)
         (*backend* (make-backend :thread sb-thread:*current-thread* :frame-registered-p t))
         (*live-operation-count* 0)
         (*live-operation-depth* 0)
         (*live-operation-admission-open* t)
         (*live-operation-backend-counts* (make-hash-table :test #'eq))
         (token nil))
    (let ((result (catch 'exit
                    (with-backend-query-execution (:cleanup :dispatch)
                      (setf token *live-operation-current-token*)
                      (assert (and (eq token (backend-frame-token *backend*))
                                   (zerop *live-operation-count*)))
                      (when (oddp value)
                        (with-live-operation-lock
                          (sb-thread:with-mutex ((backend-frame-lock *backend*))
                            (adopt-frontend-frame-locked *backend*)
                            (adopt-frontend-frame-locked *backend*)))
                        (assert (= 1 *live-operation-count*)))
                      (when (minusp value) (throw 'exit value))
                      value))))
      (and (= result value) (eq :released (live-operation-token-state token))
           (null (backend-frame-token *backend*)) (not (backend-executing *backend*))
           (zerop *live-operation-count*) (zerop (hash-table-count *live-operation-backend-counts*))
           (= 1 (backend-query-generation *backend*))))))

(rove:deftest reload-adopts-an-executing-frontend-frame
    (let* ((*backend-mutex-spins* 1)
           (*backend* (make-backend :thread sb-thread:*current-thread* :frame-registered-p t))
           (target *backend*)
           (waiting (sb-thread:make-semaphore :count 0))
           (closer nil))
      (unwind-protect
           (with-backend-query-execution (:cleanup :dispatch)
             (rove:ok (eq (backend-frame-token target) *live-operation-current-token*))
             (setf closer
                   (sb-thread:make-thread
                    (lambda ()
                      (let ((*backend-registry* (make-hash-table))
                            (*live-operation-drain-cancel-check*
                              (lambda () (sb-thread:signal-semaphore waiting))))
                        (setf (gethash 0 *backend-registry*) target)
                        (with-live-operation-quiescence ()
                                                        (and (not (backend-executing target))
                                                             (not (gethash target *live-operation-backend-counts*))))))
                    :name "frontend frame drain"))
             (rove:ok (sb-thread:wait-on-semaphore waiting :timeout 5))
             (with-live-operation-lock
               (rove:ok (not *live-operation-admission-open*))
               (rove:ok (member target *live-operation-drain-backends*))
               (rove:ok (null (backend-frame-token target)))
               (rove:ok (eql 1 (gethash target *live-operation-backend-counts*)))))
        (when closer (rove:ok (sb-thread:join-thread closer :timeout 5))))
      (rove:ok *live-operation-admission-open*)))

(rove:deftest frontend-frame-credit-lifecycle
    (unit-check-property 'frontend-credit-survives-transfer)
  (let* ((*backend-mutex-spins* 1)
         (*backend* (make-backend :thread sb-thread:*current-thread* :frame-registered-p t))
         (*backend-registry* (make-hash-table))
         (*live-operation-count* 0)
         (*live-operation-depth* 0)
         (*live-operation-admission-open* t)
         (*live-operation-backend-counts* (make-hash-table :test #'eq))
         (*live-operation-parked* (make-hash-table :test #'eq))
         (*live-operation-park-generation* 0))
    (setf (gethash 0 *backend-registry*) *backend*)
    (with-backend-query-execution (:cleanup :dispatch)
      (rove:ok (eq *live-operation-current-token* (backend-frame-token *backend*)))
      (call-with-live-operation-parked
       (lambda ()
         (rove:ok (null (backend-frame-token *backend*)))
         (rove:ok (zerop *live-operation-count*))
         (rove:ok (= 1 (live-operation-parked-count)))))
      (rove:ok (= 1 *live-operation-count*)))
    (rove:ok (zerop *live-operation-count*))
    (with-backend-query-execution (:cleanup :dispatch)
      ;; Simulate a closer interrupted at its first wait after the census.
      (let ((*live-operation-depth* 0)
            (*live-operation-drain-cancel-check* (lambda () (throw 'drain :waiting))))
        (rove:ok (eq :waiting (catch 'drain (close-live-operation-admission :test)))))
      (rove:ok *live-operation-admission-open*)
      (rove:ok (null (backend-frame-token *backend*)))
      (rove:ok (= 1 (gethash *backend* *live-operation-backend-counts*))))
    (rove:ok (zerop *live-operation-count*))
    (let ((*live-operation-admission-open* nil)
          (*live-operation-shutdown-drain-open* t)
          (*live-operation-shutdown-drain-check* (lambda () (error "unlocked shutdown predicate"))))
      (rove:ok (not (try-enter-frontend-frame *backend* (make-live-operation-token))))
      (rove:ok (= 2 (backend-query-generation *backend*))))))

(rove:deftest query-dispatch-cleanup-uses-active-credit-or-fallback
    (unit-check-property 'dispatch-preserves-results-and-releases-credit)
  (dolist (mode '(:normal :termination :cleanup-failure))
    (let* ((*backend* (make-backend :termination-pending (eq mode :termination)))
           (*live-operation-count* 0)
           (*live-operation-depth* 0)
           (*live-operation-admission-open* t)
           (*live-operation-backend-counts* (make-hash-table :test #'eq))
           (end (symbol-function 'end-backend-query-execution))
           (body-token nil)
           (cleanup-tokens nil)
           (outcome nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'end-backend-query-execution)
                   (lambda (backend)
                     (push *live-operation-current-token* cleanup-tokens)
                     (when (and (eq mode :cleanup-failure) (null (cdr cleanup-tokens)))
                       (throw 'cleanup-exit :injected))
                     (funcall end backend)))
             (setf outcome
                   (catch 'cleanup-exit
                     (handler-case
                         (with-backend-query-execution (:cleanup :dispatch)
                           (setf body-token *live-operation-current-token*)
                           :returned)
                       (pg-error (condition) (pg-error-sqlstate condition))))))
        (setf (symbol-function 'end-backend-query-execution) end))
      (rove:ok (not (backend-executing *backend*)))
      (rove:ok (= 1 (backend-query-generation *backend*)))
      (rove:ok (zerop *live-operation-count*))
      (rove:ok (every (lambda (token) (and token (eq :released (live-operation-token-state token))))
                      cleanup-tokens))
      (ecase mode
        (:normal
         (rove:ok (eq :returned outcome))
         (rove:ok (equal cleanup-tokens (list body-token))))
        (:termination
         (rove:ok (equal "57P01" outcome))
         (rove:ok (null body-token))
         (rove:ok (= 1 (length cleanup-tokens))))
        (:cleanup-failure
         (rove:ok (eq :injected outcome))
         (rove:ok (= 2 (length cleanup-tokens)))
         (rove:ok (eq body-token (second cleanup-tokens)))
         (rove:ok (not (eq body-token (first cleanup-tokens)))))))))

(rove:deftest query-dispatch-preserves-cancel-on-admission-retry
    (let* ((*backend* (make-backend :cancel-pending t))
           (*live-operation-count* 0)
           (*live-operation-depth* 0)
           (*live-operation-backend-counts* (make-hash-table :test #'eq))
           (*live-operation-admission-open* nil)
           (*live-operation-terminal-shutdown* nil)
           (*live-operation-drain-open* nil)
           (*live-operation-shutdown-drain-open* t)
           (*live-operation-admission-wait-hook* (lambda () (error "unexpected sleep")))
           (checks 0)
           (published nil)
           ;; Reject the first attempt. On the waiter's recheck, reopen the
           ;; gate and cancel the published generation just before the retry.
           (*live-operation-shutdown-drain-check*
             (lambda ()
               (case (incf checks)
                 (1 (setf published (backend-active-query-generation *backend*)) nil)
                 (2 (setf *live-operation-admission-open* t
                          (backend-cancel-pending *backend*) t))))))
      (let ((result (handler-case
                        (with-backend-query-execution (:cleanup :dispatch) :entered)
                      (pg-error (condition) (pg-error-sqlstate condition)))))
        (rove:ok (equal "57014" result))
        (rove:ok (eql 1 published))
        (rove:ok (= 2 checks))
        (rove:ok (= 1 (backend-query-generation *backend*)))
        (rove:ok (not (backend-executing *backend*)))
        (rove:ok (not (backend-cancel-pending *backend*)))
        (rove:ok (zerop *live-operation-count*))
        (rove:ok (zerop (hash-table-count *live-operation-backend-counts*))))))

(defun request-empty-registry-shutdown ()
  "Exercise the shutdown broadcast with no backend to interrupt individually."
  (let ((*managed-worker-slots* nil)
        (*managed-worker-registration-closed-p* nil)
        (*wal-ready* nil)
        (*wal-sender-shutdown-plan* nil)
        (*shutdown* +no-shutdown+)
        (*backend-registry* (make-hash-table))
        (*n-connections* 1)
        (*error-output* (make-string-output-stream)))
    (process-shutdown-request +fast-shutdown+)))

(defun exercise-connection-exit-wait (mode)
  "Put the connection at the reload gate before requesting termination."
  (let* ((backend (unless (eq mode :unregistered) (make-backend :pid 987052)))
         (waiting (sb-thread:make-semaphore))
         (gate (sb-thread:make-mutex))
         (cv (sb-thread:make-waitqueue))
         (reopened (sb-thread:make-semaphore))
         (observed nil)
         (actor
           (sb-thread:make-thread
            (lambda ()
              (let* ((*live-operation-lock* gate)
                     (*live-operation-cv* cv)
                     (*live-operation-admission-open* nil)
                     (*live-operation-drain-open* nil)
                     (*live-operation-terminal-shutdown* nil)
                     (*live-operation-count* 0)
                     (*live-operation-backend-counts* (make-hash-table :test #'eq))
                     (*live-operation-cleanup-backends* nil)
                     (*live-operation-depth* 0)
                     (*backend-registry* (make-hash-table))
                     (*n-backends* 0)
                     (*n-connections* 3)
                     (*shutdown* 0)
                     (*shutdown-abandoned-backends* nil)
                     (*backend* backend)
                     (out (make-string-output-stream))
                     (*live-operation-admission-wait-hook*
                       (lambda ()
                         ;; The driver cannot take the gate mutex to terminate us
                         ;; until CONDITION-WAIT has actually released it.
                         (unless (eq mode :admin)
                           (setf *shutdown* +fast-shutdown+))
                         (sb-thread:signal-semaphore waiting))))
                (when backend
                  (setf (backend-thread backend) sb-thread:*current-thread*)
                  (register-backend backend))
                (handler-case
                    (progn
                      (when (eq mode :transaction)
                        (setf (backend-xid backend) 456)
                        (let ((*exiting-backend* backend))
                          (retire-connection-transaction)))
                      (finish-backend-connection backend nil out)
                      (list :connections *n-connections*
                            :retired (and (zerop *n-backends*) (zerop (hash-table-count *backend-registry*))
                                          (or (null backend) (null (backend-thread backend)))
                                          (not (open-stream-p out)))
                            :credits *live-operation-count*
                            :handoff (equal *shutdown-abandoned-backends* (when (eq mode :transaction) (list backend)))
                            :reopened *live-operation-admission-open*
                            :deferred observed))
                  (error (e) (princ-to-string e))))))))
    (let ((*live-operation-lock* gate)
          (*live-operation-cv* cv))
      (unwind-protect
           (progn
             (assert (sb-thread:wait-on-semaphore waiting :timeout 5))
             (if backend (terminate-backend backend) (request-empty-registry-shutdown))
             (when (eq mode :admin)
               ;; An ordinary termination must wait for reload to reopen the gate.
               ;; Queue this action after the termination callback.
               (sb-thread:interrupt-thread
                actor
                (lambda ()
                  (setf observed (and (backend-termination-pending backend)
                                      (not *live-operation-admission-open*))
                        *live-operation-admission-open* t)
                  (sb-thread:signal-semaphore reopened)))
               (assert (sb-thread:wait-on-semaphore reopened :timeout 5))
               (sb-thread:with-mutex (gate)
                 (sb-thread:condition-broadcast cv)))
             (sb-thread:join-thread actor :timeout 5 :default :timeout))
        (when (sb-thread:thread-alive-p actor)
          (sb-thread:terminate-thread actor)
          (sb-thread:join-thread actor :default nil))))))

(rove:deftest termination-while-waiting-for-connection-cleanup
    (dolist (mode '(:admin :fast :transaction :unregistered))
      (let ((admin (eq mode :admin)))
        (rove:ok (equal (exercise-connection-exit-wait mode)
                        (list :connections 2 :retired t :credits 0 :handoff t
                              :reopened admin :deferred admin))
                 (symbol-name mode)))))

(defclass exit-test-stream (sb-gray:fundamental-binary-output-stream)
  ((bytes :initform (make-payload) :reader exit-stream-bytes)
   (flushing :initarg :flushing :initform nil :reader exit-stream-flushing)
   (flushes :initform 0 :accessor exit-stream-flushes)
   (flushed-p :initform nil :accessor exit-stream-flushed-p)
   (aborted-p :initform nil :accessor exit-stream-aborted-p)))

(defmethod sb-gray:stream-write-sequence ((stream exit-test-stream) sequence
                                          &optional (start 0) end)
  (payload-push (exit-stream-bytes stream) (subseq sequence start end))
  sequence)

(defmethod sb-gray:stream-finish-output ((stream exit-test-stream))
  (incf (exit-stream-flushes stream))
  (when (exit-stream-flushing stream)
    (sb-thread:signal-semaphore (exit-stream-flushing stream))
    (sb-thread:wait-on-semaphore (sb-thread:make-semaphore) :timeout 10))
  (setf (exit-stream-flushed-p stream) t))

(defmethod close :before ((stream exit-test-stream) &key abort)
  (setf (exit-stream-aborted-p stream) abort))

(defun interrupt-connection-flush ()
  (let* ((backend (make-backend))
         (flushing (sb-thread:make-semaphore))
         (stream (make-instance 'exit-test-stream :flushing flushing))
         (actor
           (sb-thread:make-thread
            (lambda ()
              (let ((*n-connections* 3))
                (setf (backend-thread backend) sb-thread:*current-thread*)
                (finish-backend-connection backend nil stream)
                *n-connections*)))))
    (unwind-protect
         (progn
           (assert (sb-thread:wait-on-semaphore flushing :timeout 5))
           (terminate-backend backend)
           (list (sb-thread:join-thread actor :timeout 5 :default :timeout)
                 (exit-stream-flushes stream)
                 (exit-stream-flushed-p stream)
                 (exit-stream-aborted-p stream)
                 (open-stream-p stream)
                 (backend-thread backend)))
      (when (sb-thread:thread-alive-p actor)
        (sb-thread:terminate-thread actor)
        (sb-thread:join-thread actor :default nil)))))

(rove:deftest termination-can-interrupt-the-final-flush
    (rove:ok (equal (interrupt-connection-flush) '(2 1 nil t nil nil))))

(rove:deftest termination-preserves-the-selected-error
    (dolist (code '("57P01" "28000"))
      (let* ((pending (string= code "57P01"))
             (backend (make-backend :thread sb-thread:*current-thread* :termination-pending pending))
             (*before-frontend-message*
               (unless pending
                 (lambda (stream)
                   (declare (ignore stream))
                   (terminate-backend backend))))
             (stream (make-instance 'exit-test-stream))
             (*n-connections* 3)
             (failure (make-condition 'pg-error :severity "FATAL" :sqlstate code :message "first failure")))
        (finish-backend-connection backend nil stream failure)
        (let ((bytes (exit-stream-bytes stream)))
          (rove:ok (and (>= (length bytes) 5)
                        (= (char-code #\E) (aref bytes 0))
                        (= (bytes-to-u32 bytes 1) (1- (length bytes)))
                        (search (string->bytes (concatenate 'string "C" code)) bytes)
                        (search (string->bytes "Mfirst failure") bytes))
                   code))
        (rove:ok (exit-stream-flushed-p stream))
        (rove:ok (not (open-stream-p stream)))
        (rove:ok (= *n-connections* 2)))))

(rove:deftest blocked-final-error-times-out-before-unregister
    (let ((backend (make-backend :thread sb-thread:*current-thread*))
          (stream (make-instance 'exit-test-stream :flushing (sb-thread:make-semaphore)))
          (*n-connections* 3))
      (finish-backend-connection backend nil stream (make-condition 'pg-error :severity "FATAL"))
      (rove:ok (plusp (length (exit-stream-bytes stream))))
      (rove:ok (= (exit-stream-flushes stream) 1))
      (rove:ok (not (exit-stream-flushed-p stream)))
      (rove:ok (exit-stream-aborted-p stream))
      (rove:ok (null (backend-thread backend)))
      (rove:ok (= *n-connections* 2))))

(rove:deftest select-portal-connection-finish-invalidates-before-retirement
    (call-with-select-portal-test
     (lambda (stream)
       (let ((close (symbol-function 'close-connection))
             (finished (symbol-function 'connection-finished))
             (endpoint-closed nil) (visible-handle nil)
             (*error-output* (make-string-output-stream)))
         (unwind-protect
              (progn
                (extended-apply-operation stream '(:parse "s" "SELECT 1" ()) #())
                (extended-apply-operation stream '(:bind "p" "s" () () ()) #())
                (let* ((portal (gethash "p" (extended-query-state-portals *extended-query-state*)))
                       (execution (extended-select-execution-for portal))
                       (owner (extended-select-execution-owner execution)))
                  (query-execution-owner-add-cleanup
                   owner
                   (lambda ()
                     (unless endpoint-closed (error "endpoint still open"))
                     (when (gethash "p" (extended-query-state-portals *extended-query-state*))
                       (setf visible-handle t))
                     (error "permanent terminal closer")))
                  (setf (symbol-function 'close-connection)
                        (lambda (socket output)
                          (declare (ignore socket output))
                          (setf endpoint-closed t))
                        (symbol-function 'connection-finished) (lambda () nil))
                  (finish-backend-connection *backend* nil stream)
                  (rove:ok endpoint-closed)
                  (rove:ok (not visible-handle))
                  (rove:ok (extended-select-execution-failed-p execution))
                  (rove:ok (query-execution-owner-closed-p owner))
                  (rove:ok (zerop *active-snapshots*))
                  (rove:ok (null (backend-extended-query-state *backend*)))))
           (setf (symbol-function 'close-connection) close
                 (symbol-function 'connection-finished) finished))))))

(cl-spec:defproperty select-portal-execute-limit-is-signed
    ((limit (range integer -2147483648 2147483647)))
  (:about call-with-parsed-extended-frame)
  (:trials (:normal 100))
  (let ((payload
          (concatenate '(vector (unsigned-byte 8))
                       (make-array 1 :element-type '(unsigned-byte 8) :initial-element 0)
                       (u32-to-bytes (logand limit #xffffffff)))))
    (equal (call-with-parsed-extended-frame #\E payload #'copy-list) (list :execute "" limit))))

(rove:deftest select-portal-generated-signed-limits
    (unit-check-property 'select-portal-execute-limit-is-signed))

(rove:deftest query-owner-promotion-census-includes-dormant-portal
    (let* ((*active-snapshot-set* (make-hash-table :test #'eq))
           (*active-snapshots* 0)
           (*backend* (make-backend :thread sb-thread:*current-thread*))
           (owner (make-query-execution-owner)))
      (unwind-protect
           (progn
             (query-execution-owner-acquire-snapshot
              owner (lambda (registration) (make-snapshot 15 :register registration)))
             (rove:ok
              (progn (physical-promotion-check-reader-snapshots (list *backend*) nil) t)))
        (close-query-execution-owner owner))))

(rove:deftest query-owner-terminal-retirement-drops-failed-executors
    (let* ((*active-snapshot-set* (make-hash-table :test #'eq))
           (*active-snapshots* 0)
           (*backend* (make-backend))
           (*error-output* (make-string-output-stream))
           (a (make-query-execution-owner)) (b (make-query-execution-owner))
           (next-calls 0))
      (unwind-protect
           (progn
             (dolist (owner (list a b))
               (query-execution-owner-acquire-snapshot
                owner (lambda (registration) (make-snapshot 21 :register registration)))
               (call-with-query-execution-owner
                owner (lambda () (make-sql-iterator (lambda () (incf next-calls) (values #() t)))))
               (query-execution-owner-add-cleanup owner (lambda () (error "permanent closer failure"))))
             (rove:ok (not (close-query-execution-owner a)))
             (rove:ok (= 2 *active-snapshots*))
             (rove:ok (retire-query-execution-owners-for-backend *backend*))
             (rove:ok (zerop (backend-query-owner-count *backend*)))
             (rove:ok (and (query-execution-owner-closed-p a) (query-execution-owner-closed-p b)))
             (rove:ok (zerop *active-snapshots*))
             (rove:ok (zerop next-calls))
             (rove:ok (not (member a (query-execution-owner-reload-state))))
             (rove:ok (call-with-live-operation-reload (lambda () t))))
        (retire-query-execution-owners-for-backend *backend*))))

(rove:deftest query-owner-terminal-retirement-releases-lease-without-spilling
    (let* ((*backend* (make-backend))
           (*error-output* (make-string-output-stream))
           (owner (make-query-execution-owner))
           (retired nil))
      (unwind-protect
           (call-with-btree-relation-read-lease
            990021
            (lambda (lease)
              (setf (query-execution-owner-binding owner '*select-index-scans*)
                    (list (make-select-index-scan :lease lease)))
              (query-execution-owner-add-cleanup owner (lambda () (error "permanent failure")))
              (retire-query-execution-owners-for-backend *backend*)
              (setf retired t)
              (rove:ok (not (btree-read-lease-active-p lease)))
              (rove:ok (query-execution-owner-closed-p owner))))
        (unless retired (retire-query-execution-owners-for-backend *backend*)))
      (call-with-btree-relation-write-lock 990021 (lambda () (rove:ok t)))))

(rove:deftest query-owner-terminal-retirement-retains-file-charge
    (let* ((*backend* (make-backend))
           (*active-snapshot-set* (make-hash-table :test #'eq))
           (*active-snapshots* 0)
           (*query-temp-pending-cleanups* nil)
           (*error-output* (make-string-output-stream))
           (*query-temp-directory*
             (merge-pathnames
              (format nil "pg-terminal-charge-~d-~d/" (sb-posix:getpid) (random 1000000))
              (uiop:temporary-directory)))
           (owner (make-query-execution-owner))
           (quota (backend-query-temp-quota *backend*))
           (unlink (symbol-function 'unlink-query-temp-file)))
      (ensure-directories-exist *query-temp-directory*)
      (unwind-protect
           (progn
             (query-execution-owner-acquire-snapshot
              owner (lambda (registration) (make-snapshot 19 :register registration)))
             (call-with-query-execution-owner
              owner
              (lambda ()
                (let ((spool (make-query-row-spool 0)))
                  (query-row-spool-append spool "retained terminal charge")
                  (query-row-spool-seal spool))))
             (query-execution-owner-add-cleanup owner (lambda () (error "permanent callback")))
             (setf (symbol-function 'unlink-query-temp-file)
                   (lambda (path) (declare (ignore path)) (error "injected unlink failure")))
             (retire-query-execution-owners-for-backend *backend*)
             (rove:ok (query-execution-owner-closed-p owner))
             (rove:ok (zerop *active-snapshots*))
             (rove:ok (plusp (query-temp-quota-used-bytes quota)))
             (rove:ok (= 1 (getf (query-temp-pending-cleanup-status) :records)))
             (setf (symbol-function 'unlink-query-temp-file) unlink)
             (retry-pending-query-temp-cleanup)
             (rove:ok (zerop (query-temp-quota-used-bytes quota))))
        (setf (symbol-function 'unlink-query-temp-file) unlink)
        (retire-query-execution-owners-for-backend *backend*)
        (retry-pending-query-temp-cleanup)
        (uiop:delete-directory-tree *query-temp-directory* :validate t :if-does-not-exist :ignore))))
