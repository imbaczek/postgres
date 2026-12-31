;;;; Describe server settings and normalize their representation for inspection.

(in-package #:pg)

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
        (make-catalog-array :text choices)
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
