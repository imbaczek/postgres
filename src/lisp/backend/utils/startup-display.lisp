;;;; Show installed server and session settings and respond to command-line inquiries.

(in-package #:pg)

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
