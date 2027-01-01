;;;; Backend and savepoint records shared by storage and transaction control.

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
  ;; Set at admission. Later grants cannot widen a maintenance-only session.
  maintenance-only-p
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
