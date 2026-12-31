;;;; Installed configuration snapshots and policies read by storage and backend threads.
(in-package #:pg)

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

(defun startup-setting-value (settings name)
  (getf (gethash name settings) :value))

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

(defun autovacuum-enabled-p ()
  "Report the active ordinary autovacuum setting; mandatory freeze ignores it."
  (or (null *startup-server-settings*)
      (startup-setting-value *startup-server-settings* "autovacuum")))
