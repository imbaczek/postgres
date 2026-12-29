;;;; exec_owner.lisp -- query execution lifetime and reload ownership.
(in-package #:pg)

(defstruct (query-execution-owner (:constructor %make-query-execution-owner))
  ;; The creating thread owns the retained bindings, snapshot and resources.
  ;; The global census keeps the owner visible until cleanup really completes.
  backend thread bindings snapshot-registration temp-owner cleanup-functions
  (state :open))

(defvar *query-execution-owner* nil)

(defvar *query-executor-tables* nil
  "Physical scan tables retained by this query owner until it closes.")

(defun retain-query-plan-executor-tables (plan relations)
  "Record physical scan tables used by PLAN and its child plans.
Lazy child plans count even before they run.  Virtual relations do not retain a
table.  With no query owner there is no persistent executor to record."
  (when *query-execution-owner*
    (let ((seen nil))
      (labels ((visit-child (child)
                 ;; Only plans with child domains need a visited set.
                 (unless seen
                   (setf seen (make-hash-table :test #'eq)
                         (gethash plan seen) t))
                 (unless (gethash child seen)
                   (setf (gethash child seen) t)
                   (visit child (subquery-registered-relations child))))
               (visit (current relations)
                 (map-query-plan-nodes
                  (lambda (node)
                    (case (first node)
                      (:with-ctes
                          ;; C initializes shared producers even if their readers
                          ;; were removed. Unused definitions have no plan.
                          (dolist (definition (second node))
                            (let ((child (sql-cte-plan definition)))
                              (when (and child (sql-cte-shared-p definition))
                                (visit-child child)))))
                      (:append
                       (when (fourth node)
                         (pushnew (fourth node) *query-executor-tables* :test #'eq)))
                      ((:seq-scan :index-scan :index-only-scan :bitmap-heap-scan)
                       (let ((relation (physical-scan-relation node relations)))
                         (unless (getf relation :virtual-p)
                           (pushnew (getf relation :table) *query-executor-tables* :test #'eq))))
                      (:cte-scan
                       (let* ((relation (physical-scan-relation node relations))
                              (definition (getf relation :cte))
                              (child (or (getf relation :cte-reference-plan)
                                         (and definition (sql-cte-plan definition)))))
                         (when child (visit-child child))))))
                  (query-plan-physical current))
                 (dolist (descriptor (query-plan-expression-subplans current))
                   (visit-child (sql-subplan-plan descriptor)))))
        (visit plan relations)))))

(defvar *query-execution-owners* (make-hash-table :test #'eq))

(defvar *query-execution-owner-lock*
  (sb-thread:make-mutex :name "pg persistent query owners"))

(defvar *query-execution-owner-cv*
  (sb-thread:make-waitqueue :name "pg persistent query owner change"))

(defvar *query-owner-wakeup-requested-p* nil
  "Waiters set this under the registry mutex before sleeping. A registry
update broadcasts and clears it under the same mutex. Multiple waiters
share the request, so cancellation must leave it set even if that causes
one extra broadcast.")

(defmacro with-query-execution-owner-registry-update (&body body)
  "Publish a census change and wake reload waiters under the registry lock."
  `(sb-thread:with-mutex (*query-execution-owner-lock*)
     ,@body
     (when *query-owner-wakeup-requested-p*
       (sb-thread:condition-broadcast *query-execution-owner-cv*)
       (setf *query-owner-wakeup-requested-p* nil))))

(defvar *query-execution-owner-reload-wait-hook* nil)

(defvar *session-query-owner-scratch* nil
  "One cleared binding vector per frontend loop. A live or suspended
owner has exclusive use until retirement, including cleanup retries.")

(defun take-query-owner-bindings (size)
  "Claim the spare before running any initializers. Reload can change the layout."
  (let ((spare (when *session-query-owner-scratch*
                 (shiftf (car *session-query-owner-scratch*) nil))))
    (if (and spare (= (length spare) size)) spare (make-array size))))

(defun query-owner-binding-vector (owner)
  (or (query-execution-owner-bindings owner) (error "query owner is closed")))

(defmacro define-query-execution-owner-bindings (&rest specifications)
  "Generate capture, lookup and resume from one layout. A bare symbol inherits its
dynamic value. An explicit initializer gives each owner private state."
  (let* ((bindings (loop for spec in specifications
                         collect (if (consp spec) spec
                                     `(,spec (and (boundp ',spec) (symbol-value ',spec))))))
         (symbols (mapcar #'first bindings))
         (context (gensym "CONTEXT-"))
         (scan-symbols '(*query-parameter-types* *query-parameter-values*
                         *subquery-registered-relations* *query-executor-tables*
                         *datum-origin-capture* *select-toast-demand* *select-toast-slice-plan*
                         *toast-slice-current* *select-wire-text-demand* *query-plan-instrumentation-p*
                         *select-result-formats* *select-suppress-description* *select-expected-result-columns*
                         *select-index-lease-domain* *select-index-lease-groups*)))
    (flet ((resume-form (save-form)
             `(flet ((resume ()
                       (unwind-protect (funcall function)
                         ;; Closing inside FUNCTION releases the saved context.
                         (unless (query-execution-owner-closed-p owner)
                           ,save-form))))
                (declare (dynamic-extent #'resume))
                (call-with-query-temp-owner
                 (query-execution-owner-temp-owner owner) #'resume
                 (eq (query-execution-owner-state owner) :open)))))
      `(progn
         (defun capture-query-owner-bindings ()
           (let ((,context (take-query-owner-bindings ,(1+ (length symbols)))))
             (setf (svref ,context 0) ',symbols
                   ,@(loop for binding in bindings for i from 1
                           append `((svref ,context ,i) ,(second binding))))
             ,context))
         (defun query-owner-binding-index (bindings symbol)
           (or (if (equal (svref bindings 0) ',symbols)
                   (case symbol
                     ,@(loop for symbol in symbols for i from 1 collect `(,symbol ,i)))
                   (let ((position (position symbol (svref bindings 0) :test #'eq)))
                     (when position (1+ position))))
               (error "query owner does not retain ~s" symbol)))
         (defun current-parameter-scan-bindings (owner)
           (let ((bindings (query-owner-binding-vector owner)))
             (unless (equal (svref bindings 0) ',symbols)
               (error "parameter scan retained a stale executor layout"))
             bindings))
         (defun call-with-parameter-scan-bindings (owner function)
           ;; Only the admitted reader and direct wire probe run here.
           ;; Neither may open an iterator, spill, or run user expressions.
           ;; Bind publishes retained values with (SETF QUERY-EXECUTION-OWNER-BINDING).
           (let* ((bindings (current-parameter-scan-bindings owner))
                  ,@(loop for symbol in scan-symbols
                          collect `(,symbol (svref bindings ,(1+ (position symbol symbols))))))
             (declare (special ,@scan-symbols))
             (retry-pending-query-temp-cleanup)
             (funcall function)))
         (defun call-with-query-execution-owner-bindings (owner function)
           (let* ((bindings (query-owner-binding-vector owner))
                  (layout (svref bindings 0)))
             ;; A materialized cursor keeps its live dynamic bindings while
             ;; reload drains executable portals. FETCH and CLOSE still use them.
             (if (equal layout ',symbols)
                 (let ,(loop for symbol in symbols for i from 1
                             collect `(,symbol (svref bindings ,i)))
                   (declare (special ,@symbols))
                   ,(resume-form
                     `(setf ,@(loop for symbol in symbols for i from 1
                                    append `((svref bindings ,i) ,symbol)))))
                 (progv layout (loop for i from 1 below (length bindings)
                                     collect (svref bindings i))
                   ,(resume-form
                     '(loop for symbol in layout for i from 1
                       do (setf (svref bindings i) (symbol-value symbol))))))))))))

(define-query-execution-owner-bindings
    *query-parameter-types* *query-parameter-values*
  (*subquery-execution-active-p* t)
  (*subquery-result-cache* :deferred)
  (*subquery-registered-relations* nil)
  (*subquery-outer-frames* nil) (*subquery-output-value* nil)
  (*subquery-instrumentation-depth* 0) (*cte-execution-context* nil)
  (*cte-open-states* :deferred)
  (*cte-active-plan* nil) (*sql-open-iterators* (make-sql-iterator-registry))
  (*query-executor-tables* nil) (*recursive-cte-worktables* nil)
  (*recursive-cte-generation-caches* nil) (*lateral-outer-environment* nil)
  *datum-origin-capture* (*query-row-origins* nil) *query-row-presence* *select-toast-demand*
  *select-toast-slice-plan* (*toast-slice-current* nil) (*select-wire-text-demand* nil)
  *query-plan-instrumentation-p*
  (*select-index-scans* nil) (*select-index-lease-domain* nil) (*select-index-lease-groups* nil)
  *select-result-formats* *select-suppress-description* *select-expected-result-columns*
  *query-temp-session-id* *query-temp-directory* *dml-column-defaults* *dml-returning-spool*)

(defun query-execution-owner-closed-p (owner)
  (eq (query-execution-owner-state owner) :closed))

(defun query-execution-owner-snapshot (owner)
  (snapshot-registration-snapshot (query-execution-owner-snapshot-registration owner)))

(defun query-execution-owner-binding (owner symbol)
  (let* ((bindings (query-owner-binding-vector owner))
         (index (query-owner-binding-index bindings symbol)))
    (if (eq owner *query-execution-owner*) (symbol-value symbol) (svref bindings index))))

(defun (setf query-execution-owner-binding) (value owner symbol)
  (unless (and (eq (query-execution-owner-thread owner) sb-thread:*current-thread*)
               (eq (query-execution-owner-state owner) :open))
    (error "query owner is closed or belongs to another thread"))
  (let* ((bindings (query-owner-binding-vector owner))
         (index (query-owner-binding-index bindings symbol)))
    (when (eq owner *query-execution-owner*) (setf (symbol-value symbol) value))
    (setf (svref bindings index) value)))

(defun mark-query-execution-owner-data-only (owner)
  "Keep a materialized cursor registered for cleanup without blocking reload."
  (with-query-execution-owner-registry-update
    (when (gethash owner *query-execution-owners*)
      (setf (gethash owner *query-execution-owners*) :data-only))))

(defun executable-query-owner-mode-p (mode)
  "A missing registry entry or a fully materialized cursor cannot block reload."
  (and mode (not (eq mode :data-only))))

(defun query-execution-owner-reload-state (&optional executable-only-p)
  "Copy the registered owners for cleanup or reload."
  (sb-thread:with-mutex (*query-execution-owner-lock*)
    (loop for owner being the hash-keys of *query-execution-owners* using (hash-value mode)
          when (or (not executable-only-p) (executable-query-owner-mode-p mode)) collect owner)))

(defun query-execution-owner-thread-retains-state-p (&optional (thread sb-thread:*current-thread*))
  (sb-thread:with-mutex (*query-execution-owner-lock*)
    (loop for owner being the hash-keys of *query-execution-owners* using (hash-value mode)
            thereis (and (executable-query-owner-mode-p mode)
                         (eq thread (query-execution-owner-thread owner))))))

(defun wait-for-reload-condition (queue mutex check-cancel)
  "Return with MUTEX owned, including after an SBCL timed wait releases it.
A timed-out wait leaves MUTEX unowned; check cancellation in that state and
reacquire before returning. Caller cleanup must permit cancellation while unowned.
Without CHECK-CANCEL, use the ordinary untimed condition wait."
  (when check-cancel (funcall check-cancel))
  (if check-cancel
      (unless (sb-thread:condition-wait queue mutex :timeout 0.05)
        (funcall check-cancel)
        (sb-sys:without-interrupts
          (sb-sys:allow-with-interrupts (sb-thread:grab-mutex mutex))))
      (sb-thread:condition-wait queue mutex))
  (when check-cancel (funcall check-cancel))
  (values))

(defun wait-for-query-execution-owners (owners &optional check-cancel)
  "Wait with admission reopened until the captured owners retire or become data-only.
An unrelated query must not trigger another drain during a suspended portal's
Execute or Close. The next closed census checks later arrivals."
  (when *query-execution-owner-reload-wait-hook*
    (funcall *query-execution-owner-reload-wait-hook* owners))
  (sb-thread:with-mutex (*query-execution-owner-lock*)
    (loop while (loop for owner in owners
                      for mode = (gethash owner *query-execution-owners*)
                        thereis (executable-query-owner-mode-p mode))
          ;; An unrelated owner may have changed. Request another wakeup
          ;; whenever the captured owners still block reload.
          do (setf *query-owner-wakeup-requested-p* t)
             (wait-for-reload-condition *query-execution-owner-cv* *query-execution-owner-lock*
                                        check-cancel)))
  (values))

(defun ensure-query-execution-temp-owner (owner)
  "Allocate a spill scope before the first general executor entry.
A cached index probe can finish without ever opening an iterator."
  (or (query-execution-owner-temp-owner owner)
      (let ((temporary (make-query-temp-scope-owner
                        (backend-query-temp-quota (query-execution-owner-backend owner)))))
        (setf (query-temp-cleanup-owner-temporary-directory temporary)
              (let ((bindings (query-owner-binding-vector owner)))
                (svref bindings (query-owner-binding-index bindings '*query-temp-directory*)))
              (query-execution-owner-temp-owner owner) temporary))))

(defun make-query-execution-owner (&key (backend *backend*) bindings defer-temp-p)
  "Publish ownership before snapshot, iterator, or temporary-file acquisition."
  (let* ((context (capture-query-owner-bindings))
         (owner (%make-query-execution-owner
                 :backend backend :thread sb-thread:*current-thread* :bindings context
                 :snapshot-registration (make-snapshot-registration))))
    (unless defer-temp-p (ensure-query-execution-temp-owner owner))
    (sb-sys:without-interrupts
      ;; A new owner cannot release a waiter on an earlier census.
      (sb-thread:with-mutex (*query-execution-owner-lock*)
        (setf (gethash owner *query-execution-owners*) t)
        (when backend (incf (backend-query-owner-count backend))))
      (let ((complete nil))
        (unwind-protect
             (sb-sys:with-local-interrupts
               (dolist (entry bindings)
                 (setf (query-execution-owner-binding owner (car entry)) (cdr entry)))
               (setf complete t)
               owner)
          (unless complete (close-query-execution-owner owner)))))))

(defun call-with-query-execution-owner-context (owner function &optional parameter-scan-p)
  ;; Nested use of the same owner already has its dynamic bindings.
  (unless (eq (query-execution-owner-thread owner) sb-thread:*current-thread*)
    (error "query owner belongs to another thread"))
  (if (eq owner *query-execution-owner*)
      (funcall function)
      (let ((*query-execution-owner* owner)
            (*backend* (or (query-execution-owner-backend owner) *backend*))
            (*current-snapshot* (query-execution-owner-snapshot owner))
            (*statement-snapshot-registrations*
              (cons (query-execution-owner-snapshot-registration owner)
                    *statement-snapshot-registrations*)))
        (if (and parameter-scan-p (not (query-execution-owner-temp-owner owner)))
            (call-with-parameter-scan-bindings owner function)
            (progn
              (ensure-query-execution-temp-owner owner)
              (call-with-query-execution-owner-bindings owner function))))))

(defun call-with-query-execution-owner (owner function)
  "Resume a query with its original dynamic state, retaining it on return."
  (unless (eq (query-execution-owner-state owner) :open)
    (error "query owner is not open"))
  (if (eq owner *query-execution-owner*)
      (progn
        (unless (query-execution-owner-temp-owner owner)
          (error "cannot enter the general executor during a parameter scan"))
        (funcall function))
      (flet ((resume ()
               (unwind-protect (funcall function)
                 (detach-select-index-scans))))
        (declare (dynamic-extent #'resume))
        (call-with-query-execution-owner-context owner #'resume))))

(defmacro with-query-execution-owner ((owner) &body body)
  "Run BODY under OWNER so the compiler can stack-allocate the entry callback.
Only the entry function has dynamic extent. Resources and cleanup functions
created by BODY can survive suspension or a failed close."
  (let ((run (gensym "RUN-")))
    `(flet ((,run () ,@body))
       (declare (dynamic-extent #',run))
       (call-with-query-execution-owner ,owner #',run))))

(defun query-execution-owner-acquire-snapshot (owner acquire-function)
  "Pass the owner's unique token to the snapshot acquisition boundary."
  (let ((registration (query-execution-owner-snapshot-registration owner)))
    (when (or (snapshot-registration-active-p registration)
              (snapshot-registration-releasing-p registration))
      (error "query owner already retains a snapshot"))
    (flet ((acquire ()
             (let ((snapshot (funcall acquire-function registration)))
               (unless (eq snapshot (snapshot-registration-snapshot registration))
                 (error "snapshot acquisition did not publish the owner's token"))
               (setf *current-snapshot* snapshot))))
      (declare (dynamic-extent #'acquire))
      (if (and (eq owner *query-execution-owner*) (eq (query-execution-owner-state owner) :open))
          (acquire)
          (call-with-query-execution-owner owner #'acquire)))))

(defun query-execution-owner-pin-snapshot (owner snapshot)
  "Copy an already protected snapshot before the enclosing registration releases.
The owner retains its own registration until its executable state is retired."
  (query-execution-owner-acquire-snapshot
   owner
   (lambda (registration)
     (sb-thread:with-mutex (*xid-lock*)
       (sb-thread:with-mutex (*snapshot-count-lock*)
         (unless (gethash snapshot *active-snapshot-set*)
           (error "source snapshot has no live registration")))
       (register-active-snapshot (copy-snapshot snapshot) registration)))))

(defun query-execution-owner-add-cleanup (owner function)
  "Retain a resource closer before returning control to the frontend."
  (unless (and (eq (query-execution-owner-state owner) :open)
               (eq (query-execution-owner-thread owner) sb-thread:*current-thread*))
    (error "query owner is not open on this thread"))
  (push function (query-execution-owner-cleanup-functions owner))
  function)

(defun unregister-query-execution-owner (owner)
  "Retire a fully cleaned owner and its backend count in one registry update."
  (let ((bindings (query-execution-owner-bindings owner)))
    (with-query-execution-owner-registry-update
      (let ((backend (query-execution-owner-backend owner)))
        (when (and (remhash owner *query-execution-owners*) backend)
          (decf (backend-query-owner-count backend)))
        (setf (query-execution-owner-state owner) :closed
              (query-execution-owner-bindings owner) nil
              (query-execution-owner-backend owner) nil)))
    ;; A callback closing its own owner may still have the vector in scope.
    (when (and bindings *session-query-owner-scratch*
               (null (car *session-query-owner-scratch*))
               (not (eq owner *query-execution-owner*)))
      (setf (car *session-query-owner-scratch*) (fill bindings nil)))
    nil))

(defun close-query-execution-owner (owner)
  "Close owned state without a registry mutex. Return success and cleanup failures.
Retain the snapshot and census entry while any closer needs a retry."
  (when (query-execution-owner-closed-p owner)
    (return-from close-query-execution-owner t))
  (when (eq (query-execution-owner-state owner) :closing)
    (return-from close-query-execution-owner nil))
  (unless (eq (query-execution-owner-thread owner) sb-thread:*current-thread*)
    (error "query owner belongs to another thread"))
  (sb-sys:without-interrupts
    (setf (query-execution-owner-state owner) :closing)
    (unwind-protect
         (let ((failures nil) (retry nil) (fatal-condition nil))
           ;; Allocate resource callbacks only on failure. Keep the closer's name
           ;; so data-only owners can retry across a live reload.
           (labels ((attempt (function &optional (resource nil supplied-p))
                      (handler-case
                          (if supplied-p (funcall function resource) (funcall function))
                        ((or error sb-ext:timeout) (condition)
                          (when (and (typep condition 'error) (null fatal-condition)
                                     (fatal-error-p condition))
                            (setf fatal-condition condition))
                          (push condition failures)
                          (push (if supplied-p (lambda () (funcall function resource)) function)
                                retry))))
                    (retire ()
                      (dolist (function (query-execution-owner-cleanup-functions owner))
                        (attempt function))
                      (dolist (iterator (open-sql-iterators *sql-open-iterators*))
                        (attempt 'close-sql-iterator iterator))
                      (dolist (state (open-cte-execution-states))
                        (attempt 'close-cte-execution-state state))
                      (when (hash-table-p *subquery-result-cache*)
                        (attempt (lambda () (close-cte-frame-cache *subquery-result-cache*))))
                      (attempt #'detach-select-index-scans)
                      (attempt 'close-query-temp-owner (query-execution-owner-temp-owner owner))
                      ;; Keep tuple visibility protected until executable state has
                      ;; actually retired, including a closer that must be retried.
                      (unless retry
                        (attempt 'release-snapshot-registration
                                 (query-execution-owner-snapshot-registration owner)))))
             (declare (dynamic-extent #'retire))
             (if (or (query-execution-owner-temp-owner owner)
                     (query-execution-owner-cleanup-functions owner))
                 (call-with-query-execution-owner-context owner #'retire)
                 ;; No executor entry, so the snapshot is the only resource.
                 (attempt 'release-snapshot-registration
                          (query-execution-owner-snapshot-registration owner)))
             (setf (query-execution-owner-cleanup-functions owner) (nreverse retry))
             (if (or retry
                     (snapshot-registration-active-p
                      (query-execution-owner-snapshot-registration owner))
                     (snapshot-registration-releasing-p
                      (query-execution-owner-snapshot-registration owner)))
                 (setf (query-execution-owner-state owner) :cleanup-pending)
                 (unregister-query-execution-owner owner))
             (when fatal-condition (error fatal-condition))
             (values (query-execution-owner-closed-p owner) (nreverse failures))))
      (when (eq (query-execution-owner-state owner) :closing)
        (setf (query-execution-owner-state owner) :cleanup-pending)))))

(defun query-execution-owners-for-backend (backend &optional retained)
  "Copy BACKEND's registered owners except RETAINED, including pending cleanup.
Check the count under the census lock so an empty backend skips the global
scan even when other sessions have many suspended portals."
  (sb-thread:with-mutex (*query-execution-owner-lock*)
    (unless (and backend (zerop (backend-query-owner-count backend)))
      (loop for owner being the hash-keys of *query-execution-owners*
            when (and (eq backend (query-execution-owner-backend owner))
                      (not (member owner retained :test #'eq)))
              collect owner))))

(defun close-query-execution-owners-for-backend (backend &optional retained)
  "Retire BACKEND's owners except RETAINED before propagating a fatal cleanup condition."
  (let ((owners (query-execution-owners-for-backend backend retained))
        (fatal-condition nil))
    (dolist (owner owners)
      (dotimes (attempt 2)
        (unless (query-execution-owner-closed-p owner)
          (handler-case (close-query-execution-owner owner)
            (error (condition)
              (when (and (fatal-error-p condition) (null fatal-condition))
                (setf fatal-condition condition)))
            (sb-ext:timeout () nil)))))
    (when fatal-condition (error fatal-condition))
    (remove-if #'query-execution-owner-closed-p owners)))

(defun retire-query-execution-owners-for-backend (backend)
  "Discard executable state only after its backend's frontend stack has unwound."
  (let* ((owners (query-execution-owners-for-backend backend))
         (failures nil))
    (labels ((attempt (function)
               (handler-case (funcall function)
                 (error (condition) (push condition failures) nil)
                 (sb-ext:timeout (condition) (push condition failures) nil))))
      (dolist (owner owners)
        (unless (eq (query-execution-owner-thread owner) sb-thread:*current-thread*)
          (error "terminal query cleanup requires the owning backend thread"))
        (dotimes (retry 2)
          (unless (query-execution-owner-closed-p owner)
            (attempt (lambda ()
                       (multiple-value-bind (closed errors) (close-query-execution-owner owner)
                         (setf failures (append errors failures))
                         closed))))))
      (dolist (owner owners)
        (unless (query-execution-owner-closed-p owner)
          (setf (query-execution-owner-state owner) :closing
                (query-execution-owner-cleanup-functions owner) nil)
          (call-with-query-execution-owner-context
           owner
           (lambda ()
             (dolist (iterator (open-sql-iterators *sql-open-iterators*))
               (attempt (lambda () (close-sql-iterator iterator))))
             (dolist (state (open-cte-execution-states))
               (attempt (lambda () (close-cte-execution-state state))))
             ;; Exit discards unread TIDs. Parking's detachment could allocate a
             ;; spool and deliberately retain a lease after an I/O or quota error.
             (let ((leases
                     (remove-duplicates
                      (append *btree-read-leases*
                              (mapcar #'select-index-scan-lease *select-index-scans*)
                              (mapcan (lambda (group)
                                        (mapcar #'cdr (select-index-lease-group-leases group)))
                                      *select-index-lease-groups*))
                      :test #'eq)))
               (dolist (lease leases)
                 (when lease (attempt (lambda () (release-btree-read-lease lease)))))
               (when (some (lambda (lease) (and lease (btree-read-lease-active-p lease))) leases)
                 (error "terminal query cleanup left an owned B-tree lease")))
             (setf *select-index-scans* nil *select-index-lease-groups* nil)
             (close-query-temp-owner (query-execution-owner-temp-owner owner))
             ;; SQL owner registrations have no independent WAL-retention pin.
             ;; Release is idempotent and may finish an interrupted generation.
             (let ((registration (query-execution-owner-snapshot-registration owner)))
               (attempt (lambda () (release-snapshot-registration registration)))
               (when (snapshot-registration-releasing-p registration)
                 (finish-snapshot-registration-release
                  registration (snapshot-registration-lifecycle-generation registration)
                  (snapshot-registration-wal-retention-lsn registration)))
               (when (or (snapshot-registration-active-p registration)
                         (snapshot-registration-releasing-p registration))
                 (error "terminal query cleanup left an active snapshot")))))
          (unregister-query-execution-owner owner)))
      (dolist (condition failures)
        (format *error-output* "~&pg-lisp: backend query cleanup: ~a~%" condition))
      (nreverse failures))))
