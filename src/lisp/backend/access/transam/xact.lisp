;;;; xact.lisp -- Backend transaction state, interrupts, and persisted XID state.

(in-package #:pg)

(defstruct backend-savepoint
  name outcome-xid parent-xid
  portal-checkpoint relation-access-checkpoint heap-checkpoint foreign-key-state conflict-row-checkpoint
  logical-checkpoint logical-bytes binary-required-database maintenance-checkpoint session-setting-bindings
  catalog-checkpoint role-changes)

(defstruct backend
  stream
  socket
  (pid 0)
  (cancel-key nil)
  (database "postgres")
  database-oid
  (startup-user "postgres")
  ;; Published only once SCRAM has verified the startup role.
  authenticated-system-user
  (replication-mode nil)
  ;; Capture during admitted startup; registration checks this same source identity.
  (replication-source-id nil)
  (application-name nil)
  (reported-settings (make-hash-table :test #'equal))
  reported-setting-specs
  (xid nil)
  (logical-info-cache nil)
  (state :idle)                 ; :idle | :in-progress | :aborted
  (explicit nil)
  (implicit-query-block nil)
  (isolation-level :read-committed)
  (read-only (recovery-in-progress-p))
  (command-id 0)
  ;; Only the owning backend thread changes these transaction lists and mark.
  ;; Shared gate and export registries still require their respective locks.
  used-command-id
  transaction-relation-gates
  transaction-exports
  (snapshot nil)
  (transaction-snapshot nil)
  (transaction-snapshot-registration nil)
  (transaction-schema-read-lock-held-p nil)
  (transaction-schema-write-token nil)
  (first-snapshot-set nil)
  (dirty-relations '())
  ;; Only the owner installs or clears this EQUAL table of (relfilenode fork)
  ;; keys, so reset can skip the WAL lock when there is no table. Changes
  ;; to private page references still require the WAL lock.
  (relation-replacements nil)
  (role-changes nil)
  (catalog-transaction nil)
  relation-name-cache
  relation-name-cache-generation
  portal-routine-catalog
  invoked-routine-descriptors
  last-invoked-routine-descriptor
  portal-routine-accept-pending-p
  virtual-relation-reads
  (deferred-foreign-key-checks nil)
  (foreign-key-constraint-modes nil)
  (savepoints nil)
  (heap-undo-log nil)
  maintenance-changes maintenance-aborted-changes
  ;; Per-transaction durable boundaries; reset detaches this context.
  (wal-obligation nil)
  (logical-spool nil)
  (logical-change-bytes 0)
  (sequence-currvals (make-hash-table :test #'eql))
  ;; The backend owns its protocol state across transaction boundaries.
  extended-query-state
  ;; Count registered owners, including pending cleanup. Update the count
  ;; and the global census together under *QUERY-EXECUTION-OWNER-LOCK*.
  (query-owner-count 0)
  temp-quota
  select-data-row-buffer
  fetch-wire-buffer
  (settings (make-hash-table :test #'equal))
  (settings-transaction-start nil)
  (transaction-start-unix nil)
  (transaction-start-unix-microseconds nil)
  (settings-reset (make-hash-table :test #'equal))
  (statement-deadline nil)
  ;; Interrupt state: the equivalents of QueryCancelPending and the
  ;; backend's own thread, used by pg_cancel_backend()/pg_terminate_backend().
  (executing nil)
  ;; Registered frontends may publish one outer frame under this mutex.
  ;; Shared observers take the admission mutex first, then this lock.
  (frame-lock (sb-thread:make-mutex :name "pg frontend frame") :read-only t)
  frame-registered-p
  frame-token
  ;; Never reset or wrap on the same backend.
  (query-generation 0 :type (integer 0 *))
  (activity-backend-start nil :read-only t)
  (client-hostname nil)
  activity-starting-p
  activity-query activity-queryid activity-query-start activity-state-change
  activity-wait-event
  (cancel-pending nil)
  ;; Published under the admission mutex and retained across query boundaries
  ;; until the target delivers termination.  Future masked sync waits may inspect
  ;; this flag without consuming it before commit cleanup.
  (termination-pending nil)
  ;; First WAL failure, retained for the lifetime of this backend.
  (wal-failure nil)
  ;; First reason to withhold frontend output after an unconfirmed commit wait.
  (frontend-output-suppressed-reason nil)
  ;; Visible to the local control REPL so concurrency tests can synchronize on
  ;; a real lock wait instead of relying on scheduler timing.
  (waiting-xid nil)
  (wraparound-waiting nil)
  (thread nil)
  local-reader-slot
  (virtual-reader-xid nil))

(defvar *backend* nil)

(defvar *use-portal-routine-catalog* nil
  "Resolve runtime calls through the catalog accepted by the executing portal's backend.")

(defun accept-relation-catalog-changes ()
  "Revalidate no-lock observations at a relation analysis or admission boundary."
  (declare (notinline database-routines))
  (when (and *backend* (or (backend-relation-name-cache *backend*)
                           (backend-portal-routine-catalog *backend*)))
    (flet ((accept ()
             (when (backend-relation-name-cache *backend*)
               (synchronize-relation-name-cache-generation))
             (when (backend-portal-routine-catalog *backend*)
               (setf (backend-portal-routine-catalog *backend*)
                     (database-routines (current-database))
                     (backend-portal-routine-accept-pending-p *backend*) nil))))
      (if (sb-thread:holding-mutex-p *write-lock*)
          (accept)
          (with-write-lock (accept))))))

(defvar *preserve-failed-logical-info-backend* nil)

(defun suppress-backend-frontend-output (backend reason)
  "Remember the first reason to suppress this backend's frontend output."
  (unless (backend-frontend-output-suppressed-reason backend)
    (setf (backend-frontend-output-suppressed-reason backend) reason))
  (values))

(defun backend-frontend-output-suppressed-p (stream)
  "Test suppression only for the current backend's frontend stream."
  (and *backend* (eq stream (backend-stream *backend*))
       (not (null (backend-frontend-output-suppressed-reason *backend*)))))

(defstruct transaction-wal-obligation
  ;; The first durable end anchors SOURCE-ID. Catalog ends accumulate the
  ;; maximum for that source; USER-END is this transaction's commit terminal.
  ;; A source mismatch is sticky.
  source-id catalog-end user-end (source-changed-p nil)
  ;; DDL captures its policy before publication. FINAL-DDL-P records publication
  ;; even without WAL; FINAL-DDL-END is its exact durable catalog end when present.
  (ddl-prepared-p nil) ddl-policy (final-ddl-p nil) final-ddl-end)

(defun prepare-backend-wal-obligation (backend)
  "Snapshot the source and prepare an obligation before WAL publication.
A newly allocated context has no source anchor until its first non-NIL durable end."
  (let ((source (nth-value 0 (sync-replication-configuration-state))))
    (values (or (backend-wal-obligation backend)
                (setf (backend-wal-obligation backend)
                      (make-transaction-wal-obligation)))
            source)))

(defun record-transaction-wal-boundary (context source end catalog-p)
  "Record a durable end in the preallocated context without I/O, locks or allocation.
CATALOG-P selects catalog accumulation; otherwise record this user commit end.
Retain the greatest catalog end for one source and mark a source mismatch
permanently. A mismatched context cannot prove replication. A NIL end changes nothing."
  (when (and context end (not (transaction-wal-obligation-source-changed-p context)))
    (when (and (null (transaction-wal-obligation-catalog-end context))
               (null (transaction-wal-obligation-user-end context)))
      (setf (transaction-wal-obligation-source-id context) source))
    (if (not (eql source (transaction-wal-obligation-source-id context)))
        (setf (transaction-wal-obligation-source-changed-p context) t)
        (if catalog-p
            (setf (transaction-wal-obligation-catalog-end context)
                  (max end (or (transaction-wal-obligation-catalog-end context) 0)))
            (setf (transaction-wal-obligation-user-end context) end))))
  (values))

(defun record-final-ddl-wal-boundary (context source end)
  "Record final DDL publication before recording its optional WAL end.
The flag remains set even when END is NIL or the source has changed."
  (setf (transaction-wal-obligation-final-ddl-p context) t)
  (record-transaction-wal-boundary context source end t)
  (when (and end (not (transaction-wal-obligation-source-changed-p context)))
    (setf (transaction-wal-obligation-final-ddl-end context) end))
  (values))

(defun prepare-backend-final-ddl (backend)
  "Capture one policy before final DDL publication for either completion path.
The published context retains it for both XID and no-XID completion."
  (let ((policy (synchronous-commit-policy)))
    (multiple-value-bind (context source) (prepare-backend-wal-obligation backend)
      (declare (ignore source))
      (setf (transaction-wal-obligation-ddl-prepared-p context) t
            (transaction-wal-obligation-ddl-policy context) policy)))
  (values))

(defun backend-own-wal-effects-p (backend)
  "Return whether BACKEND has its own effects requiring a WAL obligation.
Dirty relations, catalog changes, logical changes, replacements and recorded
durable boundaries count. An XID alone does not require a WAL obligation."
  (or (backend-dirty-relations backend)
      (let ((transaction (backend-catalog-transaction backend)))
        (and transaction (catalog-transaction-has-changes-p transaction)))
      (plusp (backend-logical-change-bytes backend))
      (let ((context (backend-wal-obligation backend)))
        (and context (or (transaction-wal-obligation-catalog-end context)
                         (transaction-wal-obligation-user-end context))))
      (transaction-has-relation-replacements-p backend)))

(declaim (special *live-operation-lock*))
(declaim (special *live-operation-cv*))
(declaim (notinline get-database database-oid))

(defun notify-live-operation-drain ()
  "Called under *LIVE-OPERATION-LOCK* when active work changes.
Only a closed gate waits for backend or credit changes. A closer takes
the same mutex before inspecting them, so it cannot miss a transition.
Other waiters still need their own broadcasts for parking, admission changes,
cancellation and shutdown even when the gate is open."
  (declare (special *live-operation-admission-open*))
  (unless *live-operation-admission-open*
    (sb-thread:condition-broadcast *live-operation-cv*)))

(defun set-backend-state (backend state)
  "Publish transaction state atomically with reload admission."
  (sb-thread:with-mutex (*live-operation-lock*)
    (when (and (eq state :in-progress) (eq (backend-state backend) :idle))
      (multiple-value-bind (seconds microseconds) (sb-ext:get-time-of-day)
        (setf (backend-transaction-start-unix backend) seconds
              (backend-transaction-start-unix-microseconds backend) (+ (* seconds 1000000) microseconds))))
    (when (eq state :idle)
      (setf (backend-transaction-start-unix backend) nil
            (backend-transaction-start-unix-microseconds backend) nil))
    (setf (backend-state backend) state)
    (notify-live-operation-drain))
  state)

(defmacro with-backend-wait-state ((backend accessor value) &body body)
  "Publish BACKEND's wait state for BODY and restore the previous value on exit.
The backend thread writes one slot. Readers may sample it without waiting on
the lock that the backend is trying to acquire."
  (let ((backend-value (gensym "BACKEND-"))
        (wait-value (gensym "WAIT-VALUE-"))
        (previous (gensym "PREVIOUS-")))
    `(let* ((,backend-value ,backend)
            (,wait-value ,value)
            (,previous (when ,backend-value (,accessor ,backend-value))))
       (unwind-protect
            (progn
              (when ,backend-value
                (setf (,accessor ,backend-value) ,wait-value))
              ,@body)
         (when ,backend-value
           (setf (,accessor ,backend-value) ,previous))))))

(defmacro with-backend-client-read-wait (&body body)
  "Mark frontend input waits for the current backend."
  `(with-backend-wait-state (*backend* backend-activity-wait-event :client-read)
     ,@body))

(defmacro with-backend-client-write-wait ((stream) &body body)
  "Mark frontend I/O while omitting buffered or discarded SQL destinations."
  (let ((destination (gensym "DESTINATION-")))
    `(let ((,destination ,stream))
       (with-backend-wait-state
           ((and *backend* (eq ,destination (backend-stream *backend*)) *backend*)
            backend-activity-wait-event :client-write)
         ,@body))))

(defun call-with-backend-io-wait (event function)
  "Expose I/O while executing FUNCTION under its existing storage ownership."
  (declare (dynamic-extent function))
  (with-backend-wait-state (*backend* backend-activity-wait-event event)
    (funcall function)))

(defun clear-statement-timeout (&optional (backend *backend*))
  (when backend (setf (backend-statement-deadline backend) nil)))

(defun arm-statement-timeout (&optional (backend *backend*))
  "Arm once after admission; parsing and the first statement share one deadline."
  (when (and backend (not (backend-statement-deadline backend)))
    (let ((milliseconds (gethash "statement_timeout" (backend-settings backend) 0)))
      (when (plusp milliseconds)
        (setf (backend-statement-deadline backend)
              (+ (get-internal-real-time)
                 (ceiling (* milliseconds internal-time-units-per-second) 1000)))))))

(defun session-deadlock-timeout-ms (backend &optional (root nil root-p))
  "Read the captured or current server default when the backend has no override."
  ;; STARTUP-CONFIGURATION is defined after transaction management loads.
  (declare (notinline startup-configuration-settings))
  (or (gethash "deadlock_timeout" (backend-settings backend))
      (let ((configuration (if root-p root (startup-capture-configuration))))
        (when configuration
          (startup-setting-value (startup-configuration-settings configuration) "deadlock_timeout")))
      1000))

(defun backend-wait-timeout ()
  "Bound cooperative waits by the statement deadline, with a short cancel poll."
  (let ((deadline (and *backend* (backend-statement-deadline *backend*))))
    (if deadline
        (max 0.001 (min 0.1 (/ (- deadline (get-internal-real-time))
                               (float internal-time-units-per-second 1d0))))
        0.1)))

(defun note-backend-wal-failure (condition)
  "Retain the first WAL failure for this backend until it terminates."
  (when (and *backend* (not (backend-wal-failure *backend*)))
    (setf (backend-wal-failure *backend*) condition))
  (values))

(defun current-backend-wal-failed-p ()
  "Return true if this backend has latched a WAL failure."
  (and *backend* (not (null (backend-wal-failure *backend*)))))

(defun deliver-backend-termination (backend)
  ;; Consume only at delivery, and let termination supersede query cancel.
  ;; A queued helper becomes a no-op if a cooperative check delivered it first.
  ;; A failed backend keeps its original WAL error; other backends still terminate.
  ;; Likewise, let the cold-cleanup owner deliver its error before process exit.
  (when (and backend (backend-termination-pending backend)
             (not (backend-wal-failure backend))
             (not (eq backend *physical-slot-cold-cleanup-owner*)))
    (setf (backend-termination-pending backend) nil
          (backend-cancel-pending backend) nil)
    (ereport-fatal "57P01" "terminating connection due to administrator command"))
  (values))

(defun check-for-interrupts ()
  "Deliver pending termination before checking statement timeout or cancel.
After a WAL failure, leave pending interrupts alone so they cannot replace it."
  (let ((backend *backend*))
    (unless backend
      (return-from check-for-interrupts nil))
    (when (or (backend-wal-failure backend)
              (eq backend *physical-slot-cold-cleanup-owner*))
      (return-from check-for-interrupts (values)))
    (when (backend-frontend-output-suppressed-reason backend)
      (check-backend-frontend-output))
    (when (backend-termination-pending backend)
      (deliver-backend-termination backend))
    (let ((deadline (backend-statement-deadline backend)))
      (when (and deadline (>= (get-internal-real-time) deadline))
        (clear-statement-timeout)
        (setf (backend-cancel-pending backend) nil)
        (ereport "57014" "canceling statement due to statement timeout")))
    (when (backend-cancel-pending backend)
      (setf (backend-cancel-pending backend) nil)
      (ereport "57014" "canceling statement due to user request"))))

(defun backend-activity-now ()
  (multiple-value-bind (seconds microseconds) (sb-ext:get-time-of-day)
    (+ (* seconds 1000000) microseconds)))

(defun publish-backend-activity-query (backend text &key queryid immutable-p)
  "Publish activity and return the bounded text for read-only reuse.
Copy caller storage unless IMMUTABLE-P guarantees it cannot change. Always
refresh the timestamp and query ID, even when Bind and Execute share text."
  (when (and backend text)
    (let ((published (if (and immutable-p (<= (length text) 1024))
                         text
                         (subseq text 0 (min 1024 (length text))))))
      (sb-thread:with-mutex (*live-operation-lock*)
        (setf (backend-activity-query backend) published
              (backend-activity-queryid backend) queryid
              (backend-activity-query-start backend) (backend-activity-now)))
      published)))

(defun finish-backend-activity-startup (backend)
  "Publish the transition to idle before the first ReadyForQuery."
  (sb-thread:with-mutex (*live-operation-lock*)
    (setf (backend-activity-starting-p backend) nil
          (backend-activity-state-change backend) (backend-activity-now)))
  (values))

(defun backend-active-query-generation (backend)
  "Identify the cancellable command under the admission lock, including while parked."
  (when (backend-executing backend)
    (backend-query-generation backend)))

(defun begin-backend-query-execution-locked (backend)
  "Publish one generation under the admission or frame mutex before checking cancellation."
  ;; Clear an idle cancel before publishing EXECUTING. A cancel request
  ;; arriving after this transition will be observed by admission waiters.
  (incf (backend-query-generation backend))
  (setf (backend-cancel-pending backend) nil
        (backend-activity-state-change backend) (backend-activity-now)
        (backend-executing backend) t)
  (values))

(defun begin-backend-query-execution (backend)
  (when backend
    (sb-thread:with-mutex (*live-operation-lock*)
      (begin-backend-query-execution-locked backend)))
  (values))

(defun end-backend-query-execution (backend)
  "Clear frontend query interrupt state after dispatch and any gate wait."
  (clear-statement-timeout backend)
  (when backend
    (flet ((finish ()
             (setf (backend-executing backend) nil
                   (backend-activity-state-change backend) (backend-activity-now)
                   (backend-cancel-pending backend) nil)))
      ;; Closure adopts a local credit before waiting. Once adopted the
      ;; global path must wake waiters, including a concurrent shutdown.
      (when (backend-frame-token backend)
        (sb-thread:with-mutex ((backend-frame-lock backend))
          (when (backend-frame-token backend)
            (finish)
            (return-from end-backend-query-execution (values)))))
      (sb-thread:with-mutex ((briefly-wait-for-mutex *live-operation-lock*))
        (finish)
        (notify-live-operation-drain))))
  (values))

(defmacro with-backend-query-execution
    ((&key (backend '*backend*) (start t) (finish t) (cleanup :direct)) &body body)
  "Capture query lifecycle controls once and guard cleanup before publication.
START and FINISH are independent. CLEANUP selects :DIRECT for in-image callers
or :QUERY-STATE for the wire dispatch's reload/shutdown cleanup lane.
:DISPATCH admits one frontend operation and finishes it before
returning its credit. A failed admission still needs the cleanup lane."
  (let ((captured (gensym "BACKEND-"))
        (start-p (gensym "START-"))
        (finish-p (gensym "FINISH-")))
    `(let ((,captured ,backend)
           (,start-p ,start)
           (,finish-p ,finish))
       (unwind-protect
            ,(if (eq cleanup :dispatch)
                 `(with-live-operation-query-dispatch (t :start-query (and ,start-p ,captured))
                    (unwind-protect
                         (progn ,@body)
                      (when (and ,captured ,finish-p)
                        (sb-sys:without-interrupts
                          (end-backend-query-execution ,captured)
                          (setf ,finish-p nil)))))
                 `(progn
                    (when (and ,captured ,start-p)
                      (begin-backend-query-execution ,captured))
                    ,@body))
         (when (and ,captured ,finish-p)
           ,(ecase cleanup
              (:direct `(end-backend-query-execution ,captured))
              ((:query-state :dispatch)
               `(let ((*backend* ,captured))
                  (with-live-operation-query-state-cleanup
                    (end-backend-query-execution ,captured))))))))))

;;; ---- pg_control: nextXid, fsynced write-ahead of XID allocation ----

(defun pgdata-path (relative)
  (pgdata-resolve-path relative *pgdata*))

(defun control-path ()
  (pgdata-path "global/pg_control"))

(defun xid-persistent-state-exists-p ()
  (let ((clog (clog-path)))
    (or (probe-file (pgdata-path "global/pg_catalog.dat"))
        (and (probe-file clog)
             (with-open-file (s clog :direction :input
                                     :element-type '(unsigned-byte 8))
               (plusp (file-length s))))
        (not (null (directory (pgdata-path "base/*")))))))

(defun load-next-xid ()
  (let ((path (control-path)))
    (if (probe-file path)
        (handler-case
            (with-physical-image-input (s path :direction :input :if-does-not-exist nil)
              (let* ((line (read-line s nil nil))
                     (xid (and line (parse-integer line :junk-allowed nil))))
                (unless (and xid
                             (<= +first-normal-xid+ xid +max-xid-one-past+)
                             (null (read-line s nil nil)))
                  (error "invalid next XID value"))
                xid))
          (error (e)
            (error "cannot load XID control file ~a: ~a" path e)))
        (progn
          (when (xid-persistent-state-exists-p)
            (error "XID control file ~a is missing while persistent database state exists"
                   path))
          +first-normal-xid+))))

(defvar *xid-batch-end* +first-normal-xid+)

(defun save-next-xid (&key (fsync-function #'sb-posix:fsync)
                        (rename-function #'sb-posix:rename)
                        (fsync-directory-function #'fsync-directory))
  (with-atomic-output (stream
                       (control-path)
                       (pgdata-path "global/pg_control.tmp")
                       (pgdata-path "global/")
                       :fsync-function fsync-function
                       :rename-function rename-function
                       :fsync-directory-function fsync-directory-function)
    (format stream "~a~%" *xid-batch-end*)))
