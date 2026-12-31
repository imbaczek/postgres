;;;; Prepare one owned configuration and publish it only after rechecking its installation basis.

(in-package #:pg)

(defun startup-check-retired-storage ()
  ;; Require the primary writer to be retired and any page, CLOG, or WAL
  ;; temporary cleanup work to be finished before startup.
  (require-primary-wal-writer-retired)
  (wal-require-no-pending-storage)
  (sb-thread:with-mutex (*wal-lock*)
    (wal-require-no-temp-cleanup-under-lock))
  (values))

(defun startup-check-cold-installation-state ()
  "Require no page, CLOG or WAL temporary cleanup debt before a cold stage.
Then check the cached handles and workers under startup exclusion."
  (startup-check-retired-storage)
  (unless (and (not *wal-ready*) (not *wal-output-stream*) (not *catalog*)
               (not *clog-stream*) (zerop (hash-table-count *relation-streams*))
               (not *physical-recovery-state*) (not *physical-receive-store*)
               (not *physical-follow-runtime*) (not *physical-follow-operation*)
               (not *physical-follow-desired-worker*) (not *physical-follow-controller-worker*)
               (not *physical-restartpoint-worker*) (not *swank-listener-enabled-p*)
               (not (shutdown-in-progress-p)))
    (error "startup configuration requires storage and workers to remain uninitialized"))
  (values))

(defun startup-resource-capacity-plan (settings)
  "Plan the installed tuple and relation lock capacities from startup settings.
All five fields use active settings. Prepared transactions are accepted only
when the validated setting is zero."
  (startup-check-feature-support settings)
  (let ((parameters (make-resource-parameters
                     (startup-setting-value settings "max_connections")
                     (startup-setting-value settings "max_worker_processes")
                     (startup-setting-value settings "max_wal_senders")
                     (startup-setting-value settings "max_prepared_transactions")
                     (startup-setting-value settings "max_locks_per_transaction"))))
    (multiple-value-bind (objects owners) (resource-lock-capacities parameters)
      (values parameters objects owners))))

(defun startup-check-connection-limits (settings)
  "Check reserved connection slots and plan the process and lock capacities."
  (let ((connections (startup-setting-value settings "max_connections"))
        (reserved (startup-setting-value settings "reserved_connections"))
        (superuser (startup-setting-value settings "superuser_reserved_connections")))
    (unless (< (+ reserved superuser) connections)
      (error "reserved_connections plus superuser_reserved_connections must be less than max_connections"))
    (startup-resource-capacity-plan settings)))

(defun startup-install-resource-capacity (settings)
  "Install the tuple, relation limits and managed-worker slots once at startup.
Check existing relation registrations before publishing under the relation and
worker locks. Auxiliary services have separate lifecycles and do not consume
these slots."
  (multiple-value-bind (parameters objects owners) (startup-resource-capacity-plan settings)
    (let ((slots (make-array (resource-parameters-workers parameters) :initial-element nil)))
      (with-relation-registry ()
        (sb-thread:with-mutex (*managed-worker-lock*)
          (when (or *installed-resource-parameters* *managed-worker-slots*)
            (error "resource capacity is already installed; restart is required"))
          (when (shutdown-in-progress-p)
            (error "cannot install resource capacity during shutdown"))
          (multiple-value-bind (used-objects used-owners) (relation-resource-footprint-under-lock)
            (unless (and (<= used-objects objects) (<= used-owners owners))
              (error "installed resource capacity cannot cover existing relation registrations")))
          (sb-sys:without-interrupts
            (setf *relation-lock-object-limit* objects
                  *relation-lock-owner-limit* owners
                  *managed-worker-slots* slots
                  *managed-worker-registration-closed-p* nil
                  *installed-resource-parameters* parameters)))))
    parameters))

(defun startup-prepare-installation-from-basis
    (settings native overrides basis policy supplied-p)
  "Prepare owned configuration values against BASIS.
Use its root and follow state throughout preparation; its source is the
candidate's predecessor, not a claim on the current source. Prepare an owned
synchronous configuration plan against the same source and generation."
  (let* ((installed (startup-installation-basis-root basis))
         (predecessor (when installed (startup-configuration-identity installed)))
         (owned-settings (startup-copy-input settings))
         (owned-native (startup-copy-input native))
         (owned-overrides (startup-copy-input overrides))
         (authentication (authentication-copy-policy
                          (if supplied-p policy
                              (when (and installed (startup-configuration-authentication installed))
                                (authentication-read-policy owned-settings)))))
         (resources (startup-check-connection-limits owned-settings))
         (slot-policy (startup-effective-slot-policy owned-settings owned-native))
         (desired (physical-follow-plan-settings-from-basis
                   owned-settings (startup-installation-basis-desired basis)
                   (startup-installation-basis-timeline-policy basis)
                   (startup-installation-basis-managed-p basis))))
    (make-startup-configuration
     :predecessor predecessor :source-predecessor (startup-installation-basis-source basis)
     :sync-plan (prepare-sync-replication-configuration
                 (startup-setting-value owned-settings "synchronous_standby_names")
                 (startup-installation-basis-source basis)
                 (startup-installation-basis-source basis)
                 (startup-installation-basis-sync-generation basis))
     :settings owned-settings :native owned-native
     :overrides owned-overrides :authentication authentication :desired desired
     :resources resources :slot-policy slot-policy
     :timeout (startup-setting-value owned-settings "checkpoint_timeout")
     :keep-mb (startup-setting-value owned-settings "wal_keep_size")
     :wal-bytes (* 1024 1024 (startup-setting-value owned-settings "max_wal_size"))
     :hot-standby (startup-setting-value owned-settings "hot_standby")
     :wal-level (if (equal "logical" (startup-setting-value owned-settings "wal_level")) :logical :replica)
     :max-slots (startup-setting-value owned-settings "max_replication_slots")
     :max-connections (startup-setting-value owned-settings "max_connections")
     :max-senders (startup-setting-value owned-settings "max_wal_senders"))))

(defun startup-prepare-installation (settings native overrides &optional (policy nil supplied-p))
  "Prepare an installation against one captured configuration generation."
  (let ((basis (startup-capture-installation-basis)))
    (startup-prepare-installation-from-basis
     settings native overrides basis policy supplied-p)))

(defun startup-check-predecessors (root-identity source-identity)
  (let ((source (startup-current-source-incarnation))
        (installed (startup-capture-configuration)))
    (unless (eq root-identity (when installed (startup-configuration-identity installed)))
      (error 'startup-configuration-changed
             :format-control "configuration generation changed before installation"))
    (unless (eql source-identity source)
      (error 'startup-configuration-changed
             :format-control "replication source changed before configuration installation")))
  (values))

(defun startup-check-installation-predecessor (candidate)
  "Reject a candidate whose root or source predecessor changed."
  (startup-check-predecessors (startup-configuration-predecessor candidate)
                              (startup-configuration-source-predecessor candidate)))

(defun startup-check-synchronous-predecessor (candidate)
  "Translate a stale synchronous plan into a configuration retry."
  (handler-case
      (sync-replication-check-prepared-configuration (startup-configuration-sync-plan candidate))
    (sync-replication-configuration-changed ()
      (error 'startup-configuration-changed
             :format-control "synchronous replication changed before configuration installation")))
  (values))

(defun startup-publish-configuration (candidate)
  "Publish prepared values and the root under the root mutex.
The caller supplies publication exclusion; readers capture the installed root
for coherent settings."
  (sb-thread:with-mutex (*startup-configuration-lock*)
    (setf *authentication-policy* (startup-configuration-authentication candidate)
          *startup-server-settings* (startup-configuration-settings candidate)
          *startup-native-inputs* (startup-configuration-native candidate)
          *startup-command-overrides* (startup-configuration-overrides candidate)
          *enable-hot-standby* (startup-configuration-hot-standby candidate)
          *wal-level* (startup-configuration-wal-level candidate)
          *wal-keep-size-mb* (startup-configuration-keep-mb candidate)
          *physical-restartpoint-timeout* (startup-configuration-timeout candidate)
          *physical-restartpoint-wal-bytes* (startup-configuration-wal-bytes candidate)
          *max-slot-wal-keep-bytes* (wal-slot-retention-policy-limit (startup-configuration-slot-policy candidate))
          *wal-slot-retention-policy* (startup-configuration-slot-policy candidate)
          *max-replication-slots* (startup-configuration-max-slots candidate)
          *max-connections* (startup-configuration-max-connections candidate)
          *max-wal-senders* (startup-configuration-max-senders candidate)
          *startup-installed-configuration* candidate))
  (values))

(defun startup-check-installed-capacity (candidate)
  "Check CANDIDATE's resource tuple against the capacity actually installed."
  (unless (and *installed-resource-parameters*
               (equal (resource-parameters-values *installed-resource-parameters*)
                      (resource-parameters-values (startup-configuration-resources candidate))))
    (error "configuration differs from installed resource capacity"))
  (values))

(defun startup-check-postmaster-values (candidate installed)
  "Check all postmaster settings against their active installed values."
  (let* ((old (startup-configuration-settings installed))
         (new (startup-configuration-settings candidate))
         (defaults (startup-default-settings
                    (startup-setting-value old "data_directory"))))
    (dolist (spec *startup-setting-specs*)
      (when (eq :postmaster (startup-setting-descriptor-context spec))
        (let ((name (startup-setting-descriptor-name spec)))
          (unless (equal (getf (or (gethash name old) (gethash name defaults)) :value)
                         (startup-setting-value new name))
            (error "configuration parameter ~a requires restart" name))))))
  (values))

(defun startup-check-installation-boundary (candidate boundary)
  "Check the explicit initial, authentication or runtime installation boundary.
Runtime requires installed capacity, unchanged postmaster values, complete
authentication and an initialized source."
  (let ((installed (startup-capture-configuration)))
    (ecase boundary
      (:initial
       (when (or installed *installed-resource-parameters* *postmaster-data-lock*
                 (startup-current-source-incarnation)
                 (startup-configuration-authentication candidate))
         (error "initial configuration requires an uninitialized process"))
       (startup-check-cold-installation-state))
      ((:authentication :runtime)
       (unless installed (error "configuration requires an installed root"))
       (startup-check-installed-capacity candidate)
       (startup-check-postmaster-values candidate installed)
       (unless (authentication-policy-settings-p (startup-configuration-authentication candidate)
                                                 (startup-configuration-settings candidate))
         (error "configuration requires complete authentication"))
       (ecase boundary
         (:authentication
          (when (or (startup-configuration-authentication installed)
                    (startup-current-source-incarnation))
            (error "authentication completion requires the initial configuration"))
          (startup-check-cold-installation-state))
         (:runtime
          (unless (and (startup-current-source-incarnation)
                       (authentication-complete-policy-p
                        (startup-configuration-authentication installed)))
            (error "runtime configuration requires initialized source and authentication")))))))
  (values))

(defun startup-check-installation-ownership (candidate)
  "Require CANDIDATE's data directory to match current PGDATA ownership."
  (let ((owned *postmaster-pid-directory*)
        (directory (startup-setting-value (startup-configuration-settings candidate)
                                          "data_directory")))
    (unless (and owned *postmaster-data-lock*
                 (open-stream-p *postmaster-data-lock*)
                 (postmaster-pid-owned-p)
                 (equal owned (ignore-errors (truename *pgdata*)))
                 (equal owned (ignore-errors (truename directory))))
      (error "configuration requires current PGDATA ownership")))
  (values))

(defun startup-call-with-prepared-installation (candidate preflight claim-preflight publication-preflight)
  "Publish CANDIDATE's root, desired generation and synchronous plan together.
Check root, source and synchronous predecessors before and after the managed
claim. Translate a final sender-lock stale check so reload can prepare again."
  (check-type candidate startup-configuration)
  (handler-case
      (physical-follow-call-with-prepared-install
       (startup-configuration-desired candidate)
       (lambda () (startup-publish-configuration candidate))
       (lambda ()
         (startup-check-installation-predecessor candidate)
         (startup-check-synchronous-predecessor candidate)
         (when preflight (funcall preflight)))
       claim-preflight publication-preflight
       (lambda (publish)
         (sync-replication-publish-prepared-configuration
          (startup-configuration-sync-plan candidate) :publication publish)))
    (sync-replication-configuration-changed ()
      (error 'startup-configuration-changed
             :format-control "synchronous replication changed during configuration publication")))
  (notify-primary-wal-writer-configuration)
  candidate)

(defun startup-commit-installation-at-boundary (candidate boundary)
  "Commit CANDIDATE after boundary-specific stage checks and, where required,
PGDATA ownership checks."
  (let ((ownership-check
          (unless (eq :initial boundary)
            (lambda () (startup-check-installation-ownership candidate)))))
    (startup-call-with-prepared-installation
     candidate
     (lambda () (startup-check-installation-boundary candidate boundary))
     (when ownership-check
       (lambda ()
         (funcall ownership-check)
         (physical-follow-check-managed-claim-base (startup-configuration-desired candidate))))
     ownership-check)))

(defun startup-install-initial-settings (settings native overrides)
  "Install the initial settings before storage, ownership and authentication."
  (startup-commit-installation-at-boundary
   (startup-prepare-installation settings native overrides nil) :initial)
  settings)

(defun startup-complete-authentication ()
  "Complete authentication for the initial root after acquiring PGDATA ownership.
Check the cold stage and ownership before creating default policy files."
  (let* ((basis (startup-capture-installation-basis))
         (installed (startup-installation-basis-root basis)))
    (unless installed (error "authentication completion requires an initial configuration"))
    (let ((settings (startup-configuration-settings installed)))
      ;; Ownership and cold-stage checks precede default policy file creation.
      (startup-check-predecessors (startup-configuration-identity installed)
                                  (startup-installation-basis-source basis))
      (when (or (startup-configuration-authentication installed)
                (startup-current-source-incarnation))
        (error "authentication completion requires the initial configuration"))
      (startup-check-installed-capacity installed)
      (startup-check-installation-ownership installed)
      (startup-check-cold-installation-state)
      (startup-commit-installation-at-boundary
       (startup-prepare-installation-from-basis
        settings (startup-configuration-native installed)
        (startup-configuration-overrides installed) basis
        (authentication-prepare-startup settings) t)
       :authentication))))

(defun startup-commit-installation (candidate)
  "Check and publish a complete runtime configuration."
  (startup-commit-installation-at-boundary candidate :runtime))

(defun startup-install-settings (settings native overrides &optional (policy nil supplied-p))
  "Prepare and install owned settings; return the original SETTINGS.
Publication uses the generation fence. Code reload still drains live operations."
  (startup-commit-installation
   (if supplied-p
       (startup-prepare-installation settings native overrides policy)
       (startup-prepare-installation settings native overrides)))
  settings)

(defun startup-prepare-reload-installation ()
  "Prepare a validated reload candidate and settings without publishing them.
Capture one basis before file I/O. Postmaster values remain active with pending
restart recorded; a newly added setting uses its boot default as the old value.
Component tests can use this preparer; production reload commits through the
strict runtime boundary."
  (let* ((basis (startup-capture-installation-basis))
         (base (startup-installation-basis-root basis)))
    (when base
      (let* ((native (startup-configuration-native base))
             (overrides (startup-configuration-overrides base))
             (settings (startup-configuration-settings base))
             (candidate (startup-load-settings native overrides *pgdata*))
             (defaults (startup-default-settings (namestring *pgdata*))))
        (dolist (spec *startup-setting-specs*)
          (let* ((name (startup-setting-descriptor-name spec))
                 (old (or (gethash name settings) (gethash name defaults)))
                 (new (gethash name candidate)))
            ;; SelectConfigFiles locks the resolved data path above file priority.
            (when (string= name "data_directory")
              (setf new (list :value (getf old :value) :source :override)
                    (gethash name candidate) new))
            (when (and (eq (startup-setting-descriptor-context spec) :postmaster)
                       (or (not (equal (getf old :value) (getf new :value)))
                           ;; C marks removal even when the file held the boot value.
                           (and (eq (getf old :source) :file)
                                (eq (getf new :source) :default))))
              (setf (gethash name candidate)
                    (list* :pending-restart t :desired-value (getf new :value) (copy-list old)))
              (admin-log "configuration parameter ~a requires restart" name))))
        (values
         (startup-prepare-installation-from-basis candidate native overrides basis nil nil)
         candidate)))))

(defun startup-reload-settings-under-definition-lock ()
  "Capture, prepare and commit a full reload while definition exclusion is held.
This configuration path does not take live admission or the code reload lock."
  (check-reload-service-running)
  (multiple-value-bind (candidate settings) (startup-prepare-reload-installation)
    (when candidate
      (startup-commit-installation candidate)
      settings)))

(defun startup-reload-settings ()
  (call-with-reload-definitions 'startup-reload-settings-under-definition-lock))
