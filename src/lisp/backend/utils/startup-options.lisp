;;;; Resolve command-line overrides, recovery targets and resource limits.

(in-package #:pg)

(defun parse-port-arg (arg value)
  "Parse VALUE as a TCP port for option ARG, enforcing 1..65535."
  (let ((n (ignore-errors (parse-integer value))))
    (unless (and n (<= 1 n 65535))
      (error "option ~a expects a port in 1..65535, got ~s" arg value))
    n))

(defun parse-query-temp-file-limit-bytes (value)
  "Parse a nonnegative byte cap, or -1 for PostgreSQL-style unlimited space."
  (let ((limit (ignore-errors (parse-integer value))))
    (unless (and limit (>= limit -1))
      (error "--temp-file-limit-bytes expects a nonnegative integer or -1, got ~s"
             value))
    (unless (= limit -1)
      limit)))

(defun parse-query-sort-arena-limit-bytes (value)
  "Parse an optional experimental sort arena capacity (-1 disables it)."
  (let ((limit (ignore-errors (parse-integer value))))
    (unless (and limit
                 (or (= limit -1) (<= 65536 limit most-positive-fixnum)))
      (error "--sort-arena-limit-bytes expects -1 or an integer in 65536..~d, got ~s"
             most-positive-fixnum value))
    (unless (= limit -1) limit)))

(defun parse-slot-wal-keep-bytes (value)
  "Parse the per-slot WAL retention cap; -1 explicitly disables it."
  (let ((limit (ignore-errors (parse-integer value))))
    (unless (and limit (>= limit -1))
      (error "--max-slot-wal-keep-bytes expects a nonnegative integer or -1, got ~s"
             value))
    (unless (= limit -1) limit)))

(defun parse-bind-address-arg (arg value)
  "Parse a non-empty listener address for option ARG."
  (unless (and (stringp value) (plusp (length value)))
    (error "option ~a expects a non-empty bind address" arg))
  value)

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

(defun parse-args (argv)
  "Read server options and the configuration files they select, without installing them."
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
