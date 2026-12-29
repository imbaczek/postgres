;;;; Session settings, transaction undo and client parameter reporting.
;;;; Transaction cleanup changes in-memory state; wire reports are sent later.

;;;; Session startup options and USERSET values; no extension execution is implied.
(in-package #:pg)

(defun session-custom-setting-p (name)
  "Check dotted session setting names without allocating component strings."
  (when (find #\. name)
    (loop with component-start-p = t
          for character across name
          do (cond ((char= character #\.)
                    (when component-start-p (return nil))
                    (setf component-start-p t))
                   (component-start-p
                    (unless (or (alpha-char-p character) (char= character #\_))
                      (return nil))
                    (setf component-start-p nil))
                   ((not (or (alphanumericp character) (find character "_$")))
                    (return nil)))
          finally (return (not component-start-p)))))

(defconstant +default-extra-float-digits+ 1)

;; pg_trgm's C boot value is a float literal widened into a real GUC.
(defconstant +default-trigram-threshold+ (float 0.3f0 1d0))

(defparameter *session-setting-specs*
  (list
   (make-startup-setting-descriptor "datestyle" :user :datestyle "ISO, MDY")
   (make-startup-setting-descriptor "intervalstyle" :user :intervalstyle "postgres")
   (make-startup-setting-descriptor "extra_float_digits" :user :integer +default-extra-float-digits+ -15 3)
   (make-startup-setting-descriptor "bytea_output" :user :bytea-output "hex")
   (make-startup-setting-descriptor "log_statement" :user :disabled-logging "none")
   (make-startup-setting-descriptor "log_min_duration_statement" :user :disabled-logging "-1")
   (make-startup-setting-descriptor "log_min_error_statement" :user :disabled-logging "error")
   (make-startup-setting-descriptor "check_function_bodies" :user :boolean "on")
   (make-startup-setting-descriptor "enable_indexonlyscan" :user :boolean "on")
   (make-startup-setting-descriptor "enable_partition_pruning" :user :boolean "on")
   (make-startup-setting-descriptor "pg_trgm.similarity_threshold" :user :real
                                    +default-trigram-threshold+ 0d0 1d0)
   (make-startup-setting-descriptor "statement_timeout" :user :integer 0 0 2147483647 :milliseconds)
   (make-startup-setting-descriptor "work_mem" :user :integer 4096 64 2147483647 :kilobytes)
   (make-startup-setting-descriptor "temp_file_limit" :superuser :integer -1 -1 2147483647 :kilobytes)
   (make-startup-setting-descriptor "pg_stat_statements.track" :superuser :statement-tracking "top")
   (make-startup-setting-descriptor "pg_stat_statements.track_planning" :superuser :boolean "off")
   (make-startup-setting-descriptor "application_name" :user :string "")))

(defparameter *session-setting-specs-by-name*
  (index-setting-descriptors *session-setting-specs*))

(defun find-session-setting (name)
  "Resolve session-only descriptors and server defaults with a session override."
  (or (gethash (string name) *session-setting-specs-by-name*)
      (when (member name '("synchronous_commit" "deadlock_timeout") :test #'string=)
        (find-startup-setting name))))

(defun session-setting-text (value)
  "Format real GUCs like guc.c's %g independently of extra_float_digits."
  (typecase value
    (string value)
    (double-float (sql-float-output value :float8 -9))
    (t (princ-to-string value))))

(defun session-setting-descriptor-row (spec &optional configuration)
  "Report a session descriptor with the effective value and its client or SQL provenance."
  (let* ((name (startup-setting-descriptor-name spec))
         (settings (and *backend* (backend-settings *backend*)))
         (boot (startup-setting-descriptor-boot spec))
         (value (or (and settings (gethash name settings)) boot))
         (source (if settings (gethash (list :source name) settings "default") "default")))
    (when (and configuration (not (and settings (nth-value 1 (gethash name settings)))))
      (let ((entry (gethash name (startup-configuration-settings configuration))))
        (when entry
          (return-from session-setting-descriptor-row (startup-settings-row name entry configuration)))))
    (vector name (session-setting-text value)
            (setting-descriptor-unit-label spec)
            (string-downcase (symbol-name (startup-setting-descriptor-context spec)))
            (setting-descriptor-kind-label spec)
            source (setting-descriptor-enum-values spec) +null+ +null+ nil)))

(defun session-integer-setting (name value minimum maximum unit)
  (handler-case
      (startup-parse-integer-setting name (princ-to-string value) minimum maximum unit)
    (error () (ereport "22023" "invalid value for parameter ~s: ~s" name value))))

(defun session-normalize-datestyle (value)
  "Apply C's independent DateStyle and date-order settings."
  (labels ((parts (setting)
             (let* ((text (or setting (startup-setting-descriptor-boot (find-session-setting "datestyle"))))
                    (comma (position #\, text))
                    (style (if comma (subseq text 0 comma) text))
                    (order (cond ((search "DMY" text :test #'char-equal) "DMY")
                                 ((search "YMD" text :test #'char-equal) "YMD")
                                 (t "MDY"))))
               (values style order))))
    (multiple-value-bind (style order)
        (parts (and *backend* (gethash "datestyle" (backend-settings *backend*))))
      (let ((have-style nil) (have-order nil))
        (dolist (part (search-path-identifiers value "DateStyle"))
          (let* ((upper (string-upcase part))
                 (new-style (cond ((string= upper "ISO") "ISO")
                                  ((string= upper "SQL") "SQL")
                                  ((and (>= (length upper) 8) (string= upper "POSTGRES" :end1 8)) "Postgres")
                                  ((string= upper "GERMAN") "German")))
                 (new-order (cond ((or (string= upper "MDY") (string= upper "US")
                                       (and (>= (length upper) 7) (string= upper "NONEURO" :end1 7))) "MDY")
                                  ((or (string= upper "DMY")
                                       (and (>= (length upper) 4) (string= upper "EURO" :end1 4))) "DMY")
                                  ((string= upper "YMD") "YMD"))))
            (cond (new-style
                   (when (and have-style (not (string= style new-style)))
                     (ereport "22023" "conflicting DateStyle specifications"))
                   (setf style new-style have-style t)
                   (when (and (string= style "German") (not have-order)) (setf order "DMY")))
                  (new-order
                   (when (and have-order (not (string= order new-order)))
                     (ereport "22023" "conflicting DateStyle specifications"))
                   (setf order new-order have-order t))
                  ((string= upper "DEFAULT")
                   (multiple-value-bind (default-style default-order)
                       (parts (and *backend* (gethash "datestyle" (backend-settings-reset *backend*))))
                     (unless have-style (setf style default-style))
                     (unless have-order (setf order default-order))))
                  (t (ereport "22023" "invalid value for parameter DateStyle: ~s" value)))))
        (format nil "~a, ~a" style order)))))

(defun session-normalize-extra-setting (name value)
  (let ((spec (find-session-setting name)))
    (case (and spec (startup-setting-descriptor-kind spec))
      (:integer
       (session-integer-setting name value
                                (startup-setting-descriptor-minimum spec)
                                (startup-setting-descriptor-maximum spec)
                                (startup-setting-descriptor-unit spec)))
      (:real
       (handler-case (parse-real-setting spec (princ-to-string value))
         (error () (ereport "22023" "invalid value for parameter ~s: ~s" name value))))
      (:disabled-logging
       ;; Native SQL does not emit statement logs. Accept only suppressing values.
       (let ((setting (string-downcase (princ-to-string value))))
         (unless (or (string= setting (startup-setting-descriptor-boot spec))
                     (and (string= name "log_min_error_statement") (string= setting "log")))
           (ereport "0A000" "unsupported statement logging setting for ~a" name))
         setting))
      (:bytea-output
       (unless (member value (setting-descriptor-enum-choices spec) :test #'string-equal)
         (ereport "22023" "invalid value for parameter \"bytea_output\": \"~a\"" value))
       (string-downcase value))
      (:boolean
       (handler-case
           (if (startup-parse-boolean-setting (princ-to-string value)) "on" "off")
         (error () (ereport "22023" "invalid value for parameter ~s: ~s" name value))))
      (:statement-tracking
       (let ((setting (string-downcase (princ-to-string value))))
         (unless (member setting (setting-descriptor-enum-choices spec) :test #'string=)
           (ereport "22023" "invalid value for parameter ~s: ~s" name value))
         setting))
      (:datestyle (session-normalize-datestyle value))
      (:intervalstyle
       (let ((boot (startup-setting-descriptor-boot spec)))
         (unless (string-equal value boot)
           (ereport "0A000" "only postgres IntervalStyle is supported"))
         boot))
      (otherwise (princ-to-string value)))))

(defun session-extra-setting-p (name)
  (or (find-session-setting name) (session-custom-setting-p name)))

(defun session-normalize-application-name (value)
  "Clip VALUE at 63 UTF-8 bytes without splitting a character, then escape bytes
outside printable ASCII. This differs from postmaster cluster_name byte clipping.
Return the escaped value, whether clipping occurred, and the clipped input text."
  (let* ((text (princ-to-string value))
         (clipped (sql-name-input text)))
    (values
     (guc-clean-ascii-octets (string->bytes clipped))
     (not (equal text clipped)) clipped)))

(defun session-effective-application-name (&optional (root nil root-p))
  "Resolve a session override or the current server default."
  (or (and *backend* (gethash "application_name" (backend-settings *backend*)))
      (let ((configuration (if root-p root (startup-capture-configuration))))
        (when configuration
          (getf (gethash "application_name" (startup-configuration-settings configuration))
                :value)))
      ""))

(defun session-publish-application-name ()
  "Copy the setting to the 63-byte activity slot without changing its GUC value."
  (let ((value (session-effective-application-name)))
    (unless (equal (backend-application-name *backend*) value)
      (setf (backend-application-name *backend*) (sql-name-input value)))
    value))

(defun session-report-parameter (stream name value)
  "Report a parameter only when its value differs from the last value sent to this connection."
  (when (and *backend* (not *session-setting-reports-suppressed-p*))
    (let ((reported (backend-reported-settings *backend*)))
      (unless (equal value (gethash name reported))
        (send-parameter-status stream name value)
        (setf (gethash name reported) value)))))

(defun session-report-parameters (stream)
  "Check session settings after changes, as in ReportChangedGUCOptions.
A session change clears the saved descriptor table. Reloading the
descriptors replaces the table, so new defaults are checked as well.
The application name can also change on a configuration reload. Keep
publishing it at each boundary, even when the session made no changes."
  (when *backend*
    (let ((specs *session-setting-specs-by-name*))
      (when (and (not (eq (backend-reported-setting-specs *backend*) specs))
                 (not *session-setting-reports-suppressed-p*))
        (session-report-parameter stream "DateStyle" (session-extra-setting-value "datestyle"))
        (session-report-parameter stream "TimeZone"
                                  (gethash "timezone" (backend-settings *backend*) "UTC"))
        (session-report-parameter stream "search_path" (session-search-path))
        (setf (backend-reported-setting-specs *backend*) specs)))
    (session-report-parameter stream "application_name"
                              (session-publish-application-name))))

(defun session-normalize-synchronous-commit (value)
  "Normalize supported synchronous_commit values.
ON and its true aliases select remote flush. LOCAL keeps local durability;
OFF and its false aliases request asynchronous local commit."
  (let ((text (string-downcase (princ-to-string value))))
    (cond
      ((member text (setting-descriptor-enum-choices (find-session-setting "synchronous_commit"))
               :test #'string=) text)
      ((member text '("true" "yes" "1") :test #'string=) "on")
      ((member text '("false" "no" "0") :test #'string=) "off")
      (t (ereport "22023" "invalid value for parameter synchronous_commit")))))

(defun session-capture-raw-binding (settings name)
  "Capture value and source with independent presence flags.
Treat the four-field snapshot as immutable; transaction undo copies are shallow."
  (multiple-value-bind (value present-p) (gethash name settings)
    (multiple-value-bind (source source-present-p) (gethash (list :source name) settings)
      (list present-p value source-present-p source))))

(defun session-install-raw-binding (settings name binding)
  "Restore or remove value and source independently, preserving absence."
  (destructuring-bind (present-p value source-present-p source) binding
    (if present-p (setf (gethash name settings) value) (remhash name settings))
    (if source-present-p
        (setf (gethash (list :source name) settings) source)
        (remhash (list :source name) settings)))
  binding)

(defun session-remember-settings ()
  "Mark a possible change for ReadyForQuery and save transaction undo on first write."
  (setf (backend-reported-setting-specs *backend*) nil)
  (when (and (eq (backend-state *backend*) :in-progress)
             (null (backend-settings-transaction-start *backend*)))
    (setf (backend-settings-transaction-start *backend*)
          (copy-session-settings (backend-settings *backend*)))))

(defparameter *savepoint-session-setting-keys*
  (loop for name in *session-local-setting-names*
        append (list name (list :source name) (list :local name))))

(defvar +savepoint-setting-absent+ (gensym "SAVEPOINT-SETTING-ABSENT-"))

(defun session-capture-savepoint-settings (settings)
  "Capture restorable values, sources, and LOCAL markers in key order.
The shared key list avoids building composite keys per savepoint, and
the absence marker preserves present NIL entries in one allocated vector."
  (when settings
    (let* ((keys *savepoint-session-setting-keys*)
           (bindings (make-array (1+ (length keys)))))
      (setf (svref bindings 0) keys)
      (loop for key in keys
            for index from 1
            do (setf (svref bindings index)
                     (gethash key settings +savepoint-setting-absent+)))
      bindings)))

(defun session-restore-savepoint-settings (backend bindings)
  "Restore captured settings and refresh their externally visible state."
  (when (and bindings (not (eq bindings :deferred)))
    (let* ((*backend* backend)
           (settings (backend-settings backend))
           (application-name (gethash "application_name" settings))
           (temp-file-limit (gethash "temp_file_limit" settings)))
      (sb-sys:without-interrupts
        (setf (backend-reported-setting-specs backend) nil)
        (loop for key in (svref bindings 0)
              for index from 1
              for value = (svref bindings index)
              do (if (eq value +savepoint-setting-absent+)
                     (remhash key settings)
                     (setf (gethash key settings) value)))
        (unless (equal application-name (gethash "application_name" settings))
          (session-publish-application-name))
        (unless (eql temp-file-limit (gethash "temp_file_limit" settings))
          (refresh-backend-query-temp-quota backend))))))

(defun session-checkpoint-settings-before-change (backend)
  "Save the current settings for all active checkpoints awaiting a first change.
Each pending checkpoint saw these same settings on entry and can share the snapshot."
  (let ((bindings nil))
    (dolist (checkpoint (backend-savepoints backend))
      (when (eq (backend-savepoint-session-setting-bindings checkpoint) :deferred)
        (setf (backend-savepoint-session-setting-bindings checkpoint)
              (or bindings
                  (setf bindings
                        (session-capture-savepoint-settings (backend-settings backend)))))))))

(defun session-assign-setting-binding (name value reset-p local-p)
  "Assign a validated setting with interrupts masked.
The first LOCAL captures the prior binding once; ordinary SET clears that marker.
Snapshot, marker, value and source updates remain in the same masked section."
  (let ((settings (backend-settings *backend*))
        (local-key (list :local name)))
    (sb-sys:without-interrupts
      (session-checkpoint-settings-before-change *backend*)
      (session-remember-settings)
      (if local-p
          (unless (nth-value 1 (gethash local-key settings))
            (setf (gethash local-key settings) (session-capture-raw-binding settings name)))
          (remhash local-key settings))
      (session-install-raw-binding
       settings name
       (if reset-p
           (session-capture-raw-binding (backend-settings-reset *backend*) name)
           (list t value t "session"))))
    value))

(defun session-set-synchronous-commit (value &optional local-p)
  "Set or reset the session binding, optionally for this transaction.
Preserve absence as well as value so LOCAL, RESET and abort can restore fallback."
  (let* ((reset-p (or (eq value :default) (eq value +null+)))
         (text (unless reset-p (session-normalize-synchronous-commit value))))
    (session-assign-setting-binding "synchronous_commit" text reset-p local-p)))

(defun session-synchronous-commit-value (&optional (configuration nil supplied-p))
  "Return the session override or the installed default.
Do not copy the default into the session; without an override require a root
and a default entry. When CONFIGURATION is supplied, use that root for fallback."
  (when *backend*
    (multiple-value-bind (value present-p)
        (gethash "synchronous_commit" (backend-settings *backend*))
      (when present-p (return-from session-synchronous-commit-value value))))
  (let* ((root (if supplied-p configuration (startup-require-configuration)))
         (entry (and root (gethash "synchronous_commit" (startup-configuration-settings root)))))
    (unless entry (error "synchronous_commit has no installed default"))
    (getf entry :value)))

(defun session-synchronous-commit-policy ()
  "Capture and normalize the setting once as local durability and remote wait.
LOCAL requests flush without remote waiting; ON, REMOTE_WRITE and REMOTE_APPLY
request flush and the corresponding remote boundary. OFF requests asynchronous
local commit without a remote wait."
  (let* ((value (session-normalize-synchronous-commit (session-synchronous-commit-value)))
         (remote (cond ((string= value "on") :flush)
                       ((string= value "remote_write") :write)
                       ((string= value "remote_apply") :apply)
                       ((string= value "local") nil))))
    (%make-commit-policy (if (string= value "off") :async :flush) remote)))

(defun session-synchronous-commit-wait-mode ()
  "Return the remote component of the captured policy for existing callers."
  (commit-policy-remote-wait (session-synchronous-commit-policy)))

(defun session-synchronous-commit-settings-row (configuration)
  "Build one effective user enum row with its session or installed provenance."
  (multiple-value-bind (value present-p)
      (if *backend*
          (gethash "synchronous_commit" (backend-settings *backend*))
          (values nil nil))
    (let ((entry (if present-p
                     (list :value value :source :default)
                     (and configuration
                          (gethash "synchronous_commit"
                                   (startup-configuration-settings configuration))))))
      (when entry
        (let ((row (startup-settings-row "synchronous_commit" entry configuration)))
          (when present-p
            (setf (aref row 5)
                  (gethash '(:source "synchronous_commit") (backend-settings *backend*) "session")))
          row)))))

(defun session-application-name-value (value)
  "Normalize VALUE and send its truncation notice without assigning a setting."
  (multiple-value-bind (text truncated-p clipped)
      (session-normalize-application-name value)
    (when (and truncated-p (backend-stream *backend*))
      (send-notice (backend-stream *backend*)
                   (format nil "identifier ~c~a~c will be truncated to ~c~a~c"
                           #\" value #\" #\" clipped #\")
                   "NOTICE" "42622"))
    text))

(defun session-set-application-name (value &optional local-p)
  "Set the application name and its source, retaining transaction undo state.
Repeated LOCAL assignments preserve the binding to restore at commit.
LOCAL-P is used only within a transaction."
  (let* ((reset-p (or (eq value :default) (eq value +null+)))
         (text (unless reset-p (session-application-name-value value))))
    (sb-sys:without-interrupts
      (session-assign-setting-binding "application_name" text reset-p local-p)
      (session-publish-application-name))))

(defun session-finish-transaction-settings (commit-p)
  "Restore LOCAL bindings on commit or the original bindings on abort.
SESSION-REMEMBER-SETTINGS takes the snapshot before the first change.
A configuration reload can change the application name even without SET."
  (let ((settings (backend-settings *backend*))
        (start (backend-settings-transaction-start *backend*)))
    (sb-sys:without-interrupts
      (when start
        (setf (backend-reported-setting-specs *backend*) nil)
        (dolist (name *session-local-setting-names*)
          (let* ((key (list :local name))
                 (restore (if commit-p
                              (gethash key settings)
                              (session-capture-raw-binding start name))))
            (when restore (session-install-raw-binding settings name restore))
            (remhash key settings))))
      (session-publish-application-name))))

(defun session-application-name-settings-row (&optional configuration)
  (session-setting-descriptor-row (find-session-setting "application_name") configuration))

(defun session-assign-descriptor-setting (name value &optional local-p)
  "Apply one normalized setting with SET LOCAL and savepoint support."
  (let* ((reset-p (or (eq value :default) (eq value +null+)))
         (setting (unless reset-p (session-normalize-extra-setting name value))))
    (sb-sys:without-interrupts
      (session-assign-setting-binding name setting reset-p local-p)
      (when (string= name "temp_file_limit")
        (refresh-backend-query-temp-quota *backend*)))))

(defun session-set-extra-setting (name value)
  "Set or reset a session setting, saving the transaction's settings before changes.
The saved settings allow an abort to restore the values in effect at transaction start."
  (when (member name *session-local-descriptor-names* :test #'string=)
    (return-from session-set-extra-setting (session-assign-descriptor-setting name value)))
  (when (string= name "application_name")
    (return-from session-set-extra-setting (session-set-application-name value)))
  (when (string= name "synchronous_commit")
    (session-set-synchronous-commit value)
    (return-from session-set-extra-setting (session-synchronous-commit-value)))
  (when (and *statement-statistics-store*
             (member name '("pg_stat_statements.track" "pg_stat_statements.track_planning")
                     :test #'string=))
    (let* ((user (backend-startup-user *backend*))
           (role (and user (authentication-committed-role user))))
      (unless (if role (pg-role-superuser-p role) (equal user "postgres"))
        (ereport "42501" "permission denied to set parameter ~s" name))))
  (let* ((settings (backend-settings *backend*))
         (reset-p (or (eq value :default) (eq value +null+)))
         (reset (backend-settings-reset *backend*)))
    (session-remember-settings)
    (when (and (not (find-session-setting name)) (session-custom-setting-p name))
      (unless (nth-value 1 (gethash name reset))
        (setf (gethash name reset) "")))
    (if reset-p
        (multiple-value-bind (baseline present-p) (gethash name reset)
          (if present-p (setf (gethash name settings) baseline) (remhash name settings))
          (if (gethash (list :source name) reset)
              (setf (gethash (list :source name) settings) (gethash (list :source name) reset))
              (remhash (list :source name) settings)))
        (progn
          (setf (gethash name settings)
                (session-normalize-extra-setting name value)
                (gethash (list :source name) settings) "session")))
    (session-extra-setting-value name)))

(defun session-extra-float-digits ()
  "Read the normalized integer on every use so SET and rollback take effect.
SESSION-EXTRA-SETTING-VALUE renders text for SHOW, which would require
printing and parsing the same integer for each floating-point field."
  (if *backend*
      (gethash "extra_float_digits" (backend-settings *backend*) +default-extra-float-digits+)
      +default-extra-float-digits+))

(defun session-trigram-threshold ()
  "Read the exact comparison threshold. SHOW rounds real settings to six digits."
  (if *backend*
      (gethash "pg_trgm.similarity_threshold" (backend-settings *backend*) +default-trigram-threshold+)
      +default-trigram-threshold+))

(defun session-extra-setting-value (name &optional (root nil root-p))
  "Return the effective setting text and a presence flag.
Treat returned strings as read-only. They can belong to session or startup state."
  (when *backend*
    (let ((spec (find-session-setting name)))
      (when (or spec (session-custom-setting-p name))
        (multiple-value-bind (value present-p) (gethash name (backend-settings *backend*))
          (cond
            ((and spec (eq :synchronous-commit (startup-setting-descriptor-kind spec)))
             (if root-p
                 (cond (present-p (values value t))
                       (root (values (session-synchronous-commit-value root) t)))
                 (values (session-synchronous-commit-value) t)))
            ((string= name "application_name")
             (values (if root-p
                         (session-effective-application-name root)
                         (session-effective-application-name))
                     t))
            ((string= name "deadlock_timeout")
             (values (startup-format-unit
                      (if root-p
                          (session-deadlock-timeout-ms *backend* root)
                          (session-deadlock-timeout-ms *backend*))
                      :milliseconds)
                     t))
            (spec
             (let ((value (if present-p value (startup-setting-descriptor-boot spec)))
                   (unit (startup-setting-descriptor-unit spec)))
               (values (if unit (startup-format-unit value unit) (session-setting-text value)) t)))
            (present-p (values value t))
            (t (gethash name (backend-settings-reset *backend*)))))))))

(defun split-session-options (text)
  "Match postinit.c:pg_split_opts: backslash escaping, with literal quotes."
  (let ((position 0) (length (length text)) (arguments nil))
    (loop
      (loop while (and (< position length) (sql-array-space-p (char text position)))
            do (incf position))
      (when (= position length) (return (nreverse arguments)))
      (let ((escaped nil))
        (push (with-output-to-string (stream)
                (loop while (< position length)
                      for character = (char text position)
                      do (when (and (not escaped) (sql-array-space-p character)) (return))
                         (if (and (not escaped) (char= character #\\))
                             (setf escaped t)
                             (progn (write-char character stream) (setf escaped nil)))
                         (incf position)))
              arguments)))))

(defun session-option-assignments (text)
  (let ((arguments (split-session-options text)) (assignments nil))
    (loop while arguments
          for option = (pop arguments)
          for assignment = (cond
                             ((string= option "-c") (pop arguments))
                             ((uiop:string-prefix-p "-c" option) (subseq option 2))
                             ((uiop:string-prefix-p "--" option) (subseq option 2))
                             (t (ereport "42601" "invalid startup option: ~s" option)))
          do (unless (and assignment (position #\= assignment))
               (ereport "42601" "startup option requires name=value"))
             (let* ((equal (position #\= assignment))
                    (name (substitute #\_ #\- (string-downcase (subseq assignment 0 equal)))))
               (push (cons name (subseq assignment (1+ equal))) assignments)))
    (nreverse assignments)))

(defun session-apply-startup-options (params)
  "Apply client startup settings and retain them as the session reset baseline."
  (handler-case
      (let ((options (startup-last-parameter params "options"))
            (*session-setting-reports-suppressed-p* t))
        ;; -c options precede additional startup GUC fields, as in postinit.c.
        (dolist (assignment
                 (append (when options (session-option-assignments options))
                         (remove-if
                          (lambda (pair)
                            (member (car pair) '("user" "database" "replication"
                                                 "options")
                                    :test #'string=))
                          params)))
          (let ((name (string-downcase (car assignment))))
            (exec-set (make-broadcast-stream) (list :name name :value (cdr assignment)))
            (when (session-extra-setting-p name)
              (setf (gethash (list :source name) (backend-settings *backend*)) "client"))))
        (setf (backend-settings-reset *backend*)
              (copy-session-settings (backend-settings *backend*))))
    (pg-error (condition)
      (ereport-fatal (pg-error-sqlstate condition) "~a" (pg-error-message condition)))))

(defun session-reset-all-settings ()
  (session-remember-settings)
  (sb-sys:without-interrupts
    (session-checkpoint-settings-before-change *backend*)
    (setf (backend-settings *backend*) (copy-session-settings (backend-settings-reset *backend*)))
    (refresh-backend-query-temp-quota *backend*)
    (session-publish-application-name)))

(defun session-timeout-settings-row ()
  (session-setting-descriptor-row (find-session-setting "statement_timeout")))
