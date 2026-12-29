;;;; Startup configuration inputs and typed settings used by the native server.
(in-package #:pg)

(declaim (special *authentication-policy*))

(declaim (ftype function authentication-read-policy startup-capture-installation-basis
                startup-current-source-incarnation physical-follow-plan-settings-from-basis
                authentication-complete-policy-p authentication-policy-settings-p authentication-prepare-startup
                startup-check-cold-installation-state postmaster-pid-owned-p physical-follow-check-managed-claim-base))

(defvar *startup-server-settings* nil)

(defvar *startup-native-inputs* nil)

(defvar *startup-command-overrides* nil)

(define-condition startup-configuration-changed (simple-error) ())

(defstruct startup-installation-basis
  "Transient snapshot of the actual root, desired generation, source, synchronous
generation, timeline policy and managed claim used to prepare one candidate."
  (root nil :read-only t) (desired nil :read-only t) (source nil :read-only t)
  (timeline-policy nil :read-only t) (managed-p nil :read-only t)
  (sync-generation nil :read-only t))

(defstruct startup-configuration
  ;; Each root has a fresh identity and stores predecessor identities, not an
  ;; earlier root. SOURCE-PREDECESSOR is historical: capture the actual source
  ;; again for the next candidate. Inputs and authentication are owned copies;
  ;; desired may reuse an unchanged generation. Resources are validated, not
  ;; the installed live capacity.
  (identity (gensym "CONFIGURATION-") :read-only t)
  (predecessor nil :read-only t)
  (source-predecessor nil :read-only t)
  (settings nil :read-only t) (native nil :read-only t) (overrides nil :read-only t)
  (authentication nil :read-only t) (desired nil :read-only t)
  ;; Owned prepared names and predecessor; treat the plan as opaque after prepare.
  (sync-plan nil :read-only t)
  (slot-policy nil :read-only t) (resources nil :read-only t)
  (timeout 0 :read-only t) (wal-bytes 0 :read-only t) (keep-mb 0 :read-only t)
  (hot-standby nil :read-only t) (wal-level nil :read-only t)
  (max-slots 0 :read-only t) (max-connections 0 :read-only t) (max-senders 0 :read-only t))

(defvar *startup-installed-configuration* nil)

(defvar *startup-configuration-lock* (sb-thread:make-mutex :name "installed configuration"))

(defun startup-capture-configuration ()
  "Capture the installed root, or NIL if configuration is uninstalled.
Hold the root mutex only for the pointer read; callers use the root after release."
  (sb-thread:with-mutex (*startup-configuration-lock*)
    *startup-installed-configuration*))

(defun startup-require-configuration ()
  "Return the installed root or signal that configuration is uninstalled."
  (or (startup-capture-configuration)
      (error "server configuration is not installed")))

(defun startup-retention-inputs ()
  "Return policy and keep size from one required installed configuration.
A missing root is an error; there is no fallback to globals."
  (let ((configuration (startup-require-configuration)))
    (values (startup-configuration-slot-policy configuration)
            (startup-configuration-keep-mb configuration))))

(defun startup-primary-wal-archive-enabled-p ()
  (let ((configuration (startup-capture-configuration)))
    (and configuration
         (member (startup-setting-value (startup-configuration-settings configuration) "archive_mode")
                 '("on" "always") :test #'equal))))

(defun startup-standby-wal-archive-enabled-p ()
  (let ((configuration (startup-capture-configuration)))
    (and configuration
         (equal "always" (startup-setting-value
                          (startup-configuration-settings configuration) "archive_mode")))))

(defun startup-archive-command ()
  (let ((configuration (startup-capture-configuration)))
    (when configuration
      (startup-setting-value (startup-configuration-settings configuration) "archive_command"))))

(defun startup-restore-command ()
  (let ((configuration (startup-capture-configuration)))
    (when configuration
      (startup-setting-value (startup-configuration-settings configuration) "restore_command"))))

(defun startup-wal-writer-settings ()
  "Read writer delay and flush threshold from one installed configuration root."
  (let ((settings (startup-configuration-settings (startup-require-configuration))))
    (values (startup-setting-value settings "wal_writer_delay")
            (startup-setting-value settings "wal_writer_flush_after"))))

(defun startup-checkpoint-commit-ts-facts ()
  "Capture commit timestamp facts from the installed configuration.
No installed configuration leaves the facts unknown. Enabled tracking is not
supported, so a canonical off setting establishes invalid XIDs (0/0)."
  (let ((configuration (startup-capture-configuration)))
    (when configuration
      (let ((settings (startup-configuration-settings configuration)))
        (unless (hash-table-p settings)
          (error "invalid installed commit timestamp policy"))
        (let* ((entry (gethash "track_commit_timestamp" settings))
               (length (and (listp entry) (list-length entry))))
          (unless (and length (evenp length)
                       (= 1 (loop for key in entry by #'cddr count (eq key :value)))
                       (null (startup-setting-value settings "track_commit_timestamp")))
            (error "invalid installed commit timestamp policy"))))
      (list :oldest-commit-ts-xid 0 :newest-commit-ts-xid 0))))

(defun startup-full-page-writes-policy (&optional (configuration (startup-capture-configuration)))
  "Return the installed desired FPW policy and a presence flag.
CONFIGURATION may be an already captured root. No root returns NIL/NIL;
a present NIL value means known OFF."
  (when configuration
    (let ((settings (startup-configuration-settings configuration)))
      (unless (hash-table-p settings)
        (error "invalid installed full page writes policy"))
      (let* ((entry (gethash "full_page_writes" settings))
             (length (and (listp entry) (list-length entry))))
        (unless (and length (evenp length)
                     (= 1 (loop for key in entry by #'cddr count (eq key :value)))
                     (member (getf entry :value) '(nil t)))
          (error "invalid installed full page writes policy"))
        (values (getf entry :value) t)))))

(defun startup-promotion-fpw-policy-arguments ()
  "Return promotion arguments for the installed policy, preserving known OFF."
  (multiple-value-bind (enabled known) (startup-full-page-writes-policy)
    (when known (list :promotion-full-page-writes enabled))))

(defun startup-promotion-policy-arguments ()
  "Capture one installed root and return FPW, logical status and configured WAL level.
Return NIL if no root is installed. Logical status follows the configured level;
promotion separately rejects logical slots until their restoration is supported."
  (let ((configuration (startup-capture-configuration)))
    (when configuration
      (let ((level (startup-configuration-wal-level configuration)))
        (unless (member level '(:replica :logical))
          (error "invalid installed promotion logical policy"))
        (list :promotion-full-page-writes (startup-full-page-writes-policy configuration)
              :promotion-logical-decoding-enabled (eq level :logical)
              :promotion-wal-level level)))))

(defun startup-copy-input (value)
  "Copy mutable storage in configuration input trees.
Reject unsupported objects without printing their contents."
  (typecase value
    (hash-table
     (let ((copy (make-hash-table :test (hash-table-test value))))
       (maphash (lambda (key item)
                  (setf (gethash (startup-copy-input key) copy) (startup-copy-input item)))
                value)
       copy))
    (cons (cons (startup-copy-input (car value)) (startup-copy-input (cdr value))))
    (vector
     (let ((copy (copy-seq value)))
       (dotimes (index (length copy) copy)
         (setf (aref copy index) (startup-copy-input (aref copy index))))))
    ((or null symbol number character pathname) value)
    (t (error "unsupported configuration input object"))))

(declaim (ftype function authentication-copy-policy))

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

(declaim (special *managed-worker-slots* *managed-worker-lock*
                  *managed-worker-registration-closed-p*))

(declaim (special *physical-restartpoint-timeout* *physical-restartpoint-wal-bytes*))

(declaim (ftype function directory-pathname parse-port-arg parse-query-temp-file-limit-bytes
                parse-query-sort-arena-limit-bytes parse-slot-wal-keep-bytes
                parse-bind-address-arg))

(defparameter *startup-recovery-target-settings*
  '("recovery_target" "recovery_target_lsn" "recovery_target_name"
    "recovery_target_time" "recovery_target_xid")
  "Mutually exclusive target selectors in startup parser order.")

(defstruct (startup-setting-descriptor
            (:constructor make-startup-setting-descriptor
                (name context kind boot &optional minimum maximum unit)))
  (name nil :read-only t)
  (context nil :read-only t)
  (kind nil :read-only t)
  (boot nil :read-only t)
  (minimum nil :read-only t)
  (maximum nil :read-only t)
  (unit nil :read-only t))

(defparameter *startup-setting-specs*
  (list
   (make-startup-setting-descriptor "port" :postmaster :integer "5433" 1 65535 nil)
   (make-startup-setting-descriptor "listen_addresses" :postmaster :string "127.0.0.1")
   (make-startup-setting-descriptor "data_directory" :postmaster :string nil)
   (make-startup-setting-descriptor "hba_file" :postmaster :string nil)
   (make-startup-setting-descriptor "ident_file" :postmaster :string nil)
   (make-startup-setting-descriptor "cluster_name" :postmaster :string "")
   (make-startup-setting-descriptor "archive_mode" :postmaster :archive-mode "off")
   (make-startup-setting-descriptor "archive_command" :sighup :string "")
   (make-startup-setting-descriptor "restore_command" :sighup :string "")
   (make-startup-setting-descriptor "primary_conninfo" :sighup :conninfo "")
   (make-startup-setting-descriptor "primary_slot_name" :sighup :slot "")
   (make-startup-setting-descriptor "synchronous_standby_names" :sighup :standby-names "")
   (make-startup-setting-descriptor "synchronous_commit" :user :synchronous-commit "on")
   (make-startup-setting-descriptor "application_name" :user :string "")
   (make-startup-setting-descriptor "deadlock_timeout" :superuser :integer "1000" 1 2147483647 :milliseconds)
   (make-startup-setting-descriptor "recovery_target_timeline" :postmaster :timeline "latest")
   (make-startup-setting-descriptor "hot_standby" :postmaster :boolean "on")
   (make-startup-setting-descriptor "hot_standby_feedback" :sighup :boolean "off")
   (make-startup-setting-descriptor "wal_receiver_status_interval" :sighup :integer "10" 0 2147483 :seconds)
   (make-startup-setting-descriptor "wal_level" :postmaster :wal-level "replica")
   (make-startup-setting-descriptor "wal_log_hints" :postmaster :boolean "off")
   (make-startup-setting-descriptor "full_page_writes" :sighup :boolean "on")
   (make-startup-setting-descriptor "pg_lisp.build_revision" :postmaster :string "")
   (make-startup-setting-descriptor "pg_stat_statements.enabled" :postmaster :boolean "off")
   (make-startup-setting-descriptor "pg_stat_statements.max" :postmaster :integer "5000" 1 2147483647 nil)
   (make-startup-setting-descriptor "pg_stat_statements.max_text_bytes"
                                    :postmaster :integer "1048576" 0 2147483647 nil)
   (make-startup-setting-descriptor "authentication_timeout" :sighup :integer "60" 1 600 :seconds)
   (make-startup-setting-descriptor "max_connections" :postmaster :integer "100" 1 262143 nil)
   (make-startup-setting-descriptor "max_wal_senders" :postmaster :integer "10" 0 262143 nil)
   (make-startup-setting-descriptor "max_worker_processes" :postmaster :integer "8" 0 262143 nil)
   (make-startup-setting-descriptor "log_hostname" :sighup :boolean "off")
   (make-startup-setting-descriptor "autovacuum" :sighup :boolean "on")
   (make-startup-setting-descriptor "autovacuum_freeze_max_age"
                                    :postmaster :integer "200000000" 100000 2000000000 nil)
   (make-startup-setting-descriptor "autovacuum_analyze_scale_factor" :sighup :real "0.1" 0 100 nil)
   (make-startup-setting-descriptor "autovacuum_analyze_threshold" :sighup :integer "50" 0 2147483647 nil)
   (make-startup-setting-descriptor "autovacuum_vacuum_scale_factor" :sighup :real "0.2" 0 100 nil)
   (make-startup-setting-descriptor "autovacuum_vacuum_insert_scale_factor" :sighup :real "0.2" 0 100 nil)
   (make-startup-setting-descriptor "autovacuum_vacuum_threshold" :sighup :integer "50" 0 2147483647 nil)
   (make-startup-setting-descriptor "autovacuum_vacuum_insert_threshold" :sighup :integer "1000" -1 2147483647 nil)
   (make-startup-setting-descriptor "autovacuum_vacuum_max_threshold" :sighup :integer "100000000" -1 2147483647 nil)
   (make-startup-setting-descriptor "max_prepared_transactions" :postmaster :integer "0" 0 262143 nil)
   (make-startup-setting-descriptor "track_commit_timestamp" :postmaster :boolean "off")
   (make-startup-setting-descriptor "recovery_target_action" :postmaster :target-action "pause")
   (make-startup-setting-descriptor "recovery_target_inclusive" :postmaster :boolean "on")
   (make-startup-setting-descriptor "recovery_target" :postmaster :string "")
   (make-startup-setting-descriptor "recovery_target_lsn" :postmaster :string "")
   (make-startup-setting-descriptor "recovery_target_name" :postmaster :string "")
   (make-startup-setting-descriptor "recovery_target_time" :postmaster :string "")
   (make-startup-setting-descriptor "recovery_target_xid" :postmaster :string "")
   (make-startup-setting-descriptor "max_locks_per_transaction" :postmaster :integer "128" 10 2147483647 nil)
   (make-startup-setting-descriptor "reserved_connections" :postmaster :integer "0" 0 262143 nil)
   (make-startup-setting-descriptor "superuser_reserved_connections" :postmaster :integer "3" 0 262143 nil)
   (make-startup-setting-descriptor "max_replication_slots" :postmaster :integer "10" 0 262143 nil)
   (make-startup-setting-descriptor "wal_writer_delay" :sighup :integer "200" 1 10000 :milliseconds)
   (make-startup-setting-descriptor "wal_writer_flush_after" :sighup :integer "128" 0 2147483647 :xblocks)
   (make-startup-setting-descriptor "checkpoint_timeout" :sighup :integer "300" 30 86400 :seconds)
   (make-startup-setting-descriptor "max_wal_size" :sighup :integer "1024" 2 2147483647 :megabytes)
   (make-startup-setting-descriptor "wal_keep_size" :sighup :integer "0" 0 2147483647 :megabytes)
   (make-startup-setting-descriptor "max_slot_wal_keep_size" :sighup :integer "-1" -1 2147483647 :megabytes)))

(defun index-setting-descriptors (specs)
  "Index the first descriptor for each name, preserving the ordered specification list."
  (let ((by-name (make-hash-table :test 'equal :size (length specs))))
    (dolist (spec specs by-name)
      (let ((name (startup-setting-descriptor-name spec)))
        (unless (gethash name by-name)
          (setf (gethash name by-name) spec))))))

(defparameter *startup-setting-specs-by-name*
  (index-setting-descriptors *startup-setting-specs*))

(defun find-startup-setting (name)
  (values (gethash (string name) *startup-setting-specs-by-name*)))

(defun startup-parse-recovery-timeline (text)
  "Parse exact current or latest, or a complete nonzero 32-bit timeline ID."
  (when (find (code-char 0) text) (error "NUL in recovery_target_timeline"))
  (cond ((string= text "current") :current)
        ((string= text "latest") :latest)
        (t (let ((timeline (port-parse-unsigned-base-zero text)))
             (unless (and timeline (<= 1 timeline 4294967295))
               (error "invalid recovery_target_timeline ~s" text))
             timeline))))

(defun startup-numeric-prefix (text)
  (port-numeric-prefix text))

(defun startup-parse-integer-setting (name text minimum maximum base-unit)
  "Match parse_int rounding, including conversion via the next smaller unit."
  (multiple-value-bind (number unit) (startup-numeric-prefix text)
    (unless (zerop (length unit))
      (let* ((table (ecase base-unit
                      (:milliseconds '(("d" 86400000d0) ("h" 3600000d0) ("min" 60000d0)
                                       ("s" 1000d0) ("ms" 1d0) ("us" 0.001d0)))
                      (:seconds '(("d" 86400d0) ("h" 3600d0) ("min" 60d0)
                                  ("s" 1d0) ("ms" 0.001d0) ("us" 0.000001d0)))
                      (:xblocks '(("TB" 134217728d0) ("GB" 131072d0) ("MB" 128d0)
                                  ("kB" 0.125d0) ("B" 0.0001220703125d0)))
                      (:kilobytes '(("TB" 1073741824d0) ("GB" 1048576d0) ("MB" 1024d0)
                                    ("kB" 1d0) ("B" 0.0009765625d0)))
                      (:megabytes '(("TB" 1048576d0) ("GB" 1024d0) ("MB" 1d0)
                                    ("kB" 0.0009765625d0) ("B" 0.00000095367431640625d0)))
                      ((nil) nil)))
             (position (position unit table :key #'first :test #'string=)))
        (unless position (error "invalid unit in configuration parameter ~a: ~s" name text))
        (setf number (* number (second (nth position table))))
        (when (< (1+ position) (length table))
          (let ((smaller (second (nth (1+ position) table))))
            (setf number (* (round (/ number smaller)) smaller))))))
    (let ((integer (round number)))
      (unless (<= minimum integer maximum)
        (error "configuration parameter ~a out of range: ~s" name text))
      integer)))

(defun startup-parse-boolean-setting (text)
  "Parse a GUC Boolean, rejecting edge ASCII whitespace unlike SQL casts."
  (when (or (zerop (length text))
            (member (char-code (char text 0)) '(9 10 11 12 13 32))
            (member (char-code (char text (1- (length text)))) '(9 10 11 12 13 32)))
    (error "invalid boolean configuration value ~s" text))
  (sql-cast-boolean-input text))

(declaim (ftype function physical-follow-configured-slot physical-follow-plan-settings
                physical-follow-call-with-desired-install))

(defun startup-render-conninfo (bytes)
  (handler-case
      (let ((text (bytes->string bytes)))
        (if (equalp bytes (string->bytes text)) text (copy-seq bytes)))
    (error () (copy-seq bytes))))

(defun startup-setting-text (name value &optional (archive-mode "off"))
  (when (and (equal name "archive_command") (equal archive-mode "off"))
    (return-from startup-setting-text "(disabled)"))
  (let ((spec (find-startup-setting name)))
    (case (and spec (startup-setting-descriptor-kind spec))
      (:boolean (if value "on" "off"))
      (:real (sql-float-output value :float8))
      (:conninfo (startup-render-conninfo value))
      (t (princ-to-string value)))))

(defun guc-clean-ascii-octets (octets)
  "Render printable ASCII directly and escape each other byte as hexadecimal."
  (with-output-to-string (output)
    (loop for byte across octets
          do (if (<= 32 byte 126)
                 (write-char (code-char byte) output)
                 (format output "\\x~(~2,'0x~)" byte)))))

(defun startup-input-octets (input)
  "Encode text as UTF-8 or copy already parsed octets without reencoding."
  (etypecase input
    (string (string->bytes input))
    ((vector (unsigned-byte 8)) (copy-seq input))))

(defun startup-input-text (input)
  "Decode input octets as UTF-8 for ordinary settings and include paths."
  (bytes->string (startup-input-octets input)))

(defun setting-descriptor-enum-choices (spec)
  "Return canonical names for an enum descriptor, excluding input aliases."
  (case (and spec (startup-setting-descriptor-kind spec))
    (:wal-level '("minimal" "replica" "logical"))
    (:archive-mode '("always" "on" "off"))
    (:target-action '("pause" "promote" "shutdown"))
    (:synchronous-commit '("local" "remote_write" "remote_apply" "on" "off"))
    (:bytea-output '("hex" "escape"))
    (:statement-tracking '("none" "top" "all"))))

(defun startup-parse-wal-level (text)
  "Parse WAL level names, mapping the deprecated archive and hot_standby aliases
to replica. Feature admission separately rejects minimal."
  (let ((value (string-downcase text)))
    (cond ((member value (setting-descriptor-enum-choices (find-startup-setting "wal_level")) :test #'string=) value)
          ((member value '("archive" "hot_standby") :test #'string=) "replica")
          (t (error "invalid value for configuration parameter wal_level: ~s" text)))))

(defun parse-real-setting (spec text)
  "Use the same finite double range check for startup and session real GUCs."
  (let ((value (sql-float-input text :float8 t)))
    (unless (and (not (sb-ext:float-nan-p value))
                 (<= (startup-setting-descriptor-minimum spec) value
                     (startup-setting-descriptor-maximum spec)))
      (error "value ~s is out of range for parameter ~a" text (startup-setting-descriptor-name spec)))
    value))

(defun startup-normalize-setting (name input)
  "Normalize a startup setting from text or literal octets.
For cluster_name, postmaster SQL_ASCII clips 63 raw bytes before ASCII cleaning,
even with a UTF-8 database. Conninfo retains its input octets; other settings
decode their input as UTF-8.
Timeline and synchronous standby names are validated while retaining their
original spelling. Synchronous commit values use the session normalizer."
  (let ((spec (find-startup-setting name))
        (octets (startup-input-octets input)))
    (unless spec (error "unrecognized configuration parameter ~s" name))
    (when (find 0 octets) (error "NUL in configuration parameter ~a" name))
    (when (string= name "cluster_name")
      ;; Postmaster GUC parsing uses SQL_ASCII, even for a UTF-8 cluster.
      (return-from startup-normalize-setting
        (guc-clean-ascii-octets (subseq octets 0 (min 63 (length octets))))))
    (when (eq :conninfo (startup-setting-descriptor-kind spec))
      (return-from startup-normalize-setting octets))
    (let ((text (startup-input-text octets)))
      (when (eq :slot (startup-setting-descriptor-kind spec))
        (physical-follow-configured-slot text)
        (return-from startup-normalize-setting text))
      (ecase (startup-setting-descriptor-kind spec)
        (:integer (startup-parse-integer-setting
                   name text (startup-setting-descriptor-minimum spec)
                   (startup-setting-descriptor-maximum spec)
                   (startup-setting-descriptor-unit spec)))
        (:real (parse-real-setting spec text))
        (:wal-level (startup-parse-wal-level text))
        (:archive-mode
         (let ((value (string-downcase text)))
           (cond ((member value (setting-descriptor-enum-choices spec) :test #'equal) value)
                 ((member value '("true" "yes" "1") :test #'equal) "on")
                 ((member value '("false" "no" "0") :test #'equal) "off")
                 (t (error "invalid value for configuration parameter archive_mode: ~s" text)))))
        (:boolean (startup-parse-boolean-setting text))
        (:timeline (startup-parse-recovery-timeline text) text)
        (:target-action
         (let ((value (string-downcase text)))
           (unless (member value (setting-descriptor-enum-choices spec) :test #'equal)
             (error "invalid recovery_target_action ~s" text))
           value))
        (:standby-names (parse-sync-standby-names text) text)
        (:synchronous-commit (session-normalize-synchronous-commit text))
        (:string
         (when (string= name "application_name")
           (return-from startup-normalize-setting
             (nth-value 0 (session-normalize-application-name text))))
         (unless (or (member name '("archive_command" "restore_command" "hba_file" "ident_file"
                                    "pg_lisp.build_revision") :test #'string=)
                     (member name *startup-recovery-target-settings* :test #'string=)
                     (plusp (length text)))
           (error "invalid empty configuration parameter ~a" name))
         (when (and (string= name "listen_addresses") (find #\, text))
           (error "multiple listen_addresses are not implemented"))
         text)))))

(defun startup-config-name-p (text)
  (and (plusp (length text))
       (or (alpha-char-p (char text 0)) (char= (char text 0) #\_))
       (every (lambda (char) (or (alphanumericp char) (find char "_."))) text)))

(defun startup-config-escape (line position)
  "DeescapeQuotedString's octal and single-character escapes, without READ."
  (let* ((char (char line position))
         (digit (digit-char-p char 8)))
    (if digit
        (let ((value digit) (next (1+ position)))
          (loop repeat 2 while (and (< next (length line)) (digit-char-p (char line next) 8))
                do (setf value (+ (* value 8) (digit-char-p (char line next) 8)))
                   (incf next))
          (values (code-char (logand value #xff)) next))
        (values (case char
                  (#\n #\Newline) (#\r #\Return) (#\t #\Tab)
                  (#\b #\Backspace) (#\f #\Page) (t char))
                (1+ position)))))

(defun startup-config-bare-value-p (text)
  "Recognize exactly one INTEGER, REAL, ID or UNQUOTED_STRING lexer token."
  (labels ((letter-p (char)
             (or (find char "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_")
                 (>= (char-code char) 128)))
           (ascii-letter-p (char)
             (find char "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"))
           (digits (position radix)
             (loop while (and (< position (length text)) (digit-char-p (char text position) radix))
                   do (incf position) finally (return position))))
    (when (zerop (length text)) (return-from startup-config-bare-value-p nil))
    (or (and (letter-p (char text 0))
             (every (lambda (char) (or (letter-p char) (digit-char-p char)
                                       (find char "-._:/"))) text))
        (let* ((start (if (find (char text 0) "+-") 1 0))
               (integer-end (digits start 10))
               (hex-end (when (and (<= (+ start 3) (length text))
                                   (string= "0x" text :start2 start :end2 (+ start 2))
                                   (digit-char-p (char text (+ start 2)) 16))
                          (digits (+ start 2) 16))))
          (or (and (> (or hex-end integer-end) start)
                   (every #'ascii-letter-p (subseq text (or hex-end integer-end))))
              (when (and (< integer-end (length text)) (char= (char text integer-end) #\.))
                (let ((end (digits (1+ integer-end) 10)))
                  (when (and (< end (length text)) (find (char text end) "eE"))
                    (incf end)
                    (when (and (< end (length text)) (find (char text end) "+-")) (incf end))
                    (let ((next (digits end 10)))
                      (when (= end next) (return-from startup-config-bare-value-p nil))
                      (setf end next)))
                  (= end (length text)))))))))

(defun startup-absolute-config-path (path)
  "Canonicalize lexically, like AbsoluteConfigLocation, without following symlinks."
  (let ((absolute (namestring (merge-pathnames path (uiop:getcwd))))
        (parts nil))
    (dolist (part (uiop:split-string absolute :separator '(#\/)))
      (cond ((string= part "..") (pop parts))
            ((member part '("" ".") :test #'string=))
            (t (push part parts))))
    (pathname (format nil "/~{~a~^/~}" (nreverse parts)))))

(defun startup-config-value (line position)
  "Parse a Latin-1 byte view into literal octets, without the Lisp reader.
Octal escapes produce raw bytes; retain only the prefix before the first NUL,
as in a C string. Do not reencode the byte view as UTF-8."
  (let ((length (length line)) (index position))
    (labels ((space-p (char) (find char '(#\Space #\Tab #\Return)))
             (skip () (loop while (and (< index length) (space-p (char line index))) do (incf index))))
      (skip)
      (when (or (= index length) (char= (char line index) #\#))
        (error "missing configuration value"))
      (let ((value
              (if (char= (char line index) #\')
                  (progn
                    (incf index)
                    (with-output-to-string (out)
                      (loop
                        (when (= index length) (error "unterminated configuration string"))
                        (let ((char (char line index)))
                          (incf index)
                          (cond
                            ((char= char #\')
                             (if (and (< index length) (char= (char line index) #\'))
                                 (progn (write-char char out) (incf index))
                                 (return)))
                            ((char= char #\\)
                             (when (= index length) (error "unterminated configuration escape"))
                             (multiple-value-bind (escaped next) (startup-config-escape line index)
                               (setf index next)
                               (write-char escaped out)))
                            (t (write-char char out)))))))
                  (let ((start index))
                    (loop while (and (< index length) (not (space-p (char line index)))
                                     (not (char= (char line index) #\#))) do (incf index))
                    (let ((bare (subseq line start index)))
                      (unless (startup-config-bare-value-p bare)
                        (error "invalid unquoted configuration token ~s" bare))
                      bare)))))
        (skip)
        (unless (or (= index length) (char= (char line index) #\#))
          (error "trailing configuration tokens"))
        ;; Deescaped literals enter C's GUC layer as NUL-terminated strings.
        (map '(vector (unsigned-byte 8)) #'char-code
             (subseq value 0 (position (code-char 0) value)))))))

(defun startup-config-line (line)
  (when (find (code-char 0) line) (error "literal NUL in configuration input"))
  (let* ((text (string-left-trim '(#\Space #\Tab #\Return) line))
         (end (position-if (lambda (char) (or (find char '(#\Space #\Tab #\Return))
                                              (char= char #\=))) text)))
    (unless (or (zerop (length text)) (char= (char text 0) #\#))
      (let* ((name (string-downcase (subseq text 0 end)))
             (position (or end (length text))))
        (unless (startup-config-name-p name) (error "invalid configuration name"))
        (loop while (and (< position (length text))
                         (find (char text position) '(#\Space #\Tab #\Return))) do (incf position))
        (when (and (< position (length text)) (char= (char text position) #\=)) (incf position))
        (values name (startup-config-value text position))))))

(defun startup-include-path (value parent)
  (merge-pathnames (startup-input-text value) (uiop:pathname-directory-pathname parent)))

(defun startup-open-config (path &optional (maximum (* 16 1024 1024)))
  "Open a bounded regular config file as a Latin-1 byte view.
Follow symlinks, but reject special files without blocking the reload gate."
  (let* ((fd (port-open-file (namestring path) (logior sb-posix:o-rdonly sb-posix:o-nonblock)))
         (success nil))
    (unwind-protect
         (let ((stat (sb-posix:fstat fd)))
           (unless (and (sb-posix:s-isreg (sb-posix:stat-mode stat))
                        (<= 0 (sb-posix:stat-size stat) maximum))
             (error "configuration input must be a regular file of at most ~d bytes" maximum))
           (prog1 (sb-sys:make-fd-stream fd :input t :element-type 'character
                                            :external-format :latin-1 :auto-close t)
             (setf success t)))
      (unless success (sb-posix:close fd)))))

(defun startup-apply-config-line (name value path number table depth)
  (cond
    ((member name '("include" "include_if_exists") :test #'string=)
     (startup-read-config (startup-include-path value path) table (1+ depth)
                          (string= name "include_if_exists")))
    ((string= name "include_dir")
     (let ((directory (uiop:ensure-directory-pathname (startup-include-path value path))))
       (unless (uiop:directory-exists-p directory)
         (error "configuration include directory does not exist"))
       (dolist (file (sort (uiop:directory-files directory) #'string< :key #'file-namestring))
         (when (and (equal (pathname-type file) "conf")
                    (not (char= (char (file-namestring file) 0) #\.)))
           (startup-read-config file table (1+ depth))))))
    (t
     (setf (gethash name table)
           (list :value (startup-normalize-setting name value)
                 :source :file :sourcefile (namestring path) :sourceline number)))))

(defun startup-read-config (path table &optional (depth 0) optional)
  "Apply includes in lexical order, retaining each assignment's file and line."
  (when (> depth 10) (error "configuration include depth exceeds 10"))
  (unless (probe-file path)
    (if optional (return-from startup-read-config table)
        (error "configuration file does not exist: ~a" path)))
  (setf path (startup-absolute-config-path path))
  (with-open-stream (stream (startup-open-config path))
    (loop for line = (read-line stream nil nil) while line for number from 1
          do (handler-case
                 (multiple-value-bind (name value) (startup-config-line line)
                   (when name
                     (startup-apply-config-line name value path number table depth)))
               (error (condition)
                 (error "~a:~d: ~a" path number condition)))))
  table)

(defparameter *startup-native-options*
  '(("-D" . "pgdata") ("--pgdata" . "pgdata")
    ("--config-file" . "config_file")
    ("--control-port" . "control-port")
    ("--control-socket" . "control-socket")
    ("--swank-port" . "swank-port") ("--swank-bind-address" . "swank-bind-address")
    ("--temp-file-limit-bytes" . "temp-file-limit-bytes")
    ("--sort-arena-limit-bytes" . "sort-arena-limit-bytes")
    ("--max-slot-wal-keep-bytes" . "max-slot-wal-keep-bytes")))

(defun startup-set-command-setting (settings assignment)
  (let ((equals (position #\= assignment)))
    (unless (and equals (plusp equals)) (error "-c requires name=value"))
    (let ((name (substitute #\_ #\- (string-downcase (subseq assignment 0 equals)))))
      (unless (or (string= name "config_file")
                  (find-startup-setting name))
        (error "unrecognized configuration parameter ~s" name))
      (setf (gethash name settings) (subseq assignment (1+ equals))))))

(defun startup-cli-inputs (argv)
  "Consume values once and reject unknown flags or positional arguments.
For -C, values containing only decimal digits select the native control port;
other values request configuration output. The last -C selects between these uses."
  (let ((native (make-hash-table :test #'equal))
        (settings (make-hash-table :test #'equal)))
    (loop while argv
          for argument = (pop argv)
          for equals = (and (uiop:string-prefix-p "--" argument) (position #\= argument))
          for attached = (and (> (length argument) 2)
                              (member (subseq argument 0 2) '("-D" "-p" "-h" "-c" "-C") :test #'string=))
          for option = (cond (attached (subseq argument 0 2))
                             (equals (subseq argument 0 equals)) (t argument))
          for key = (cdr (assoc option *startup-native-options* :test #'string=))
          do (labels ((value ()
                        (cond (attached (subseq argument 2))
                              (equals (subseq argument (1+ equals)))
                              (argv (pop argv))
                              (t (error "option ~a requires a value" option)))))
               (cond
                 ((string= option "--")
                  (when argv (error "unexpected positional server arguments"))
                  (return))
                 ((string= option "-C")
                  (let* ((text (value))
                         (numeric (and (plusp (length text))
                                       (every (lambda (char) (find char "0123456789")) text))))
                    (remhash (if numeric "config-output" "control-port") native)
                    (setf (gethash (if numeric "control-port" "config-output") native) text)))
                 (key (setf (gethash key (if (string= key "config_file") settings native)) (value)))
                 ((string= option "-c") (startup-set-command-setting settings (value)))
                 ((member option '("-p" "--port" "-h" "--host") :test #'string=)
                  (setf (gethash (if (member option '("-p" "--port") :test #'string=)
                                     "port" "listen_addresses") settings) (value)))
                 ((and equals (uiop:string-prefix-p "--" argument))
                  (startup-set-command-setting settings (subseq argument 2)))
                 (t (error "unrecognized server option or argument ~s" argument)))))
    (when (gethash "config_file" settings)
      (setf (gethash "config_file" native) (gethash "config_file" settings))
      (remhash "config_file" settings))
    (values native settings)))

(defun startup-setting-value (settings name)
  (getf (gethash name settings) :value))

(defun autovacuum-enabled-p ()
  "Report the active ordinary autovacuum setting; mandatory freeze ignores it."
  (or (null *startup-server-settings*)
      (startup-setting-value *startup-server-settings* "autovacuum")))

(defun startup-recovery-target (&optional (settings *startup-server-settings*))
  "Resolve one selector after configuration precedence. The action is
effective at startup, including C's shutdown fallback without hot standby."
  (when settings
    (let ((kind nil) (value nil))
      (flet ((setting (name) (startup-setting-value settings name)))
        (loop for name in *startup-recovery-target-settings*
              for selector in '(:immediate :lsn :name :time :xid)
              for text = (setting name)
              when (and text (plusp (length text)))
                do (when kind (error "multiple recovery targets specified"))
                   (setf kind selector value (recovery-target-value-from-text selector text)))
        (when kind
          (let ((action (setting "recovery_target_action")))
            (make-recovery-target
             :kind kind :value value :inclusive-p (setting "recovery_target_inclusive")
             :timeline (startup-parse-recovery-timeline (setting "recovery_target_timeline"))
             :action (cond ((equal action "promote") :promote)
                           ((or (equal action "shutdown") (not (setting "hot_standby"))) :shutdown)
                           (t :pause)))))))))

(defun startup-recovery-timeline-goal ()
  "Return the active cold-start timeline goal, defaulting to latest.
A reload may record a different desired value, but does not change this goal."
  (startup-parse-recovery-timeline
   (or (when *startup-server-settings*
         (startup-setting-value *startup-server-settings* "recovery_target_timeline"))
       "latest")))

(defun startup-default-settings (directory)
  (let ((settings (make-hash-table :test #'equal)))
    (dolist (spec *startup-setting-specs*)
      (let* ((name (startup-setting-descriptor-name spec))
             (boot (startup-setting-descriptor-boot spec))
             (value (cond ((string= name "data_directory") directory)
                          (boot (startup-normalize-setting name boot)))))
        (setf (gethash name settings) (list :value value :source :default))))
    settings))

(defun startup-check-feature-support (settings)
  "Reject effective settings that enable unsupported features.
Minimal WAL generation is unavailable. Prepared transactions must be zero,
commit timestamp tracking off, and any recovery selector unambiguous.
Return SETTINGS after validation."
  (unless (member (startup-setting-value settings "wal_level") '("replica" "logical") :test #'equal)
    (error "wal_level=minimal requires unimplemented minimal WAL generation"))
  (when (plusp (startup-setting-value settings "max_prepared_transactions"))
    (error "positive max_prepared_transactions requires unimplemented prepared transactions"))
  (when (startup-setting-value settings "track_commit_timestamp")
    (error "track_commit_timestamp=on requires unimplemented commit timestamp tracking"))
  (startup-recovery-target settings)
  settings)

(defun startup-resolve-auth-files (settings directory)
  "Resolve implicit HBA and ident defaults under DIRECTORY, the original config
directory. Explicit relative paths resolve against the invocation directory.
Record whether each path was implicit."
  (dolist (pair '(("hba_file" . "pg_hba.conf") ("ident_file" . "pg_ident.conf")))
    (let* ((name (car pair))
           (value (startup-setting-value settings name)))
      (unless (or value directory)
        (error "~a requires an explicit path or a configuration directory" name))
      (setf (gethash name settings)
            (list :value (namestring
                          (startup-absolute-config-path
                           (if value value (merge-pathnames (cdr pair) directory))))
                  :source :override :implicit-path (null value)))))
  settings)

(defun startup-load-settings (native overrides &optional reload-directory)
  "Read primary/includes, then auto.conf, then command-line overrides.
Check feature support after applying all sources, so later overrides take precedence.
Resolve authentication paths after all settings sources have been applied."
  (let* ((directory (namestring (directory-pathname
                                 (or (gethash "pgdata" native) (uiop:getenv "PGDATA") "./pgdata"))))
         (configuration-directory
           (when (or (gethash "pgdata" native) (uiop:getenv "PGDATA")
                     (not (gethash "config_file" native)))
             directory))
         (explicit (gethash "config_file" native))
         (path (if explicit (startup-absolute-config-path explicit)
                   (merge-pathnames "postgresql.conf" directory)))
         (settings (startup-default-settings directory)))
    (when (or explicit (probe-file path))
      (startup-read-config path settings))
    (when (gethash "data_directory" overrides)
      (setf (gethash "data_directory" settings)
            (list :value (startup-normalize-setting "data_directory"
                                                    (gethash "data_directory" overrides))
                  :source :command-line)))
    (setf directory (namestring (directory-pathname (startup-setting-value settings "data_directory"))))
    (let* ((auto-path (merge-pathnames "postgresql.auto.conf" (or reload-directory directory)))
           (auto-settings (make-hash-table :test #'equal)))
      (when (probe-file auto-path)
        (startup-read-config auto-path auto-settings)
        (when (gethash "data_directory" auto-settings)
          (error "data_directory is not allowed in postgresql.auto.conf"))
        (maphash (lambda (name entry) (setf (gethash name settings) entry)) auto-settings)))
    (maphash (lambda (name value)
               (setf (gethash name settings)
                     (list :value (startup-normalize-setting name value) :source :command-line)))
             overrides)
    ;; SelectConfigFiles fixes both location GUCs with PGC_S_OVERRIDE.
    (setf (getf (gethash "data_directory" settings) :value) directory
          (getf (gethash "data_directory" settings) :source) :override)
    (setf (gethash "config_file" settings)
          (list :value (namestring (startup-absolute-config-path path)) :source :override))
    (startup-resolve-auth-files settings configuration-directory)
    (startup-check-feature-support settings)))

(defun startup-native-limit (native key environment parser fallback)
  (let ((value (or (gethash key native) (uiop:getenv environment))))
    (if value (funcall parser value) fallback)))

(defun startup-effective-slot-limit (settings native)
  "Select the explicit native byte cap or the standard limit; NIL means unlimited."
  (wal-slot-retention-policy-limit (startup-effective-slot-policy settings native)))

(defun startup-effective-slot-policy (settings native)
  "Choose exact-byte mode only for an explicit native option or environment value."
  (let ((bytes (or (gethash "max-slot-wal-keep-bytes" native)
                   (uiop:getenv "PG_MAX_SLOT_WAL_KEEP_BYTES")))
        (megabytes (startup-setting-value settings "max_slot_wal_keep_size")))
    (make-wal-slot-retention-policy
     :mode (if bytes :bytes :segments)
     :limit (if bytes (parse-slot-wal-keep-bytes bytes)
                (unless (= megabytes -1) (* megabytes 1024 1024)))
     :max-wal-bytes (* 1024 1024 (startup-setting-value settings "max_wal_size")))))

(defun startup-argument-values (argv)
  (multiple-value-bind (native overrides) (startup-cli-inputs argv)
    (let* ((settings (startup-load-settings native overrides))
           (host (startup-setting-value settings "listen_addresses"))
           (port (startup-setting-value settings "port"))
           (control-port (gethash "control-port" native))
           (swank-port (gethash "swank-port" native)))
      (values (if (string= host "*") "0.0.0.0" host)
              port (startup-setting-value settings "data_directory")
              (when control-port (parse-port-arg "--control-port" control-port))
              (gethash "control-socket" native)
              (when swank-port (parse-port-arg "--swank-port" swank-port))
              (parse-bind-address-arg "--swank-bind-address"
                                      (or (gethash "swank-bind-address" native) "127.0.0.1"))
              (startup-native-limit native "temp-file-limit-bytes" "PG_QUERY_TEMP_FILE_LIMIT_BYTES"
                                    #'parse-query-temp-file-limit-bytes *query-temp-file-limit-bytes*)
              (startup-native-limit native "sort-arena-limit-bytes" "PG_QUERY_SORT_ARENA_LIMIT_BYTES"
                                    #'parse-query-sort-arena-limit-bytes *query-sort-arena-limit-bytes*)
              (startup-effective-slot-limit settings native)
              settings native overrides))))

(defun startup-check-connection-limits (settings)
  "Check reserved connection slots and plan the process and lock capacities."
  (let ((connections (startup-setting-value settings "max_connections"))
        (reserved (startup-setting-value settings "reserved_connections"))
        (superuser (startup-setting-value settings "superuser_reserved_connections")))
    (unless (< (+ reserved superuser) connections)
      (error "reserved_connections plus superuser_reserved_connections must be less than max_connections"))
    (startup-resource-capacity-plan settings)))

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

(defun startup-format-unit (value kind)
  (when (and (plusp value) (eq kind :kilobytes))
    (return-from startup-format-unit (startup-format-unit (* 1024 value) :bytes)))
  (if (<= value 0) (princ-to-string value)
      (let ((units (ecase kind
                     (:milliseconds '(("d" 86400000) ("h" 3600000) ("min" 60000)
                                      ("s" 1000) ("ms" 1)))
                     (:seconds '(("d" 86400) ("h" 3600) ("min" 60) ("s" 1)))
                     (:bytes '(("TB" 1099511627776) ("GB" 1073741824) ("MB" 1048576)
                               ("kB" 1024) ("B" 1))))))
        (loop for (unit multiplier) in units
              when (zerop (mod value multiplier))
                return (format nil "~d~a" (/ value multiplier) unit)))))

(defun startup-check-session-setting (name)
  "Check reserved names and SQL changes to server-only settings."
  ;; pg_trgm calls MarkGUCPrefixReserved after installing its descriptors.
  (when (and (uiop:string-prefix-p "pg_trgm." name) (not (find-session-setting name)))
    (ereport "42602" "invalid configuration parameter name ~s" name
             :detail "\"pg_trgm\" is a reserved prefix."))
  (when (and *backend* (string= name "temp_file_limit"))
    (let* ((user (backend-startup-user *backend*))
           (role (and user (authentication-committed-role user))))
      (unless (if role (pg-role-superuser-p role) (equal user "postgres"))
        (ereport "42501" "permission denied to set parameter ~s" name))))
  (let ((spec (find-startup-setting name)))
    (when (or (and spec (not (member (startup-setting-descriptor-context spec) '(:user :superuser))))
              (member name '("config_file" "effective_wal_level") :test #'string=))
      (ereport "55P02" "parameter ~s cannot be changed~a"
               name (if (or (string= name "config_file")
                            (and spec (eq (startup-setting-descriptor-context spec) :postmaster)))
                        " without restarting the server" " now")))))

(defun startup-effective-wal-level (&optional (configuration (startup-capture-configuration)))
  "Return the effective WAL level using the caller's admitted server state.
In recovery, check the published source fact at actual replay progress; ignore
local policy and future required facts. Unknown legacy status displays replica
without establishing OFF evidence. On a primary, combine the captured configured
level with the backend's acknowledged logical-info cache; missing state is an error.
The getter takes no WAL lock, so SHOW can see provisional ON before its marker.
SELECT current_setting or pg_settings may first wait while settling a snapshot."
  (let* ((recovery *physical-recovery-state*)
         (fact (getf recovery :source-logical-fact)))
    (if recovery
        (progn
          (when (and fact
                     (not (physical-logical-fact-at-p
                           fact *last-replay-lsn* (physical-recovery-replay-timeline recovery))))
            (error "published logical status differs from replay progress"))
          (if (getf fact :enabled) "logical" "replica"))
        (progn
          (unless (and configuration
                       (member (startup-configuration-wal-level configuration) '(:replica :logical)))
            (error "effective WAL level requires installed configuration"))
          (let ((enabled (wal-logical-info-backend-enabled *backend*)))
            (if (or (eq :logical (startup-configuration-wal-level configuration)) enabled)
                "logical" "replica"))))))

(defun startup-effective-wal-level-settings-row (configuration)
  "Build the internal computed settings row from the captured configuration."
  (vector "effective_wal_level" (startup-effective-wal-level configuration) +null+
          "internal" "enum" "default"
          (make-sql-array :element-type-id :text :elements (vector "minimal" "replica" "logical")
                          :dimensions '(3) :lower-bounds '(1))
          +null+ +null+ nil))

(defun setting-descriptor-unit-label (spec)
  (case (and spec (startup-setting-descriptor-unit spec))
    (:seconds "s") (:milliseconds "ms") (:megabytes "MB") (:kilobytes "kB") (:xblocks "8kB") (t +null+)))

(defun setting-descriptor-kind-label (spec)
  (case (and spec (startup-setting-descriptor-kind spec))
    (:integer "integer") (:real "real") (:boolean "bool")
    (t (if (setting-descriptor-enum-choices spec) "enum" "string"))))

(defun setting-descriptor-enum-values (spec)
  (let ((choices (setting-descriptor-enum-choices spec)))
    (if choices
        (make-sql-array :element-type-id :text :elements (coerce choices 'vector)
                        :dimensions (list (length choices)) :lower-bounds '(1))
        +null+)))

(defun startup-settings-row (name entry &optional (configuration (startup-capture-configuration)))
  "Expose actual installed settings in guc_funcs.c column units and provenance.
List canonical enum names for WAL level, archive mode and synchronous commit.
CONFIGURATION supplies slot policy and provenance from the same root as ENTRY."
  (let* ((spec (find-startup-setting name))
         (source (getf entry :source))
         (unit (setting-descriptor-unit-label spec))
         (value (getf entry :value)))
    ;; The native byte option predates GUC support and can specify partial MB.
    ;; Preserve its true value, unit and provenance instead of rounding it away.
    (when (and configuration (string= name "max_slot_wal_keep_size"))
      (let ((policy (startup-configuration-slot-policy configuration)))
        (when (eq :bytes (wal-slot-retention-policy-mode policy))
          (setf value (or (wal-slot-retention-policy-limit policy) -1)
                unit "B"
                source (if (gethash "max-slot-wal-keep-bytes"
                                    (startup-configuration-native configuration))
                           :command-line :environment)))))
    (vector name (startup-setting-text
                  name value (or (and configuration
                                      (startup-setting-value
                                       (startup-configuration-settings configuration) "archive_mode"))
                                 "off")) unit
            (if spec (string-downcase (symbol-name (startup-setting-descriptor-context spec))) "postmaster")
            (setting-descriptor-kind-label spec)
            (ecase source
              (:default "default") (:file "configuration file") (:override "override")
              (:command-line "command line") (:environment "environment variable"))
            (setting-descriptor-enum-values spec)
            (if (eq source :file) (or (getf entry :sourcefile) +null+) +null+)
            (if (eq source :file) (or (getf entry :sourceline) +null+) +null+)
            (not (null (getf entry :pending-restart))))))

(defun startup-settings-rows ()
  "Snapshot supported installed server and session GUCs; omit custom placeholders.
Use one root for all server rows, including the computed effective WAL level,
and emit one effective synchronous commit row.
Without an installed root, return session rows."
  (let* ((configuration (startup-capture-configuration))
         (settings (when configuration (startup-configuration-settings configuration))))
    (append
     (when settings
       (loop for name in (sort (loop for name being the hash-keys of settings collect name) #'string<)
             unless (member name '("synchronous_commit" "deadlock_timeout" "application_name") :test #'string=)
               collect (startup-settings-row name (gethash name settings) configuration)))
     (when configuration (list (startup-effective-wal-level-settings-row configuration)))
     (let ((row (session-synchronous-commit-settings-row configuration)))
       (when row (list row)))
     (list (session-timeout-settings-row)
           (session-setting-descriptor-row (find-session-setting "deadlock_timeout") configuration)
           (session-application-name-settings-row configuration))
     (loop for name in *session-local-descriptor-names*
           collect (session-setting-descriptor-row (find-session-setting name)))
     (list (session-setting-descriptor-row (find-session-setting "pg_stat_statements.track"))
           (session-setting-descriptor-row (find-session-setting "pg_stat_statements.track_planning"))))))

(defun startup-setting-show-value (name &optional (configuration (startup-capture-configuration)))
  "Read NAME from one installed root and render the descriptor's display units."
  (let* ((settings (when configuration (startup-configuration-settings configuration)))
         (entry (when settings (gethash name settings))))
    (when entry
      (let* ((value (getf entry :value))
             (spec (find-startup-setting name))
             (unit (when spec (startup-setting-descriptor-unit spec))))
        (values (cond
                  ;; The native retention limit can be set in exact bytes.
                  ((string= name "max_slot_wal_keep_size")
                   (let ((limit (wal-slot-retention-policy-limit
                                 (startup-configuration-slot-policy configuration))))
                     (if limit (startup-format-unit limit :bytes) "-1")))
                  ((member unit '(:seconds :milliseconds))
                   (startup-format-unit value unit))
                  ((eq unit :xblocks) (startup-format-unit (* value 8192) :bytes))
                  ((eq unit :megabytes) (startup-format-unit (* value 1048576) :bytes))
                  (t (startup-setting-text name value (startup-setting-value settings "archive_mode"))))
                t)))))

(defun startup-configuration-output (argv)
  "Return the requested -C value in base units using normal configuration precedence.
Require an existing data directory. Resolve names case-insensitively without
installing settings, taking PGDATA ownership or starting listeners."
  (multiple-value-bind (native overrides) (startup-cli-inputs argv)
    (let ((name (gethash "config-output" native)))
      (when name
        (let* ((settings (startup-load-settings native overrides))
               (entry (gethash (string-downcase name) settings)))
          (unless (uiop:directory-exists-p (startup-setting-value settings "data_directory"))
            (error "configuration output requires an existing data directory"))
          (unless entry (error "unrecognized configuration parameter ~s" name))
          (let ((value (getf entry :value)))
            (if (and (string-equal name "data_directory") (> (length value) 1))
                (string-right-trim "/" value)
                (startup-setting-text (string-downcase name) value
                                      (startup-setting-value settings "archive_mode")))))))))

(defun startup-print-configuration-value (value)
  (finish-output *standard-output*)
  (let ((bytes (etypecase value
                 (string (string->bytes value))
                 ((vector (unsigned-byte 8)) value)))
        (output (sb-sys:make-fd-stream 1 :output t :element-type '(unsigned-byte 8)
                                         :buffering :none :auto-close nil)))
    (write-sequence bytes output)
    (write-byte 10 output)
    (finish-output output)))

(defun startup-description-rows ()
  "Build the native registry subset in C --describe-config field order.
As in C's zero-initialized reset fields, booleans report FALSE and integers 0;
strings and enums use boot values. These are not runtime or -C defaults."
  (loop for spec in *startup-setting-specs*
        for name = (startup-setting-descriptor-name spec)
        for context = (startup-setting-descriptor-context spec)
        for kind = (startup-setting-descriptor-kind spec)
        for boot = (startup-setting-descriptor-boot spec)
        for minimum = (startup-setting-descriptor-minimum spec)
        for maximum = (startup-setting-descriptor-maximum spec)
        for type = (case kind
                     (:integer "INTEGER") (:boolean "BOOLEAN") ((:wal-level :archive-mode :synchronous-commit :target-action) "ENUM")
                     (t "STRING"))
        for default = (case kind
                        ;; C GucInfoMain builds the registry without initializing reset fields.
                        (:boolean "FALSE")
                        (:integer "0")
                        (t (or boot "")))
        collect (list name (string-downcase (symbol-name context))
                      "Native server settings" type default
                      (if (eq kind :integer) (princ-to-string minimum) "")
                      (if (eq kind :integer) (princ-to-string maximum) "")
                      "" "")))

(defun startup-print-description (&optional (output *standard-output*))
  "Print nine tab-separated fields per supported native server setting.
The group is Native server settings and both description fields are empty."
  (dolist (row (startup-description-rows))
    (loop for field in row
          for first = t then nil
          unless first do (write-char #\Tab output)
            do (write-string field output))
    (terpri output)))

(defun startup-handle-meta-request (argv)
  "Print and exit for version or configuration requests before server startup.
A first argument of --describe-config prints the registry and exits before startup."
  (when (or (equal argv '("--version")) (equal argv '("-V")))
    (format t "pg-lisp (PostgreSQL) ~a~%" *server-version*)
    (finish-output)
    (sb-ext:exit :code 0))
  (when (equal (first argv) "--describe-config")
    (startup-print-description)
    (finish-output)
    (sb-ext:exit :code 0))
  (let ((value (startup-configuration-output argv)))
    (when value
      (startup-print-configuration-value value)
      (sb-ext:exit :code 0))))
