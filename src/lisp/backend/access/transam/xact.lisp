;;;; Backend transaction, activity and persisted transaction ID state.

(in-package #:pg)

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
      (multiple-value-bind (microseconds seconds) (current-unix-microseconds)
        (setf (backend-transaction-start-unix backend) seconds
              (backend-transaction-start-unix-microseconds backend) microseconds)))
    (when (eq state :idle)
      (setf (backend-transaction-start-unix backend) nil
            (backend-transaction-start-unix-microseconds backend) nil))
    (setf (backend-state backend) state)
    (notify-live-operation-drain))
  state)

(defun session-deadlock-timeout-ms (backend &optional (root nil root-p))
  "Read the captured or current server default when the backend has no override."
  ;; STARTUP-CONFIGURATION is defined after transaction management loads.
  (declare (notinline startup-configuration-settings))
  (or (gethash "deadlock_timeout" (backend-settings backend))
      (let ((configuration (if root-p root (startup-capture-configuration))))
        (when configuration
          (startup-setting-value (startup-configuration-settings configuration) "deadlock_timeout")))
      1000))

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
              (backend-activity-query-start backend) (current-unix-microseconds)))
      published)))

(defun finish-backend-activity-startup (backend)
  "Publish the transition to idle before the first ReadyForQuery."
  (sb-thread:with-mutex (*live-operation-lock*)
    (setf (backend-activity-starting-p backend) nil
          (backend-activity-state-change backend) (current-unix-microseconds)))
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
        (backend-activity-state-change backend) (current-unix-microseconds)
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
                   (backend-activity-state-change backend) (current-unix-microseconds)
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
