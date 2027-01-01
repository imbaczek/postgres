;;;; Literal configuration input and command-line precedence against the C contracts.
(in-package #:pg-physical-tests)

(defun write-startup-config (path text)
  (ensure-directories-exist path)
  (with-open-file (stream path :direction :output :if-exists :supersede :external-format :utf-8)
    (write-string text stream)))

(deftest c-logical-subscriber-startup-format-settings-remain-supported
    (let ((pg::*backend* (pg::make-backend)))
      (pg::session-apply-startup-options
       '(("options" . "-c datestyle=ISO -c intervalstyle=postgres -c extra_float_digits=3")))
      (ok (equal "ISO, MDY" (pg::sql-setting-value "datestyle")))
      (pg::session-set-extra-setting "datestyle" "ISO , MDY")
      (ok (equal "ISO, MDY" (pg::sql-setting-value "datestyle")))
      (ok (equal "postgres" (pg::sql-setting-value "intervalstyle")))
      (ok (equal "3" (pg::sql-setting-value "extra_float_digits")))
      (ok (intake-fails-p
           (lambda () (pg::session-set-extra-setting "extra_float_digits" "4"))))))

(deftest startup-candidate-preparation-owns-inputs-without-publishing
    (let* ((settings (pg::startup-default-settings "/tmp/prepared-settings/"))
           (native (make-hash-table :test #'equal))
           (overrides (make-hash-table :test #'equal))
           (text (copy-seq "host all alice 127.0.0.1/32 trust"))
           (policy (pg::make-authentication-policy
                    :hba-text text :rules (pg::hba-parse-text text)))
           (pg::*physical-follow-desired* nil)
           (pg::*physical-recovery-state* nil)
           (pg::*startup-installed-configuration* nil)
           (pg::*startup-server-settings* :unchanged)
           (pg::*authentication-policy* :unchanged))
      (setf (gethash "cluster_name" settings) (list :value (copy-seq "cluster") :source :file)
            (gethash "primary_conninfo" settings)
            (list :value (pg::string->bytes "host=first") :source :file)
            (gethash "host" native) (copy-seq "localhost")
            (gethash "checkpoint_timeout" overrides) (copy-seq "30"))
      (let* ((candidate (pg::startup-prepare-installation settings native overrides policy))
             (owned (pg::startup-configuration-settings candidate))
             (auth (pg::startup-configuration-authentication candidate))
             (rule (first (pg::authentication-policy-rules policy)))
             (token (first (pg::hba-rule-users rule))))
        (setf (char (getf (gethash "cluster_name" settings) :value) 0) #\X
              (aref (getf (gethash "primary_conninfo" settings) :value) 0) 88
              (char (gethash "host" native) 0) #\X
              (char (gethash "checkpoint_timeout" overrides) 0) #\9
              (char text 0) #\X
              (char (pg::hba-token-text token) 0) #\X
              (aref (pg::hba-rule-network rule) 0) 10)
        (ok (equal "cluster" (pg::startup-setting-value owned "cluster_name")))
        (ok (equalp (pg::string->bytes "host=first")
                    (pg::startup-setting-value owned "primary_conninfo")))
        (ok (equal "localhost" (gethash "host" (pg::startup-configuration-native candidate))))
        (ok (equal "30" (gethash "checkpoint_timeout" (pg::startup-configuration-overrides candidate))))
        (ok (equal "host all alice 127.0.0.1/32 trust" (pg::authentication-policy-hba-text auth)))
        (ok (eq :trust (pg::hba-match-rules (pg::authentication-policy-rules auth)
                                            "alice" "postgres" #(127 0 0 1))))
        (ok (eq :unchanged pg::*startup-server-settings*))
        (ok (eq :unchanged pg::*authentication-policy*))
        (ok (null pg::*physical-follow-desired*)))))

(defun call-with-startup-candidate-test (function)
  (let ((pg::*startup-installed-configuration* nil)
        (pg::*startup-server-settings* nil)
        (pg::*startup-native-inputs* nil) (pg::*startup-command-overrides* nil)
        (pg::*authentication-policy* nil) (pg::*physical-follow-desired* nil)
        (pg::*physical-recovery-state* nil) (pg::*postmaster-data-lock* nil)
        (pg::*enable-hot-standby* pg::*enable-hot-standby*)
        (pg::*wal-level* pg::*wal-level*) (pg::*wal-keep-size-mb* pg::*wal-keep-size-mb*)
        (pg::*physical-restartpoint-timeout* pg::*physical-restartpoint-timeout*)
        (pg::*physical-restartpoint-wal-bytes* pg::*physical-restartpoint-wal-bytes*)
        (pg::*max-slot-wal-keep-bytes* pg::*max-slot-wal-keep-bytes*)
        (pg::*wal-slot-retention-policy* pg::*wal-slot-retention-policy*)
        (pg::*max-replication-slots* pg::*max-replication-slots*)
        (pg::*max-connections* pg::*max-connections*) (pg::*max-wal-senders* pg::*max-wal-senders*))
    (funcall function)))

(defun call-with-runtime-installation-test (function)
  (call-with-startup-candidate-test
   (lambda ()
     (call-with-pid-owner
      (lambda (directory)
        (let* ((pg::*sync-replication-state* (pg::make-sync-replication-state :source-id :runtime-source))
               (pg::*installed-resource-parameters* nil)
               (pg::*wal-sender-registry* (make-hash-table :test #'eq))
               (settings (pg::startup-default-settings (namestring directory)))
               (native (make-hash-table :test #'equal))
               (overrides (make-hash-table :test #'equal))
               (policy (pg::authentication-prepare-startup
                        (pg::startup-resolve-auth-files settings directory)))
               (candidate (pg::startup-prepare-installation settings native overrides policy)))
          ;; Component setup deliberately excludes the runtime commit under test.
          (pg::physical-follow-call-with-desired-install
           (pg::startup-configuration-desired candidate)
           (lambda () (pg::startup-publish-configuration candidate))
           (lambda () (pg::startup-check-installation-predecessor candidate)))
          (setf pg::*installed-resource-parameters* (pg::startup-resource-capacity-plan settings))
          (funcall function settings native overrides)))))))

(defun prepare-runtime-test-installation (settings native overrides)
  (pg::startup-prepare-installation
   settings native overrides
   (pg::startup-configuration-authentication (pg::startup-capture-configuration))))

(deftest malformed-synchronous-reload-preserves-installed-state
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (declare (ignore settings native overrides))
       (let ((root (pg::startup-capture-configuration))
             (desired pg::*physical-follow-desired*)
             (authentication pg::*authentication-policy*)
             (sync (multiple-value-list (pg::sync-replication-configuration-state))))
         (with-open-file (out (merge-pathnames "postgresql.auto.conf" pg::*pgdata*)
                              :direction :output :if-exists :supersede)
           (write-line "synchronous_standby_names='ANY 0 (peer)'" out))
         (ok (signals (pg::startup-reload-settings) 'error))
         (ok (eq root (pg::startup-capture-configuration)))
         (ok (eq desired pg::*physical-follow-desired*))
         (ok (eq authentication pg::*authentication-policy*))
         (ok (equal sync (multiple-value-list (pg::sync-replication-configuration-state))))))))

(deftest synchronous-root-staleness-is-rejected-before-management-claim
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let* ((old (pg::startup-capture-configuration))
              (candidate (prepare-runtime-test-installation settings native overrides))
              (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
              (claims 0))
         (multiple-value-bind (source generation) (pg::sync-replication-configuration-state)
           (pg::sync-replication-install-configuration "FIRST 1 (peer)" source source generation))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-prepare-managed-claim)
                      (lambda (desired) (declare (ignore desired)) (incf claims)))
                (ok (signals (pg::startup-commit-installation candidate) 'pg::startup-configuration-changed))
                (ok (zerop claims))
                (ok (eq old (pg::startup-capture-configuration))))
           (setf (symbol-function 'pg::physical-follow-prepare-managed-claim) claim))))))

(deftest synchronous-root-final-cas-rejects-a-late-generation-change
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let* ((old (pg::startup-capture-configuration))
              (desired pg::*physical-follow-desired*)
              (candidate (prepare-runtime-test-installation settings native overrides))
              (target (pg::startup-configuration-sync-plan candidate))
              (publisher (symbol-function 'pg::sync-replication-publish-prepared-configuration))
              (injected nil))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::sync-replication-publish-prepared-configuration)
                      (lambda (plan &rest arguments)
                        (when (and (eq plan target) (not injected))
                          (setf injected t)
                          (multiple-value-bind (source generation) (pg::sync-replication-configuration-state)
                            (pg::sync-replication-install-configuration
                             "FIRST 1 (peer)" source source generation)))
                        (apply publisher plan arguments)))
                (ok (signals (pg::startup-commit-installation candidate) 'pg::startup-configuration-changed))
                (ok injected)
                (ok (eq old (pg::startup-capture-configuration)))
                (ok (eq desired pg::*physical-follow-desired*))
                (ok (equal "FIRST 1 (peer)"
                           (nth-value 2 (pg::sync-replication-configuration-state)))))
           (setf (symbol-function 'pg::sync-replication-publish-prepared-configuration) publisher))))))

(deftest synchronous-root-and-desired-publish-before-waiter-release
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (setf (getf (gethash "synchronous_standby_names" settings) :value) "FIRST 1 (peer)")
       (pg::startup-commit-installation (prepare-runtime-test-installation settings native overrides))
       (let ((waiter
               (sb-sys:without-interrupts
                 (sb-thread:with-mutex (pg::*wal-sender-lock*)
                   (pg::sync-replication-enqueue-under-lock
                    (pg::make-backend) 100 :flush :runtime-source))))
             (complete (symbol-function 'pg::sync-replication-complete-all-under-lock))
             (observed nil))
         (setf (getf (gethash "synchronous_standby_names" settings) :value) ""
               (gethash "primary_conninfo" settings)
               (list :value (pg::string->bytes "host=next") :source :file))
         (let ((candidate (prepare-runtime-test-installation settings native overrides)))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::sync-replication-complete-all-under-lock)
                        (lambda (state)
                          (when (eq state :disabled)
                            (setf observed t)
                            (ok (not sb-sys:*interrupts-enabled*))
                            (ok (sb-thread:holding-mutex-p pg::*physical-follow-lock*))
                            (ok (sb-thread:holding-mutex-p pg::*wal-sender-lock*))
                            (ok (eq candidate (pg::startup-capture-configuration)))
                            (ok (eq (pg::startup-configuration-desired candidate) pg::*physical-follow-desired*))
                            (ok (string= "" (pg::sync-replication-state-names pg::*sync-replication-state*))))
                          (funcall complete state)))
                  (pg::startup-commit-installation candidate)
                  (ok observed)
                  (ok (eq :disabled (pg::sync-replication-waiter-state waiter))))
             (setf (symbol-function 'pg::sync-replication-complete-all-under-lock) complete)))))))

(deftest runtime-configuration-publication-keeps-an-admitted-operation-active
    (call-with-parking-test-state
     (lambda ()
       (call-with-runtime-installation-test
        (lambda (settings native overrides)
          (let ((old (pg::startup-capture-configuration)))
            (setf (getf (gethash "checkpoint_timeout" settings) :value) 42
                  (getf (gethash "wal_keep_size" settings) :value) 16)
            (let ((candidate (prepare-runtime-test-installation settings native overrides)))
              (pg::with-live-operation
                (ok (= 1 pg::*live-operation-count*))
                (ok pg::*live-operation-admission-open*)
                ;; Direct desired installation retains its quiescent contract.
                (ok (intake-fails-p
                     (lambda () (pg::physical-follow-install-desired pg::*physical-follow-desired*))))
                (ok (null (startup-installation-error-message candidate)))
                (ok (= 1 pg::*live-operation-count*))
                (ok (= 1 pg::*live-operation-depth*))
                (ok pg::*live-operation-admission-open*)
                (ok (null pg::*live-operation-quiescence-owner-thread*))
                (ok (eq candidate (pg::startup-capture-configuration)))
                (ok (= 300 (pg::startup-configuration-timeout old)))
                (ok (= 0 (pg::startup-configuration-keep-mb old)))
                (ok (= 42 (pg::startup-configuration-timeout (pg::startup-capture-configuration))))
                (ok (= 16 (pg::startup-configuration-keep-mb (pg::startup-capture-configuration))))))))))))

(deftest runtime-publication-wakes-after-unlock-before-a-pending-interrupt
    (dolist (outer-mask '(nil t))
      (call-with-runtime-installation-test
       (lambda (settings native overrides)
         (let* ((pg::*physical-follow-desired-wake* (sb-thread:make-semaphore :count 0))
                (publish (symbol-function 'pg::startup-publish-configuration))
                (observed nil) (masked nil) (returned-inside-mask nil))
           (setf (gethash "primary_conninfo" settings)
                 (list :value (pg::string->bytes "host=next") :source :file))
           (let ((candidate (prepare-runtime-test-installation settings native overrides)))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'pg::startup-publish-configuration)
                          (lambda (prepared)
                            (setf masked (not sb-sys:*interrupts-enabled*))
                            (sb-thread:interrupt-thread
                             sb-thread:*current-thread*
                             (lambda ()
                               (setf observed
                                     (list (eq candidate (pg::startup-capture-configuration))
                                           (eq (pg::startup-configuration-desired candidate)
                                               pg::*physical-follow-desired*)
                                           (sb-thread:semaphore-count pg::*physical-follow-desired-wake*)
                                           (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*)
                                           (sb-thread:holding-mutex-p pg::*physical-follow-lock*)
                                           (sb-thread:holding-mutex-p pg::*startup-configuration-lock*)))
                               (throw 'configuration-publication-cut :interrupted)))
                            (funcall publish prepared)))
                    (ok (eq :interrupted
                            (catch 'configuration-publication-cut
                              (if outer-mask
                                  (sb-sys:without-interrupts
                                    (pg::startup-commit-installation candidate)
                                    (setf returned-inside-mask t))
                                  (pg::startup-commit-installation candidate))
                              :returned)))
                    (ok masked)
                    (ok (equal '(t t 1 nil nil nil) observed))
                    (ok (eq outer-mask returned-inside-mask)))
               (setf (symbol-function 'pg::startup-publish-configuration) publish))))))))

(deftest runtime-preflight-failure-defers-a-pending-interrupt-through-unlock
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let* ((installed (pg::startup-capture-configuration))
              (desired pg::*physical-follow-desired*)
              (pg::*physical-follow-desired-wake* (sb-thread:make-semaphore :count 0))
              (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
              (delivery nil))
         (setf (gethash "primary_conninfo" settings)
               (list :value (pg::string->bytes "host=next") :source :file))
         (let ((candidate (prepare-runtime-test-installation settings native overrides)))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-follow-prepare-managed-claim)
                        (lambda (next)
                          (declare (ignore next))
                          (sb-thread:interrupt-thread
                           sb-thread:*current-thread*
                           (lambda ()
                             (setf delivery
                                   (list (eq installed (pg::startup-capture-configuration))
                                         (eq desired pg::*physical-follow-desired*)
                                         (sb-thread:semaphore-count pg::*physical-follow-desired-wake*)
                                         (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*)
                                         (sb-thread:holding-mutex-p pg::*physical-follow-lock*)))
                             (throw 'failed-configuration-cut :interrupted)))
                          (error "claim failed before publication")))
                  (ok (eq :interrupted
                          (catch 'failed-configuration-cut
                            (handler-case (pg::startup-commit-installation candidate)
                              (error () :claim-error)))))
                  (ok (equal '(t t 0 nil nil) delivery)))
             (setf (symbol-function 'pg::physical-follow-prepare-managed-claim) claim)))))))

(deftest runtime-publication-notification-errors-are-contained-after-unlock
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let ((pg::*physical-follow-desired-wake* :invalid-test-semaphore)
             (logger (symbol-function 'pg::admin-log))
             (observed nil))
         (setf (gethash "primary_conninfo" settings)
               (list :value (pg::string->bytes "host=next") :source :file))
         (let ((candidate (prepare-runtime-test-installation settings native overrides)))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::admin-log)
                        (lambda (&rest arguments)
                          (declare (ignore arguments))
                          (setf observed
                                (list (eq candidate (pg::startup-capture-configuration))
                                      (eq (pg::startup-configuration-desired candidate)
                                          pg::*physical-follow-desired*)
                                      (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*)
                                      (sb-thread:holding-mutex-p pg::*physical-follow-lock*)
                                      (sb-thread:holding-mutex-p pg::*startup-configuration-lock*)))))
                  (ok (null (startup-installation-error-message candidate)))
                  (ok (equal '(t t nil nil nil) observed)))
             (setf (symbol-function 'pg::admin-log) logger)))))))

(defun startup-installation-error-message (candidate)
  (handler-case (progn (pg::startup-commit-installation candidate) nil)
    (error (condition) (princ-to-string condition))))

(deftest runtime-installation-checks-actual-capacity-before-management-claims
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let ((installed (pg::startup-capture-configuration))
             (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
             (claims 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-prepare-managed-claim)
                      (lambda (desired) (declare (ignore desired)) (incf claims)))
                (dolist (capacity (list nil (pg::make-resource-parameters 100 8 10 0 64)))
                  (let* ((pg::*installed-resource-parameters* capacity)
                         (candidate (prepare-runtime-test-installation settings native overrides)))
                    (ok (search "resource capacity" (or (startup-installation-error-message candidate) "")))
                    (ok (eq installed (pg::startup-capture-configuration)))
                    (ok (zerop claims)))))
           (setf (symbol-function 'pg::physical-follow-prepare-managed-claim) claim))))))

(deftest runtime-installation-rejects-effective-postmaster-changes-before-claims
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let ((installed (pg::startup-capture-configuration))
             (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
             (claims 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-prepare-managed-claim)
                      (lambda (desired) (declare (ignore desired)) (incf claims)))
                (dolist (change '(("wal_level" "logical") ("max_replication_slots" 11)
                                  ("listen_addresses" "localhost") ("reserved_connections" 1)))
                  (let ((changed (pg::startup-copy-input settings)))
                    (setf (getf (gethash (first change) changed) :value) (second change))
                    (let ((candidate (prepare-runtime-test-installation changed native overrides)))
                      (ok (search "requires restart" (or (startup-installation-error-message candidate) "")))
                      (ok (eq installed (pg::startup-capture-configuration)))
                      (ok (zerop claims))))))
           (setf (symbol-function 'pg::physical-follow-prepare-managed-claim) claim))))))

(deftest runtime-installation-requires-owned-data-and-complete-authentication
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let ((installed (pg::startup-capture-configuration))
             (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
             (claims 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-prepare-managed-claim)
                      (lambda (desired) (declare (ignore desired)) (incf claims)))
                (let* ((pg::*postmaster-data-lock* nil)
                       (candidate (prepare-runtime-test-installation settings native overrides)))
                  (ok (search "ownership" (or (startup-installation-error-message candidate) ""))))
                (let* ((pg::*postmaster-pid-inode* -1)
                       (candidate (prepare-runtime-test-installation settings native overrides)))
                  (ok (search "ownership" (or (startup-installation-error-message candidate) ""))))
                (let* ((pg::*pgdata* #p"/tmp/unowned-runtime-directory/")
                       (candidate (prepare-runtime-test-installation settings native overrides)))
                  (ok (search "ownership" (or (startup-installation-error-message candidate) ""))))
                (let ((candidate (pg::startup-prepare-installation settings native overrides nil)))
                  (ok (search "authentication" (or (startup-installation-error-message candidate) ""))))
                (ok (eq installed (pg::startup-capture-configuration)))
                (ok (zerop claims)))
           (setf (symbol-function 'pg::physical-follow-prepare-managed-claim) claim))))))

(deftest runtime-installation-keeps-capacity-and-full-slot-registry
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let ((capacity pg::*installed-resource-parameters*)
             (pg::*wal-replication-slots* (make-hash-table :test #'equal)))
         (dotimes (index (pg::startup-setting-value settings "max_replication_slots"))
           (setf (gethash (format nil "slot-~d" index) pg::*wal-replication-slots*)
                 (pg::make-wal-replication-slot :name (format nil "slot-~d" index))))
         (let ((changed (pg::startup-copy-input settings)))
           (setf (getf (gethash "checkpoint_timeout" changed) :value) 42
                 (gethash "max_replication_slots" changed)
                 (list :value (pg::startup-setting-value settings "max_replication_slots")
                       :source :default :pending-restart t :desired-value 20))
           (let ((candidate (prepare-runtime-test-installation changed native overrides)))
             (ok (null (startup-installation-error-message candidate)))
             (ok (eq candidate (pg::startup-capture-configuration)))
             (ok (eq capacity pg::*installed-resource-parameters*))
             (ok (= 42 pg::*physical-restartpoint-timeout*))
             (ok (= 10 (hash-table-count pg::*wal-replication-slots*)))))))))

(deftest runtime-managed-claim-checks-immutable-provenance-outside-follow-lock
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let* ((base (list :phase 2 :system-id 7 :manifest-digest 9 :timeline 1
                          :checkpoint 32 :end 64 :cluster-identity "base"))
              (pg::*physical-recovery-state* base)
              (pg::*physical-recovery-failed-p* nil)
              (installed (pg::startup-capture-configuration))
              (reader (symbol-function 'pg::physical-follow-read-base-provenance))
              (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
              (claims 0) (read-base base))
         (setf (gethash "primary_conninfo" settings)
               (list :value (pg::string->bytes "host=replacement") :source :file))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-read-base-provenance)
                      (lambda ()
                        (ok (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*))
                        (ok (not (sb-thread:holding-mutex-p pg::*physical-follow-lock*)))
                        read-base)
                      (symbol-function 'pg::physical-follow-prepare-managed-claim)
                      (lambda (desired) (declare (ignore desired)) (incf claims)))
                (dolist (field '(:system-id :manifest-digest :timeline :checkpoint :end :cluster-identity))
                  (setf read-base (copy-list base)
                        (getf read-base field) (if (eq field :cluster-identity) "other" 999))
                  (let ((candidate (prepare-runtime-test-installation settings native overrides)))
                    (ok (search "base provenance" (or (startup-installation-error-message candidate) "")))
                    (ok (eq installed (pg::startup-capture-configuration)))
                    (ok (zerop claims))
                    (ok (not pg::*physical-recovery-failed-p*))))
                ;; Replay progress is mutable and is not part of the base identity.
                (setf read-base (list* :applied 999 :next-xid 1000 (copy-list base)))
                (let ((candidate (prepare-runtime-test-installation settings native overrides)))
                  (ok (null (startup-installation-error-message candidate)))
                  (ok (eq candidate (pg::startup-capture-configuration)))
                  (ok (= 1 claims))))
           (setf (symbol-function 'pg::physical-follow-read-base-provenance) reader
                 (symbol-function 'pg::physical-follow-prepare-managed-claim) claim))))))

(deftest runtime-installation-rechecks-ownership-after-managed-claim
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let ((installed (pg::startup-capture-configuration))
             (inode pg::*postmaster-pid-inode*)
             (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
             (claims 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-prepare-managed-claim)
                      (lambda (desired)
                        (declare (ignore desired))
                        (incf claims)
                        (setf pg::*postmaster-pid-inode* -1)))
                (let ((candidate (prepare-runtime-test-installation settings native overrides)))
                  (ok (search "ownership" (or (startup-installation-error-message candidate) "")))
                  (ok (= 1 claims))
                  (ok (eq installed (pg::startup-capture-configuration)))))
           (setf pg::*postmaster-pid-inode* inode
                 (symbol-function 'pg::physical-follow-prepare-managed-claim) claim))))))

(deftest runtime-authentication-rules-and-backup-use-the-same-retained-text
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let* ((installed (pg::startup-capture-configuration))
              (original (pg::startup-configuration-authentication installed))
              (text (format nil "host all all all reject~%"))
              (policy (pg::make-authentication-policy
                       :rules (pg::authentication-policy-rules original)
                       :hba-text text :ident-text ""
                       :hba-path (pg::authentication-policy-hba-path original)
                       :ident-path (pg::authentication-policy-ident-path original)))
              (candidate (pg::startup-prepare-installation settings native overrides policy)))
         (ok (null (startup-installation-error-message candidate)))
         (let ((owned (pg::startup-configuration-authentication candidate)))
           (ok (eq :reject (pg::hba-match-rules
                            (pg::authentication-policy-rules owned)
                            "alice" "postgres" #(127 0 0 1))))
           (with-physical-store-directory (backup)
             (pg::authentication-write-backup-policy owned backup)
             (ok (eq :reject (pg::hba-match-rules
                              (pg::hba-read-file (merge-pathnames "pg_hba.conf" backup))
                              "alice" "postgres" #(127 0 0 1))))))
         (let* ((wrong-path (pg::make-authentication-policy
                             :rules (pg::authentication-policy-rules original)
                             :hba-text text :ident-text ""
                             :hba-path #p"/tmp/different-runtime-hba"
                             :ident-path (pg::authentication-policy-ident-path original)))
                (invalid (pg::startup-prepare-installation settings native overrides wrong-path)))
           (ok (search "authentication" (or (startup-installation-error-message invalid) "")))
           (ok (eq candidate (pg::startup-capture-configuration))))))))

(deftest runtime-authentication-enforces-utf8-byte-bounds
    (call-with-runtime-installation-test
     (lambda (settings native overrides)
       (let ((original (pg::startup-configuration-authentication (pg::startup-capture-configuration))))
         (dolist (field '(:hba :ident))
           (let* ((prefix (if (eq field :hba) (format nil "host all all all reject~%") ""))
                  (remaining (- 1048576 (length prefix)))
                  (text (with-output-to-string (out)
                          (write-string prefix out)
                          (loop while (>= remaining 2050)
                                do (write-char #\# out)
                                   (write-string (make-string 1024 :initial-element (code-char #x3bb)) out)
                                   (terpri out)
                                   (decf remaining 2050))
                          (when (plusp remaining)
                            (write-char #\# out)
                            (decf remaining)
                            (write-string (make-string (floor remaining 2)
                                                       :initial-element (code-char #x3bb)) out)
                            (when (oddp remaining) (write-char #\Space out))))))
             (flet ((policy (text)
                      (pg::make-authentication-policy
                       :rules (pg::authentication-policy-rules original)
                       :hba-text (if (eq field :hba) text (pg::authentication-policy-hba-text original))
                       :ident-text (if (eq field :ident) text "")
                       :hba-path (pg::authentication-policy-hba-path original)
                       :ident-path (pg::authentication-policy-ident-path original))))
               (ok (= 1048576 (length (pg::string->bytes text))))
               (let ((candidate (pg::startup-prepare-installation settings native overrides (policy text))))
                 (ok (null (startup-installation-error-message candidate)))
                 (let* ((oversized (concatenate 'string text (string (code-char #x3bb))))
                        (invalid (pg::startup-prepare-installation settings native overrides
                                                                   (policy oversized))))
                   (ok (search "authentication" (or (startup-installation-error-message invalid) "")))
                   (ok (eq candidate (pg::startup-capture-configuration))))))))))))

(cl-spec:defproperty authentication-text-bound-matches-utf8-encoding
    ((size (range integer 0 1048580)) (width (range integer 0 3)))
  (:about pg::authentication-text-within-bound-p)
  (:trials (:normal 40))
  (let ((text (make-string size :initial-element
                           (code-char (nth width '(65 955 8364 128512))))))
    (eq (<= (length (pg::string->bytes text)) 1048576)
        (pg::authentication-text-within-bound-p text))))

(deftest generated-authentication-utf8-byte-bound
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'authentication-text-bound-matches-utf8-encoding :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(defun rotate-startup-candidate-test-source ()
  (sb-thread:with-mutex (pg::*physical-follow-command-lock*)
    (sb-thread:with-mutex (pg::*reload-run-lock*)
      (pg::with-live-operation-quiescence
        (pg::with-physical-follow-controller-publication (obsolete)
          (multiple-value-bind (source retired)
              (pg::sync-replication-new-source-incarnation :defer-notifications t)
            (setf obsolete retired)
            source))))))

(deftest startup-candidates-reject-a-changed-source-before-management-claims
    (call-with-startup-candidate-test
     (lambda ()
       (let* ((pg::*sync-replication-state* (pg::make-sync-replication-state :source-id :source-a))
              (pg::*wal-sender-registry* (make-hash-table :test #'eq))
              (pg::*physical-recovery-failed-p* nil)
              (settings (pg::startup-default-settings "/tmp/source-predecessor/"))
              (native (make-hash-table :test #'equal))
              (overrides (make-hash-table :test #'equal))
              (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
              (claims 0))
         (install-component-startup-settings settings native overrides nil)
         (let ((installed (pg::startup-capture-configuration)))
           (setf (getf (gethash "checkpoint_timeout" settings) :value) 42)
           (let ((stale (pg::startup-prepare-installation settings native overrides nil)))
             (rotate-startup-candidate-test-source)
             (unwind-protect
                  (progn
                    (setf (symbol-function 'pg::physical-follow-prepare-managed-claim)
                          (lambda (desired) (declare (ignore desired)) (incf claims)))
                    (ok (signals (commit-component-startup-installation stale) 'pg::startup-configuration-changed))
                    (ok (zerop claims))
                    (ok (eq installed (pg::startup-capture-configuration)))
                    (ok (not pg::*physical-recovery-failed-p*))
                    (let ((fresh (pg::startup-prepare-installation settings native overrides nil)))
                      (commit-component-startup-installation fresh)
                      (ok (eq fresh (pg::startup-capture-configuration)))
                      (ok (= 42 pg::*physical-restartpoint-timeout*))
                      (ok (= 1 claims))))
               (setf (symbol-function 'pg::physical-follow-prepare-managed-claim) claim))))))))

(deftest startup-preparation-retains-its-desired-basis-through-authentication-copy
    (call-with-startup-candidate-test
     (lambda ()
       (let* ((pg::*sync-replication-state* (pg::make-sync-replication-state :source-id :source-a))
              (pg::*wal-sender-registry* (make-hash-table :test #'eq))
              (settings (pg::startup-default-settings "/tmp/desired-predecessor/"))
              (native (make-hash-table :test #'equal))
              (overrides (make-hash-table :test #'equal))
              (copy-policy (symbol-function 'pg::authentication-copy-policy))
              (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
              (claims 0) (stale nil))
         (install-component-startup-settings settings native overrides nil)
         (let* ((installed (pg::startup-capture-configuration))
                (replacement (pg::physical-follow-next-desired
                              pg::*physical-follow-desired* "host=replacement" "" "walreceiver" nil t)))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::authentication-copy-policy)
                        (lambda (policy)
                          (prog1 (funcall copy-policy policy)
                            (pg::physical-follow-install-desired replacement))))
                  (setf stale (pg::startup-prepare-installation settings native overrides nil)))
             (setf (symbol-function 'pg::authentication-copy-policy) copy-policy))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-follow-prepare-managed-claim)
                        (lambda (desired) (declare (ignore desired)) (incf claims)))
                  (ok (signals (commit-component-startup-installation stale) 'pg::physical-follow-generation-changed))
                  (ok (zerop claims))
                  (ok (eq installed (pg::startup-capture-configuration)))
                  (ok (eq replacement pg::*physical-follow-desired*))
                  (let ((fresh (pg::startup-prepare-installation settings native overrides nil)))
                    (commit-component-startup-installation fresh)
                    (ok (eq fresh (pg::startup-capture-configuration)))
                    (ok (eq (pg::startup-configuration-desired fresh) pg::*physical-follow-desired*))
                    (ok (= 1 claims))))
             (setf (symbol-function 'pg::physical-follow-prepare-managed-claim) claim)))))))

(deftest startup-reload-captures-its-source-before-reading-files
    (call-with-startup-candidate-test
     (lambda ()
       (let* ((pg::*pgdata* #p"/tmp/reload-source-predecessor/")
              (pg::*sync-replication-state* (pg::make-sync-replication-state :source-id :source-a))
              (pg::*wal-sender-registry* (make-hash-table :test #'eq))
              (pg::*physical-recovery-failed-p* nil)
              (settings (pg::startup-default-settings (namestring pg::*pgdata*)))
              (native (make-hash-table :test #'equal))
              (overrides (make-hash-table :test #'equal))
              (load-settings (symbol-function 'pg::startup-load-settings))
              (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
              (moved nil) (claims 0))
         (install-component-startup-settings settings native overrides nil)
         (let ((installed (pg::startup-capture-configuration)))
           (setf (getf (gethash "checkpoint_timeout" settings) :value) 90)
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::startup-load-settings)
                        (lambda (&rest args)
                          (declare (ignore args))
                          (unless moved
                            (rotate-startup-candidate-test-source)
                            (setf moved t))
                          (pg::startup-copy-input settings))
                        (symbol-function 'pg::physical-follow-prepare-managed-claim)
                        (lambda (desired) (declare (ignore desired)) (incf claims)))
                  (ok (signals (reload-component-startup-settings) 'pg::startup-configuration-changed))
                  (ok moved)
                  (ok (zerop claims))
                  (ok (eq installed (pg::startup-capture-configuration)))
                  (ok (= 300 pg::*physical-restartpoint-timeout*))
                  (ok (not pg::*physical-recovery-failed-p*))
                  (reload-component-startup-settings)
                  (ok (= 90 pg::*physical-restartpoint-timeout*))
                  (ok (= 1 claims)))
             (setf (symbol-function 'pg::startup-load-settings) load-settings
                   (symbol-function 'pg::physical-follow-prepare-managed-claim) claim)))))))

(deftest startup-candidates-reject-stale-predecessors-before-management-claims
    (call-with-startup-candidate-test
     (lambda ()
       (let* ((settings (pg::startup-default-settings "/tmp/prepared-settings/"))
              (native (make-hash-table :test #'equal))
              (overrides (make-hash-table :test #'equal))
              (first (pg::startup-prepare-installation settings native overrides nil))
              (second (pg::startup-prepare-installation settings native overrides nil))
              (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
              (claims 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-prepare-managed-claim)
                      (lambda (desired) (declare (ignore desired)) (incf claims)))
                (commit-component-startup-installation second)
                (ok (eq second pg::*startup-installed-configuration*))
                (ok (not (eq settings pg::*startup-server-settings*)))
                (ok (= 1 claims))
                (ok (intake-fails-p (lambda () (commit-component-startup-installation first))))
                (ok (= 1 claims))
                (ok (eq second pg::*startup-installed-configuration*))
                (ok (eq (pg::startup-configuration-settings second) pg::*startup-server-settings*)))
           (setf (symbol-function 'pg::physical-follow-prepare-managed-claim) claim))))))

(deftest startup-candidate-captures-one-slot-limit-environment-value
    (call-with-startup-candidate-test
     (lambda ()
       (let ((original (symbol-function 'uiop:getenv))
             (reads 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'uiop:getenv)
                      (lambda (name)
                        (if (string= name "PG_MAX_SLOT_WAL_KEEP_BYTES")
                            (if (= (incf reads) 1) "17" "29")
                            (funcall original name))))
                (let* ((candidate
                         (pg::startup-prepare-installation
                          (pg::startup-default-settings "/tmp/prepared-settings/")
                          (make-hash-table :test #'equal) (make-hash-table :test #'equal) nil))
                       (policy (pg::startup-configuration-slot-policy candidate)))
                  (ok (= 1 reads))
                  (ok (eq :bytes (pg::wal-slot-retention-policy-mode policy)))
                  (ok (= 17 (pg::wal-slot-retention-policy-limit policy)))))
           (setf (symbol-function 'uiop:getenv) original))))))

(deftest startup-candidate-claim-failure-and-queued-interrupt-preserve-generations
    (call-with-startup-candidate-test
     (lambda ()
       (let* ((settings (pg::startup-default-settings "/tmp/prepared-settings/"))
              (native (make-hash-table :test #'equal))
              (overrides (make-hash-table :test #'equal))
              (claim (symbol-function 'pg::physical-follow-prepare-managed-claim))
              (publish (symbol-function 'pg::startup-publish-configuration))
              (observed nil) (masked nil))
         (ok (eq settings (install-component-startup-settings settings native overrides nil)))
         (let ((installed pg::*startup-installed-configuration*)
               (old-settings pg::*startup-server-settings*)
               (old-auth pg::*authentication-policy*)
               (old-desired pg::*physical-follow-desired*))
           (setf (getf (gethash "checkpoint_timeout" settings) :value) 42
                 (getf (gethash "primary_conninfo" settings) :value) (pg::string->bytes "host=next"))
           (let* ((policy (pg::make-authentication-policy
                           :rules (pg::hba-parse-text "host all all all reject")))
                  (candidate (pg::startup-prepare-installation settings native overrides policy)))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'pg::physical-follow-prepare-managed-claim)
                          (lambda (desired) (declare (ignore desired)) (error "claim failure")))
                    (ok (intake-fails-p (lambda () (commit-component-startup-installation candidate))))
                    (ok (eq installed pg::*startup-installed-configuration*))
                    (ok (eq old-settings pg::*startup-server-settings*))
                    (ok (eq old-auth pg::*authentication-policy*))
                    (ok (eq old-desired pg::*physical-follow-desired*))
                    (setf (symbol-function 'pg::physical-follow-prepare-managed-claim) claim
                          (symbol-function 'pg::startup-publish-configuration)
                          (lambda (prepared)
                            (setf masked (not sb-sys:*interrupts-enabled*))
                            (sb-thread:interrupt-thread
                             sb-thread:*current-thread*
                             (lambda ()
                               (setf observed
                                     (and (eq candidate pg::*startup-installed-configuration*)
                                          (eq (pg::startup-configuration-settings candidate)
                                              pg::*startup-server-settings*)
                                          (eq (pg::startup-configuration-authentication candidate)
                                              pg::*authentication-policy*)
                                          (eq (pg::startup-configuration-desired candidate)
                                              pg::*physical-follow-desired*)
                                          (= 42 pg::*physical-restartpoint-timeout*)))))
                            (funcall publish prepared)))
                    (commit-component-startup-installation candidate)
                    (ok masked)
                    (ok observed)
                    (ok (not (eq old-desired pg::*physical-follow-desired*))))
               (setf (symbol-function 'pg::physical-follow-prepare-managed-claim) claim
                     (symbol-function 'pg::startup-publish-configuration) publish))))))))

(deftest startup-candidate-explicit-nil-authentication-does-not-read-policy
    (call-with-startup-candidate-test
     (lambda ()
       (install-component-startup-settings
        (pg::startup-default-settings "/tmp/prepared-settings/")
        (make-hash-table :test #'equal) (make-hash-table :test #'equal)
        (pg::make-authentication-policy :rules (pg::hba-parse-text "host all all all trust")))
       (let ((read (symbol-function 'pg::authentication-read-policy))
             (pg::*authentication-policy* t)
             (calls 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::authentication-read-policy)
                      (lambda (settings)
                        (declare (ignore settings))
                        (incf calls)
                        (pg::make-authentication-policy
                         :rules (pg::hba-parse-text "host all all all trust"))))
                (let* ((settings (pg::startup-default-settings "/tmp/prepared-settings/"))
                       (native (make-hash-table :test #'equal))
                       (overrides (make-hash-table :test #'equal))
                       (default (pg::startup-prepare-installation settings native overrides))
                       (explicit (pg::startup-prepare-installation settings native overrides nil)))
                  (ok (= 1 calls))
                  (ok (pg::startup-configuration-authentication default))
                  (ok (null (pg::startup-configuration-authentication explicit)))))
           (setf (symbol-function 'pg::authentication-read-policy) read))))))

(deftest startup-authentication-completion-publishes-one-root-and-keeps-follow-identity
    (call-with-startup-candidate-test
     (lambda ()
       (let ((settings (pg::startup-default-settings "/tmp/prepared-settings/"))
             (native (make-hash-table :test #'equal))
             (overrides (make-hash-table :test #'equal)))
         (install-component-startup-settings settings native overrides nil)
         (let* ((first pg::*startup-installed-configuration*)
                (desired pg::*physical-follow-desired*)
                (policy (pg::make-authentication-policy
                         :rules (pg::hba-parse-text "host all all all trust"))))
           (install-component-startup-settings
            (pg::startup-configuration-settings first)
            (pg::startup-configuration-native first)
            (pg::startup-configuration-overrides first) policy)
           (let ((second pg::*startup-installed-configuration*))
             (ok (eq (pg::startup-configuration-identity first)
                     (pg::startup-configuration-predecessor second)))
             (ok (symbolp (pg::startup-configuration-predecessor second)))
             (ok (not (eq first second)))
             (ok (eq desired pg::*physical-follow-desired*))
             (ok (eq pg::*authentication-policy*
                     (pg::startup-configuration-authentication second)))
             (ok (not (eq policy pg::*authentication-policy*)))))))))

(deftest startup-follow-notification-failure-does-not-reject-published-settings
    (call-with-startup-candidate-test
     (lambda ()
       (let ((pg::*physical-follow-desired-wake* :invalid-test-semaphore)
             (settings (pg::startup-default-settings "/tmp/prepared-settings/")))
         (setf (getf (gethash "primary_conninfo" settings) :value) (pg::string->bytes "host=next"))
         (ok (eq settings (install-component-startup-settings
                           settings (make-hash-table :test #'equal)
                           (make-hash-table :test #'equal) nil)))
         (let ((installed pg::*startup-installed-configuration*))
           (ok installed)
           (ok (eq pg::*physical-follow-desired*
                   (pg::startup-configuration-desired installed)))
           (ok (equalp (pg::string->bytes "host=next")
                       (pg::startup-setting-value pg::*startup-server-settings* "primary_conninfo"))))))))

(defun prepare-reader-test-configuration (settings &optional (native (make-hash-table :test #'equal)))
  (let ((pg::*startup-installed-configuration* nil)
        (pg::*physical-follow-desired* nil)
        (pg::*physical-recovery-state* nil))
    (pg::startup-prepare-installation settings native (make-hash-table :test #'equal) nil)))

(defun call-with-startup-settings-reader-test (function)
  ;; Settings rows read the same acknowledged logical-info cache as SQL.
  (let* ((pg::*wal-storage-incarnation* (gensym "SETTINGS-READER-"))
         (pg::*wal-logical-info*
           (pg::%make-wal-logical-info pg::*wal-storage-incarnation* 1 nil))
         (pg::*wal-logical-info-generation* 1)
         (pg::*wal-ready* t) (pg::*wal-poisoned* nil)
         (pg::*physical-recovery-state* nil)
         (pg::*physical-recovery-failed-p* nil)
         (pg::*xid-lock* (sb-thread:make-mutex :name "settings reader XID"))
         (pg::*backend* (pg::make-backend)))
    (sb-thread:with-mutex (pg::*xid-lock*)
      (pg::wal-logical-info-initialize-backend-under-xid-lock pg::*backend*))
    (funcall function)))

(deftest installed-settings-use-one-root-and-ignore-mirrors-and-environment
    (call-with-startup-settings-reader-test
     (lambda ()
       (call-with-startup-candidate-test
        (lambda ()
          (let* ((settings (pg::startup-default-settings "/tmp/reader-settings/"))
                 (native (make-hash-table :test #'equal))
                 (overrides (make-hash-table :test #'equal))
                 (row (symbol-function 'pg::startup-settings-row))
                 (getenv (symbol-function 'uiop:getenv))
                 (swapped nil))
            (setf (getf (gethash "cluster_name" settings) :value) "root"
                  (gethash "max-slot-wal-keep-bytes" native) "17")
            (install-component-startup-settings settings native overrides nil)
            (let ((first pg::*startup-installed-configuration*))
              (setf (getf (gethash "cluster_name" settings) :value) "new"
                    (gethash "max-slot-wal-keep-bytes" native) "29")
              (let ((next (pg::startup-prepare-installation settings native overrides nil)))
                (ok (eq first (pg::startup-capture-configuration)))
                (setf pg::*startup-server-settings* settings
                      pg::*startup-native-inputs* (make-hash-table :test #'equal)
                      pg::*max-slot-wal-keep-bytes* 999)
                (unwind-protect
                     (progn
                       (setf (symbol-function 'uiop:getenv)
                             (lambda (name)
                               (if (string= name "PG_MAX_SLOT_WAL_KEEP_BYTES")
                                   (error "installed reader reread environment")
                                   (funcall getenv name))))
                       (ok (equal "root" (pg::startup-setting-show-value "cluster_name")))
                       (ok (equal "17B" (pg::startup-setting-show-value "max_slot_wal_keep_size")))
                       (setf (symbol-function 'pg::startup-settings-row)
                             (lambda (name entry &optional configuration)
                               (ok (not (sb-thread:holding-mutex-p pg::*startup-configuration-lock*)))
                               (unless swapped
                                 (setf pg::*startup-installed-configuration* next swapped t))
                               (funcall row name entry configuration)))
                       (let* ((rows (pg::startup-settings-rows))
                              (cluster (find "cluster_name" rows :key (lambda (item) (aref item 0)) :test #'equal))
                              (limit (find "max_slot_wal_keep_size" rows :key (lambda (item) (aref item 0)) :test #'equal)))
                         (ok (equal "root" (aref cluster 1)))
                         (ok (equal "17" (aref limit 1)))
                         (ok (equal "B" (aref limit 2)))
                         (ok (equal "command line" (aref limit 5)))))
                  (setf (symbol-function 'pg::startup-settings-row) row
                        (symbol-function 'uiop:getenv) getenv))))))))))

(deftest installed-byte-policy-keeps-environment-provenance-after-preparation
    (call-with-startup-candidate-test
     (lambda ()
       (let ((getenv (symbol-function 'uiop:getenv))
             (preparing t))
         (unwind-protect
              (progn
                (setf (symbol-function 'uiop:getenv)
                      (lambda (name)
                        (if (string= name "PG_MAX_SLOT_WAL_KEEP_BYTES")
                            (if preparing "17" (error "unexpected installed environment read"))
                            (funcall getenv name))))
                (setf pg::*startup-installed-configuration*
                      (prepare-reader-test-configuration
                       (pg::startup-default-settings "/tmp/environment-generation/"))
                      preparing nil)
                (let* ((configuration (pg::startup-require-configuration))
                       (entry (gethash "max_slot_wal_keep_size"
                                       (pg::startup-configuration-settings configuration)))
                       (row (pg::startup-settings-row "max_slot_wal_keep_size" entry configuration)))
                  (ok (equal "17" (aref row 1)))
                  (ok (equal "B" (aref row 2)))
                  (ok (equal "environment variable" (aref row 5)))
                  (ok (equal "17B" (pg::startup-setting-show-value "max_slot_wal_keep_size")))))
           (setf (symbol-function 'uiop:getenv) getenv))))))

(deftest installed-readers-do-not-infer-a-root-from-legacy-globals
    (call-with-startup-candidate-test
     (lambda ()
       (let ((pg::*backend* (pg::make-backend)))
         (setf pg::*startup-server-settings* (pg::startup-default-settings "/tmp/uninstalled/")
               pg::*authentication-policy*
               (pg::make-authentication-policy :rules (pg::hba-parse-text "host all all all trust")))
         (ok (null (pg::startup-capture-configuration)))
         (ok (intake-fails-p #'pg::startup-require-configuration))
         (ok (null (pg::startup-setting-show-value "cluster_name")))
         (ok (equal '("application_name" "deadlock_timeout" "enable_indexonlyscan" "enable_partition_pruning"
                      "pg_stat_statements.track" "pg_stat_statements.track_planning" "pg_trgm.similarity_threshold"
                      "statement_timeout" "temp_file_limit" "work_mem")
                    (sort (mapcar (lambda (row) (aref row 0)) (pg::startup-settings-rows))
                          #'string<)))
         (ok (intake-fails-p #'pg::authentication-capture-policy))))))

(deftest reload-inputs-cannot-be-stamped-as-a-newer-roots-successor
    (call-with-startup-candidate-test
     (lambda ()
       (let* ((pg::*pgdata* #p"/tmp/snapshot-reload/")
              (settings (pg::startup-default-settings (namestring pg::*pgdata*)))
              (native (make-hash-table :test #'equal))
              (overrides (make-hash-table :test #'equal))
              (load-settings (symbol-function 'pg::startup-load-settings)))
         (install-component-startup-settings settings native overrides nil)
         (let* ((first pg::*startup-installed-configuration*)
                (old-input (pg::startup-copy-input (pg::startup-configuration-settings first))))
           (setf (getf (gethash "checkpoint_timeout" settings) :value) 42
                 (getf (gethash "checkpoint_timeout" old-input) :value) 90)
           (let ((next (pg::startup-prepare-installation settings native overrides nil)))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'pg::startup-load-settings)
                          (lambda (captured-native captured-overrides &rest arguments)
                            (declare (ignore arguments))
                            (ok (eq captured-native (pg::startup-configuration-native first)))
                            (ok (eq captured-overrides (pg::startup-configuration-overrides first)))
                            (commit-component-startup-installation next)
                            old-input))
                    (ok (intake-fails-p #'reload-component-startup-settings))
                    (ok (eq next (pg::startup-capture-configuration)))
                    (ok (= 42 pg::*physical-restartpoint-timeout*)))
               (setf (symbol-function 'pg::startup-load-settings) load-settings))))))))

(deftest application-name-normalization-clips-before-byte-escaping
    (ok (equal "plain" (pg::session-normalize-application-name "plain")))
  (ok (equal "a\\x0a\\xc3\\xa9" (pg::session-normalize-application-name (format nil "a~%é"))))
  (ok (equal (make-string 63 :initial-element #\x)
             (pg::session-normalize-application-name (make-string 100 :initial-element #\x))))
  (ok (equal (make-string 62 :initial-element #\x)
             (pg::session-normalize-application-name
              (concatenate 'string (make-string 62 :initial-element #\x) "é"))))
  (ok (= 248 (length (pg::session-normalize-application-name
                      (make-string 32 :initial-element #\é))))))

(deftest application-name-setting-keeps-slot-reset-and-transaction-state-together
    (let ((pg::*backend* (pg::make-backend)) (output (make-broadcast-stream)))
      (pg::session-apply-startup-options
       '(("options" . "-c application_name=option") ("application_name" . "startup")))
      (ok (equal "startup" (pg::sql-setting-value "application_name")))
      (ok (equal "startup" (pg::backend-application-name pg::*backend*)))
      (pg::command-begin output nil)
      (pg::session-set-application-name "session")
      (pg::session-set-application-name "local1" t)
      (pg::session-set-application-name "local2" t)
      (ok (equal "local2" (pg::backend-application-name pg::*backend*)))
      (pg::command-commit output)
      (ok (equal "session" (pg::sql-setting-value "application_name")))
      (ok (equal "session" (pg::backend-application-name pg::*backend*)))
      (pg::command-begin output nil)
      (pg::session-set-application-name "local" t)
      (pg::session-set-application-name "wins")
      (pg::command-commit output)
      (ok (equal "wins" (pg::sql-setting-value "application_name")))
      (pg::command-begin output nil)
      (pg::session-set-application-name "aborted")
      (pg::abort-transaction-block)
      (ok (equal "wins" (pg::backend-application-name pg::*backend*)))
      (pg::command-rollback output)
      (ok (equal "wins" (pg::sql-setting-value "application_name")))
      (pg::session-set-application-name :default)
      (ok (equal "startup" (pg::backend-application-name pg::*backend*)))
      (ok (equal "client" (aref (pg::session-application-name-settings-row) 5)))
      (pg::session-set-application-name "reset-all")
      (pg::session-reset-all-settings)
      (ok (equal "startup" (pg::backend-application-name pg::*backend*)))
      (ok (getf (first (pg::parse-statements "SET LOCAL application_name='local'")) :local-p))
      (ok (getf (first (pg::parse-statements "SET LOCAL search_path=public")) :local-p))))

(deftest application-name-activity-slot-clips-the-expanded-guc
    (let ((pg::*backend* (pg::make-backend)))
      (pg::session-set-application-name (make-string 32 :initial-element #\é))
      (ok (= 248 (length (pg::sql-setting-value "application_name"))))
      (ok (= 63 (length (pg::backend-application-name pg::*backend*))))
      (ok (equal (subseq (pg::sql-setting-value "application_name") 0 63)
                 (pg::backend-application-name pg::*backend*)))))

(deftest application-name-finalization-survives-pending-reset-boundary-interrupt
    (dolist (commit-p '(t nil))
      (let ((pg::*backend* (pg::make-backend))
            (original (symbol-function 'pg::reset-backend-transaction))
            (caught nil))
        (pg::session-set-application-name "base")
        (pg::command-begin (make-broadcast-stream) nil)
        (pg::session-set-application-name "session")
        (pg::session-set-application-name "local" t)
        (unwind-protect
             (progn
               (setf (symbol-function 'pg::reset-backend-transaction)
                     (lambda (backend)
                       (funcall original backend)
                       (sb-thread:interrupt-thread
                        sb-thread:*current-thread*
                        (lambda () (error "application-name reset boundary")))))
               (handler-case
                   (if commit-p (pg::commit-transaction) (pg::abort-transaction))
                 (simple-error (condition)
                   (setf caught (equal "application-name reset boundary" (princ-to-string condition)))))
               (ok caught)
               (ok (eq :idle (pg::backend-state pg::*backend*)))
               (ok (equal (if commit-p "session" "base")
                          (pg::backend-application-name pg::*backend*)))
               (ok (null (gethash '(:local "application_name") (pg::backend-settings pg::*backend*))))
               (when commit-p
                 (ok (null (pg::backend-settings-transaction-start pg::*backend*)))))
          (setf (symbol-function 'pg::reset-backend-transaction) original)))))

(deftest implicit-query-block-statement-eligibility
    (dolist (sql '("SET LOCAL application_name='packet'; SELECT current_setting('application_name')"
                   "CREATE TABLE x (id integer); INSERT INTO x VALUES (1)"
                   "BEGIN; SELECT 1" "TRUNCATE x; SELECT 1" "CHECKPOINT; SELECT 1"
                   "VACUUM x; SELECT 1" "EXPLAIN SELECT 1; SELECT 1"
                   "BEGIN; SAVEPOINT x; ROLLBACK TO x; COMMIT"
                   "INSERT INTO x VALUES (1); SET TRANSACTION SNAPSHOT 'missing'"
                   "INSERT INTO x VALUES (9); SET TRANSACTION READ ONLY; SELECT 1"
                   "SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL READ COMMITTED; SELECT 1"))
      (ok (pg::implicit-query-block-statements-p (pg::parse-statements sql)) sql))
  (dolist (sql '("SELECT 1" "CREATE SEQUENCE x; SELECT 1"))
    (ok (not (pg::implicit-query-block-statements-p (pg::parse-statements sql))) sql)))

(deftest implicit-query-block-withholds-final-command-complete-on-commit-error
    (let ((pg::*backend* (pg::make-backend))
          (write-message (symbol-function 'pg::write-message))
          (commit (symbol-function 'pg::commit-transaction))
          (messages nil) (caught nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::write-message)
                   (lambda (stream type payload)
                     (declare (ignore stream payload))
                     (push type messages))
                   (symbol-function 'pg::commit-transaction)
                   (lambda () (error "injected packet commit failure")))
             (handler-case
                 (pg::execute-simple-query-statements
                  (make-broadcast-stream)
                  (pg::parse-statements "SET application_name='uncommitted'; SHOW application_name"))
               (simple-error (condition)
                 (setf caught (equal "injected packet commit failure" (princ-to-string condition)))))
             (ok caught)
             (ok (= 1 (count #\C messages)))
             (ok (member #\D messages))
             (ok (eq :idle (pg::backend-state pg::*backend*)))
             (ok (null (pg::backend-implicit-query-block pg::*backend*)))
             (ok (equal "" (pg::backend-application-name pg::*backend*)))
             (ok (null (pg::backend-settings-transaction-start pg::*backend*))))
        (setf (symbol-function 'pg::write-message) write-message
              (symbol-function 'pg::commit-transaction) commit))))

(deftest implicit-query-block-restores-all-settings-before-cleanup-interrupt
    (let ((pg::*backend* (pg::make-backend))
          (reset (symbol-function 'pg::reset-backend-transaction))
          (before-reset nil)
          (caught nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::reset-backend-transaction)
                   (lambda (backend)
                     (setf before-reset (pg::sql-setting-value "timezone"))
                     (funcall reset backend)
                     (sb-thread:interrupt-thread
                      sb-thread:*current-thread*
                      (lambda () (error "packet cleanup boundary")))))
             (handler-case
                 (pg::execute-simple-query-statements
                  (make-broadcast-stream) (pg::parse-statements "SET TIME ZONE 'Europe/Warsaw'; SELECT 1 / 0"))
               (simple-error (condition)
                 (setf caught (equal "packet cleanup boundary" (princ-to-string condition)))))
             (ok (equal "Europe/Warsaw" before-reset))
             (ok caught)
             (ok (equal "UTC" (pg::sql-setting-value "timezone")))
             (ok (eq :idle (pg::backend-state pg::*backend*)))
             (ok (null (pg::backend-implicit-query-block pg::*backend*)))
             (ok (null (pg::backend-settings-transaction-start pg::*backend*))))
        (setf (symbol-function 'pg::reset-backend-transaction) reset))))

(cl-spec:defproperty application-name-preserves-printable-ascii
    ((bits (range integer 0 4611686018427387903)) (size (range integer 0 63)))
  (:about pg::session-normalize-application-name)
  (:trials (:normal 200))
  (let ((name (map 'string (lambda (index) (code-char (+ 32 (mod (ash bits (- (mod index 50))) 95))))
                   (loop for index below size collect index))))
    (equal name (pg::session-normalize-application-name name))))

(deftest generated-application-name-printable-ascii
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'application-name-preserves-printable-ascii :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest session-startup-options-and-reset-preserve-client-baseline
    (let ((pg::*backend* (pg::make-backend)))
      (ok (equal '("-c" "custom.value=two words" "-cother.value=a\\b" "'literal'")
                 (pg::split-session-options "-c custom.value=two\\ words -cother.value=a\\\\b 'literal'")))
      (pg::session-apply-startup-options
       '(("options" . "-c statement_timeout=2s -c pg_stat_statements.track=none")))
      (ok (equal "2s" (pg::sql-setting-value "statement_timeout")))
      (ok (equal "none" (pg::sql-setting-value "pg_stat_statements.track")))
      (pg::session-set-extra-setting "test.unset" :default)
      (ok (equal "" (pg::sql-setting-value "test.unset")))
      (ok (equal "client" (aref (pg::session-timeout-settings-row) 5)))
      (pg::session-apply-startup-options '(("Statement_Timeout" . "2s")))
      (ok (equal "client" (aref (pg::session-timeout-settings-row) 5)))
      (pg::session-set-extra-setting "statement_timeout" "40ms")
      (ok (equal "40ms" (pg::sql-setting-value "statement_timeout")))
      (pg::session-set-extra-setting "statement_timeout" :default)
      (ok (equal "2s" (pg::sql-setting-value "statement_timeout")))
      (pg::session-set-extra-setting "statement_timeout" "100ms")
      (pg::session-reset-all-settings)
      (ok (equal "2s" (pg::sql-setting-value "statement_timeout")))
      (ok (intake-fails-p (lambda () (pg::session-set-extra-setting "statement_timeout" "-1"))))
      (ok (intake-fails-p (lambda () (pg::session-apply-startup-options '(("options" . "-c port=5434"))))))))

(deftest session-settings-for-patroni-role-setup
    (let ((pg::*backend* (pg::make-backend)))
      (flet ((run-sql (sql)
               (pg::execute-simple-query-statements (make-broadcast-stream)
                                                    (pg::parse-statements sql))))
        (run-sql "SET log_statement TO none; SET log_min_duration_statement TO -1;
                  SET log_min_error_statement TO 'log'; SET pg_stat_statements.track_utility TO 'off';
                  SET pgaudit.log TO none; SHOW pg_stat_statements.track_utility")
        (ok (equal "log" (pg::sql-setting-value "log_min_error_statement")))
        (ok (equal "off" (pg::sql-setting-value "pg_stat_statements.track_utility")))
        (ok (equal "none" (pg::sql-setting-value "pgaudit.log")))
        (run-sql "RESET log_statement; RESET log_min_duration_statement; RESET log_min_error_statement;
                  RESET pg_stat_statements.track_utility; RESET pgaudit.log")
        (ok (equal "error" (pg::sql-setting-value "log_min_error_statement")))
        (ok (equal "" (pg::sql-setting-value "pg_stat_statements.track_utility")))
        (ok (intake-fails-p (lambda () (run-sql "SET log_statement TO all")))))))

(deftest role-options-for-patroni-bootstrap-parse-at-both-entry-points
    (let* ((create "CREATE ROLE \"Replica Login\" WITH REPLICATION LOGIN PASSWORD 'test''password'")
           (alter "ALTER ROLE postgres WITH NOSUPERUSER NOLOGIN PASSWORD NULL")
           (create-ast '(:type :create-role :name "Replica Login"
                         :options ((:replication . t) (:login . t) (:password . "test'password"))))
           (alter-ast '(:type :alter-role :name "postgres"
                        :options ((:superuser) (:login) (:password)))))
      (ok (equal (list create-ast alter-ast)
                 (pg::parse-statements (format nil "~a; ~a" create alter))))
      (ok (equal (list alter-ast create-ast)
                 (getf (pg::compile-do-source (format nil "BEGIN ~a; ~a; END;" alter create))
                       :statements)))
      (ok (intake-fails-p (lambda () (pg::parse-statements "ALTER ROLE postgres LOGIN NOLOGIN"))))
      (ok (intake-fails-p (lambda () (pg::parse-statements "CREATE ROLE new_role BYPASSRLS"))))))

(deftest role-verifiers-roundtrip-in-the-physical-catalog-image
    (let* ((catalog (pg::make-catalog))
           (verifier (list (make-array 16 :element-type '(unsigned-byte 8) :initial-element 1)
                           4096
                           (make-array 32 :element-type '(unsigned-byte 8) :initial-element 2)
                           (make-array 32 :element-type '(unsigned-byte 8) :initial-element 3)))
           (role (pg::make-pg-role :oid pg::+first-normal-object-id+ :name "streamer"
                                   :login-p t :replication-p t :verifier verifier
                                   :native-rewind-p t :function-grants '(:read-binary-file :stat-file))))
      (ok (zerop (hash-table-count (pg::catalog-roles
                                    (pg::catalog-from-sexp (pg::catalog-to-sexp catalog))))))
      (setf (gethash "streamer" (pg::catalog-roles catalog)) role)
      (let* ((pg::*catalog* catalog)
             (*read-eval* nil)
             (image (read-from-string (pg::bytes->string (pg::catalog-image-bytes))))
             (restored (gethash "streamer" (pg::catalog-roles (pg::catalog-from-sexp image)))))
        (ok (equalp (pg::catalog-role-to-sexp role) (pg::catalog-role-to-sexp restored)))
        (ok (typep (first (pg::pg-role-verifier restored)) '(simple-array (unsigned-byte 8) (16))))
        (ok (pg::pg-role-native-rewind-p restored))
        (ok (eq :read-binary-file (first (pg::pg-role-function-grants restored))))
        (let ((bad (copy-tree image)))
          (setf (seventh (first (getf bad :roles))) '(:unsupported))
          (ok (intake-fails-p (lambda () (pg::catalog-from-sexp bad)))))
        (push (first (getf image :roles)) (getf image :roles))
        (ok (intake-fails-p (lambda () (pg::catalog-from-sexp image)))))))

(deftest role-replacement-preserves-committed-state-until-publication
    (let* ((catalog (pg::make-catalog))
           (role (pg::catalog-role-change "replica" nil '((:login . t) (:password . "fixture"))
                                          t :oid pg::+first-normal-object-id+))
           (staged (pg::catalog-prepare-role-changes catalog (list (list "replica" nil role)))))
      (ok (null (gethash "replica" (pg::catalog-roles catalog))))
      (ok (eq role (gethash "replica" staged)))
      (setf (pg::catalog-roles catalog) staged)
      (let ((candidate (pg::catalog-role-change "replica" role '((:replication . t)) nil))
            (cleared (pg::catalog-role-change "replica" role '((:password)) nil)))
        (ok (eq (pg::pg-role-verifier role) (pg::pg-role-verifier candidate)))
        (ok (null (pg::pg-role-verifier cleared)))
        (ok (pg::pg-role-replication-p candidate))
        (ok (not (pg::pg-role-replication-p role)))
        (ok (intake-fails-p
             (lambda ()
               (pg::catalog-prepare-role-changes catalog (list (list "replica" nil candidate)))))))))

(cl-spec:defproperty session-options-roundtrip-backslash-escaped-tokens
    ((bits (range integer 0 4611686018427387903)) (size (range integer 1 40)))
  (:about pg::split-session-options)
  (:trials (:normal 200))
  (let* ((alphabet (map 'string #'code-char '(32 9 10 34 39 92 65 61 228)))
         (word (map 'string (lambda (index)
                              (char alphabet (mod (ash bits (- (mod index 50))) (length alphabet))))
                    (loop for index below size collect index)))
         (encoded (with-output-to-string (stream)
                    (loop for character across word
                          do (when (or (pg::sql-array-space-p character) (char= character #\\))
                               (write-char #\\ stream))
                             (write-char character stream)))))
    (equal (list "-c" word) (pg::split-session-options (concatenate 'string "-c " encoded)))))

(deftest generated-session-option-token-roundtrip
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'session-options-roundtrip-backslash-escaped-tokens :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest statement-timeout-safe-point-clears-expired-deadline
    (let ((pg::*backend* (pg::make-backend)))
      (setf (pg::backend-statement-deadline pg::*backend*) (1- (get-internal-real-time)))
      (ok (intake-fails-p #'pg::check-for-interrupts))
      (ok (null (pg::backend-statement-deadline pg::*backend*)))
      (pg::session-set-extra-setting "statement_timeout" "20ms")
      (pg::arm-statement-timeout)
      (ok (plusp (pg::backend-statement-deadline pg::*backend*)))
      (pg::clear-statement-timeout)
      (ok (null (pg::backend-statement-deadline pg::*backend*)))))

(deftest btree-lock-wait-observes-statement-timeout-without-leaking-ownership
    (let ((result nil) (thread nil) (relation 987654321))
      (pg::call-with-btree-relation-write-lock
       relation
       (lambda ()
         (setf thread
               (sb-thread:make-thread
                (lambda ()
                  (let ((pg::*backend* (pg::make-backend)))
                    (pg::session-set-extra-setting "statement_timeout" "40ms")
                    (pg::arm-statement-timeout)
                    (setf result
                          (intake-fails-p
                           (lambda ()
                             (pg::call-with-btree-relation-read-lock relation (lambda () nil)))))))))
         (sb-thread:join-thread thread :timeout 3 :default :timeout)
         (ok result)))
      (pg::call-with-btree-relation-write-lock relation (lambda () (ok t)))))

(deftest sql-setting-and-lower-functions-follow-c-semantics
    (let ((pg::*startup-installed-configuration* nil)
          (pg::*startup-server-settings* (pg::startup-default-settings "/tmp/data/")))
      (setf pg::*startup-installed-configuration*
            (prepare-reader-test-configuration pg::*startup-server-settings*))
      (ok (equal "5min" (pg::eval-func "current_setting" '("CHECKPOINT_TIMEOUT"))))
      (ok (eq pg::+null+ (pg::eval-func "current_setting" '("missing.setting" t))))
      (ok (eq pg::+null+ (pg::eval-func "current_setting" (list pg::+null+))))
      (ok (eq pg::+null+ (pg::eval-func "current_setting" (list "port" pg::+null+))))
      (ok (intake-fails-p (lambda () (pg::eval-func "current_setting" '("missing.setting")))))
      ;; formatting.c uses ASCII-only lower for the supported C/POSIX collation.
      (ok (equal "port ÄΣ" (pg::eval-func "lower" '("PORT ÄΣ"))))
      (ok (eq pg::+null+ (pg::eval-func "lower" (list pg::+null+))))))

(deftest scalar-array-comparison-infers-an-unspecified-parameter
    (dolist (operator '(:any :all))
      (let ((pg::*query-parameter-types* (vector nil)))
        (pg::analyze-expr (list operator "=" '(:const 1) '(:parameter 1)) nil)
        (ok (equalp #(:int4-array) pg::*query-parameter-types*))))
  (let ((pg::*query-parameter-types* (vector :int8-array)))
    (pg::analyze-expr '(:any "=" (:const 1) (:parameter 1)) nil)
    (ok (equalp #(:int8-array) pg::*query-parameter-types*)))
  (let* ((pg::*query-parameter-types* (vector nil))
         (statement (first (pg::parse-statements "SELECT 'x'::varchar = ANY($1)")))
         (target (first (getf statement :targets))))
    (pg::analyze-expr (getf target :expr) nil)
    (ok (equalp #(:text-array) pg::*query-parameter-types*))))

(deftest replication-slot-functions-infer-unspecified-parameters
    (let ((pg::*query-parameter-types* (vector nil nil)))
      (pg::analyze-call-argument-list "pg_replication_slot_advance"
                                      '((:parameter 1) (:parameter 2)) nil)
      (ok (equalp #(:name :pg-lsn) pg::*query-parameter-types*)))
  (let ((pg::*query-parameter-types* (vector nil nil)))
    (pg::analyze-call-argument-list "pg_replication_slot_advance"
                                    '((:named-arg "upto_lsn" (:parameter 1))
                                      (:named-arg "slot_name" (:parameter 2))) nil)
    (ok (equalp #(:pg-lsn :name) pg::*query-parameter-types*))))

(deftest scalar-array-all-matches-c-empty-and-null-identities
    (flet ((value (sql)
             (let* ((ast (first (pg::parse-statements sql)))
                    (expression (getf (first (getf ast :targets)) :expr)))
               (pg::eval-expr (pg::analyze-expr expression nil) nil))))
      (ok (eq t (value "SELECT 1 = ANY('{1,2}')")))
      (ok (intake-fails-p (lambda () (value "SELECT 1 = ANY('{1,bad}')"))))
      (ok (intake-fails-p
           (lambda () (value "SELECT CASE WHEN false THEN 1 = ANY('{bad}') ELSE true END"))))
      (ok (intake-fails-p (lambda () (value "SELECT 1 = ANY('{1}'::text[])"))))
      (let ((long-name (make-string 64 :initial-element #\a)))
        (ok (eq t (value (format nil "SELECT '~a'::name = ANY('{~a}')"
                                 long-name long-name)))))
      (ok (eq t (value "SELECT 'r'::\"char\" = ANY('{rel}')")))
      (ok (eq t (value "SELECT 'port' != ALL(ARRAY['host','timeout'])")))
      (ok (eq nil (value "SELECT 'port' != ALL(ARRAY['host','port'])")))
      (ok (eq pg::+null+ (value "SELECT 'port' != ALL(ARRAY['host',NULL])")))
      (ok (eq nil (value "SELECT 'port' != ALL(ARRAY[NULL,'port'])")))
      (ok (eq t (value "SELECT NULL = ALL('{}'::text[])")))
      (ok (eq nil (value "SELECT NULL = ANY('{}'::text[])")))
      (ok (eq pg::+null+ (value "SELECT 'port' = ALL(NULL)")))
      (ok (eq pg::+null+ (value "SELECT 'port' = ANY(NULL)")))
      (ok (eq pg::+null+ (value "SELECT current_setting('missing', 'true')")))))

(cl-spec:defproperty text-array-input-roundtrips-output
    ((bits (range integer 0 4611686018427387903)) (size (range integer 0 40)))
  (:about pg::sql-text-array-input)
  (:trials (:normal 200))
  (let* ((alphabet (map 'string #'code-char '(32 9 10 34 92 123 125 44 78 85 76 65 228 931)))
         (text (map 'string (lambda (index)
                              (char alphabet (mod (ash bits (- (mod index 50)))
                                                  (length alphabet))))
                    (loop for index below size collect index)))
         (array (vector pg::+null+ "" "NULL" text)))
    (equalp array (pg::sql-text-array-input (pg::sql-text-array-output array)))))

(deftest generated-text-array-roundtrip
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'text-array-input-roundtrips-output :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest text-array-input-matches-token-escaping-and-rejects-malformed-values
    (ok (equalp (vector "a b" " c " "NULL" "NULL" pg::+null+)
                (pg::sql-text-array-input "{ a b ,\" c \",\"NULL\",N\\ULL,NULL}")))
  (dolist (text '("{,}" "{a,}" "{\"a\"b}" "{a\"b}" "{a" "{}trailing"))
    (ok (intake-fails-p (lambda () (pg::sql-text-array-input text))) text)))

(deftest max-locks-reload-preserves-installed-capacity-until-restart
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (configuration (merge-pathnames "postgresql.conf" root))
             (pg::*startup-installed-configuration* nil)
             (pg::*startup-server-settings* nil)
             (pg::*startup-native-inputs* nil) (pg::*startup-command-overrides* nil)
             (pg::*installed-resource-parameters* nil)
             (pg::*managed-worker-slots* nil)
             (pg::*managed-worker-registration-closed-p* nil)
             (pg::*relation-lock-object-limit* nil) (pg::*relation-lock-owner-limit* nil))
        (write-startup-config configuration (format nil "max_locks_per_transaction=137~%"))
        (multiple-value-bind (native overrides) (pg::startup-cli-inputs (list "-D" (namestring root)))
          (install-component-startup-settings (pg::startup-load-settings native overrides) native overrides))
        (let ((installed (pg::startup-install-resource-capacity pg::*startup-server-settings*)))
          (write-startup-config configuration (format nil "max_locks_per_transaction=149~%"))
          (reload-component-startup-settings)
          (let ((entry (gethash "max_locks_per_transaction" pg::*startup-server-settings*)))
            (ok (= 137 (getf entry :value)))
            (ok (= 149 (getf entry :desired-value)))
            (ok (getf entry :pending-restart)))
          (ok (eq installed pg::*installed-resource-parameters*))
          (ok (= 137 (pg::resource-parameters-locks installed)))
          (ok (= (* 137 136) pg::*relation-lock-object-limit*))
          (ok (= (* 2 137 136) pg::*relation-lock-owner-limit*))
          (write-startup-config configuration (format nil "max_locks_per_transaction=137~%"))
          (reload-component-startup-settings)
          (ok (not (getf (gethash "max_locks_per_transaction" pg::*startup-server-settings*)
                         :pending-restart)))))))

(deftest max-locks-setting-sizes-the-shared-pool-with-c-bounds
    (let ((settings (pg::startup-default-settings "/tmp/lock-setting-test/")))
      (ok (= 128 (pg::startup-setting-value settings "max_locks_per_transaction")))
      (ok (= 10 (pg::startup-normalize-setting "max_locks_per_transaction" "10")))
      (ok (= 2147483647 (pg::startup-normalize-setting "max_locks_per_transaction" "2147483647")))
      (dolist (value '("9" "2147483648" "-1"))
        (ok (intake-fails-p
             (lambda () (pg::startup-normalize-setting "max_locks_per_transaction" value)))))
      (setf (gethash "max_locks_per_transaction" settings) (list :value 137 :source :command-line))
      (multiple-value-bind (parameters objects owners) (pg::startup-resource-capacity-plan settings)
        (ok (= 137 (pg::resource-parameters-locks parameters)))
        (ok (= (* 137 136) objects))
        (ok (= (* 2 objects) owners)))
      (ok (equal "55P02" (recovery-state-of
                          (lambda () (pg::startup-check-session-setting "max_locks_per_transaction")))))))

(deftest max-workers-setting-matches-c-bounds-and-startup-context
    (let ((settings (pg::startup-default-settings "/tmp/worker-setting-test/")))
      (ok (equal 8 (pg::startup-setting-value settings "max_worker_processes")))
      (ok (= 0 (pg::startup-normalize-setting "max_worker_processes" "0")))
      (ok (= 262143 (pg::startup-normalize-setting "max_worker_processes" "262143")))
      (dolist (value '("-1" "262144"))
        (ok (intake-fails-p
             (lambda () (pg::startup-normalize-setting "max_worker_processes" value)))))
      (ok (equal "55P02"
                 (recovery-state-of
                  (lambda () (pg::startup-check-session-setting "max_worker_processes")))))
      (setf (gethash "max_worker_processes" settings) (list :value 262143 :source :command-line))
      (ok (intake-fails-p (lambda () (pg::startup-resource-capacity-plan settings))))))

(deftest max-workers-reload-preserves-registrations-and-capacity-until-restart
    (call-with-startup-settings-reader-test
     (lambda ()
       (with-physical-store-directory (root)
         (let* ((pg::*pgdata* root)
                (configuration (merge-pathnames "postgresql.conf" root))
                (pg::*startup-installed-configuration* nil)
                (pg::*startup-server-settings* nil)
                (pg::*startup-native-inputs* nil) (pg::*startup-command-overrides* nil)
                (pg::*installed-resource-parameters* nil)
                (pg::*managed-worker-slots* nil)
                (pg::*managed-worker-registration-closed-p* nil)
                (pg::*relation-lock-object-limit* nil) (pg::*relation-lock-owner-limit* nil))
           (write-startup-config configuration (format nil "max_worker_processes=1~%"))
           (multiple-value-bind (native overrides) (pg::startup-cli-inputs (list "-D" (namestring root)))
             (install-component-startup-settings (pg::startup-load-settings native overrides) native overrides))
           (let* ((installed (pg::startup-install-resource-capacity pg::*startup-server-settings*))
                  (slots pg::*managed-worker-slots*)
                  (handle (pg::managed-worker-register (lambda () :reserved))))
             (unwind-protect
                  (progn
                    (write-startup-config configuration (format nil "max_worker_processes=2~%"))
                    (reload-component-startup-settings)
                    (let ((entry (gethash "max_worker_processes" pg::*startup-server-settings*)))
                      (ok (= 1 (getf entry :value)))
                      (ok (= 2 (getf entry :desired-value)))
                      (ok (getf entry :pending-restart)))
                    (let ((row (find "max_worker_processes" (pg::startup-settings-rows)
                                     :key (lambda (row) (aref row 0)) :test #'equal)))
                      (ok (equal "1" (pg::startup-setting-show-value "max_worker_processes")))
                      (ok (equal "1" (aref row 1)))
                      (ok (equal "postmaster" (aref row 3)))
                      (ok (equal "integer" (aref row 4)))
                      (ok (aref row 9)))
                    (ok (eq installed pg::*installed-resource-parameters*))
                    (ok (eq slots pg::*managed-worker-slots*))
                    (ok (= 1 (length slots)))
                    (ok (eq :registered (pg::managed-worker-status handle)))
                    (ok (null (pg::managed-worker-register (lambda () :overflow))))
                    (ok (= (* 128 129) pg::*relation-lock-object-limit*))
                    (let ((pg::*installed-resource-parameters* nil)
                          (pg::*managed-worker-slots* nil))
                      (let* ((settings (pg::startup-load-settings
                                        pg::*startup-native-inputs* pg::*startup-command-overrides*))
                             (restarted (pg::startup-install-resource-capacity settings)))
                        (ok (= 2 (pg::resource-parameters-workers restarted)))
                        (ok (= 2 (length pg::*managed-worker-slots*))))))
               (pg::managed-worker-request-stop handle))))))))

(cl-spec:defproperty worker-setting-sizes-installed-resource-plan
    ((workers (range integer 0 512)))
  (:about pg::startup-resource-capacity-plan)
  (:trials (:normal 200))
  (let ((settings (pg::startup-default-settings "/tmp/worker-plan-test/")))
    (setf (gethash "max_worker_processes" settings)
          (list :value workers :source :command-line))
    (multiple-value-bind (parameters objects owners)
        (pg::startup-resource-capacity-plan settings)
      (and (= workers (pg::resource-parameters-workers parameters))
           (= objects (* 128 (+ 100 workers 10 16 2)))
           (= owners (* 2 objects))))))

(deftest generated-worker-setting-resource-plan
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'worker-setting-sizes-installed-resource-plan :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest disabled-feature-defaults-match-c-metadata-and-context
    (let ((settings (pg::startup-default-settings "/tmp/disabled-features/")))
      (ok (equal 0 (pg::startup-setting-value settings "max_prepared_transactions")))
      (ok (pg::find-startup-setting "track_commit_timestamp"))
      (ok (not (pg::startup-setting-value settings "track_commit_timestamp")))
      (ok (= 262143 (pg::startup-normalize-setting "max_prepared_transactions" "262143")))
      (dolist (value '("-1" "262144"))
        (ok (intake-fails-p
             (lambda () (pg::startup-normalize-setting "max_prepared_transactions" value)))))
      (dolist (name '("recovery_target" "recovery_target_lsn" "recovery_target_name"
                      "recovery_target_time" "recovery_target_xid"))
        (ok (equal "" (pg::startup-setting-value settings name)))
        (ok (equal "" (pg::startup-normalize-setting name ""))))
      (dolist (name '("max_prepared_transactions" "track_commit_timestamp" "recovery_target"
                      "recovery_target_lsn" "recovery_target_name" "recovery_target_time"
                      "recovery_target_xid"))
        (ok (equal "55P02"
                   (recovery-state-of
                    (lambda () (pg::startup-check-session-setting name))))))))

(deftest disabled-features-check-final-values-after-configuration-precedence
    (with-physical-store-directory (root)
      (let ((configuration (merge-pathnames "postgresql.conf" root))
            (included (merge-pathnames "included.conf" root)))
        (dolist (setting '(("max_prepared_transactions" "1" "0")
                           ("track_commit_timestamp" "on" "off")
                           ("recovery_target" "immediately" "")
                           ("recovery_target_lsn" "0/no" "")
                           ("recovery_target_name" "rrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrr" "")
                           ("recovery_target_time" "today" "")
                           ("recovery_target_xid" "2" "")))
          (destructuring-bind (name enabled disabled) setting
            (write-startup-config included (format nil "~a='~a'~%" name enabled))
            (write-startup-config configuration
                                  (format nil "include='included.conf'~%~a='~a'~%" name disabled))
            (multiple-value-bind (native overrides)
                (pg::startup-cli-inputs (list "-D" (namestring root)))
              (let ((settings (pg::startup-load-settings native overrides)))
                (ok (equal (pg::startup-normalize-setting name disabled)
                           (pg::startup-setting-value settings name))))
              (write-startup-config configuration (format nil "include='included.conf'~%"))
              (ok (intake-fails-p
                   (lambda () (pg::startup-load-settings native overrides))))
              (let ((auto (merge-pathnames "postgresql.auto.conf" root)))
                (write-startup-config auto (format nil "~a='~a'~%" name disabled))
                (ok (equal (pg::startup-normalize-setting name disabled)
                           (pg::startup-setting-value (pg::startup-load-settings native overrides) name)))
                (write-startup-config auto (format nil "~a='~a'~%" name enabled))
                (multiple-value-bind (command-native command-overrides)
                    (pg::startup-cli-inputs (list "-D" (namestring root)
                                                  "-c" (format nil "~a=~a" name disabled)))
                  (ok (equal (pg::startup-normalize-setting name disabled)
                             (pg::startup-setting-value
                              (pg::startup-load-settings command-native command-overrides) name))))
                (delete-file auto))))))))

(deftest unsupported-feature-reload-preserves-the-entire-installed-configuration
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (configuration (merge-pathnames "postgresql.conf" root))
             (pg::*startup-installed-configuration* nil)
             (pg::*startup-server-settings* nil)
             (pg::*startup-native-inputs* nil) (pg::*startup-command-overrides* nil)
             (pg::*installed-resource-parameters* nil)
             (pg::*managed-worker-slots* nil)
             (pg::*managed-worker-registration-closed-p* nil)
             (pg::*relation-lock-object-limit* nil) (pg::*relation-lock-owner-limit* nil))
        (write-startup-config configuration (format nil "checkpoint_timeout=90~%"))
        (multiple-value-bind (native overrides) (pg::startup-cli-inputs (list "-D" (namestring root)))
          (install-component-startup-settings (pg::startup-load-settings native overrides) native overrides))
        (pg::startup-install-resource-capacity pg::*startup-server-settings*)
        (let ((active pg::*startup-server-settings*)
              (installed pg::*installed-resource-parameters*)
              (slots pg::*managed-worker-slots*))
          (dolist (assignment '("max_prepared_transactions=1"
                                "track_commit_timestamp=on"
                                "recovery_target='immediately'"
                                "recovery_target_lsn='0/no'"
                                "recovery_target_name='rrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrr'"
                                "recovery_target_time='today'"
                                "recovery_target_xid='2'"))
            (write-startup-config configuration (format nil "checkpoint_timeout=120~%~a~%" assignment))
            (ok (intake-fails-p #'reload-component-startup-settings))
            (ok (eq active pg::*startup-server-settings*))
            (ok (eq installed pg::*installed-resource-parameters*))
            (ok (eq slots pg::*managed-worker-slots*))
            (ok (= 90 (pg::startup-setting-value active "checkpoint_timeout")))
            (ok (zerop (pg::resource-parameters-prepared installed))))))))

(deftest direct-resource-planning-cannot-enable-unsupported-features
    (dolist (setting '(("max_prepared_transactions" . "1")
                       ("track_commit_timestamp" . "on")
                       ("recovery_target" . "immediately")
                       ("recovery_target_lsn" . "0/no")
                       ("recovery_target_name" . "rrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrr")
                       ("recovery_target_time" . "today")
                       ("recovery_target_xid" . "2")))
      (let ((settings (pg::startup-default-settings "/tmp/direct-feature-plan/")))
        (setf (gethash (car setting) settings)
              (list :value (pg::startup-normalize-setting (car setting) (cdr setting))
                    :source :command-line))
        (ok (intake-fails-p (lambda () (pg::startup-resource-capacity-plan settings)))))))

(deftest synchronous-commit-metadata-and-normalization-share-canonical-choices
    (let* ((name "synchronous_commit")
           (row (pg::startup-settings-row name '(:value "on" :source :default) nil))
           (choices (pg::sql-array-elements (aref row 6))))
      (ok (equalp #("local" "remote_write" "remote_apply" "on" "off") choices))
      (loop for choice across choices
            do (ok (equal choice (pg::startup-normalize-setting name (string-upcase choice))))
               (ok (equal choice (pg::session-normalize-synchronous-commit choice))))
      (ok (equal "off" (pg::session-normalize-synchronous-commit "false")))))

(deftest wal-settings-match-c-enum-aliases-defaults-and-context
    (call-with-startup-settings-reader-test
     (lambda ()
       (let* ((pg::*startup-installed-configuration* nil)
              (pg::*startup-server-settings* (pg::startup-default-settings "/tmp/wal-settings/"))
              (pg::*startup-native-inputs* (make-hash-table :test #'equal)))
         (ok (equal "replica" (pg::startup-setting-value pg::*startup-server-settings* "wal_level")))
         (ok (not (pg::startup-setting-value pg::*startup-server-settings* "wal_log_hints")))
         (dolist (input '("replica" "REPLICA" "archive" "hot_standby"))
           (ok (equal "replica" (pg::startup-normalize-setting "wal_level" input))))
         (ok (equal "logical" (pg::startup-normalize-setting "wal_level" "LoGiCaL")))
         (ok (pg::startup-normalize-setting "wal_log_hints" "on"))
         (dolist (input '("" "archivejunk" "invalid"))
           (ok (intake-fails-p (lambda () (pg::startup-normalize-setting "wal_level" input)))))
         (setf pg::*startup-installed-configuration*
               (prepare-reader-test-configuration pg::*startup-server-settings* pg::*startup-native-inputs*))
         (let ((row (find "wal_level" (pg::startup-settings-rows)
                          :key (lambda (row) (aref row 0)) :test #'equal)))
           (progn (ok (equal "enum" (aref row 4)))
                  (ok (equalp #("minimal" "replica" "logical")
                              (pg::sql-array-elements (aref row 6))))))
         (dolist (name '("wal_level" "wal_log_hints"))
           (ok (equal "55P02"
                      (recovery-state-of
                       (lambda () (pg::startup-check-session-setting name))))))
         (setf (gethash "wal_level" pg::*startup-server-settings*)
               (list :value "minimal" :source :command-line))
         (ok (intake-fails-p
              (lambda () (pg::startup-resource-capacity-plan pg::*startup-server-settings*))))))))

(deftest startup-settings-catalog-keeps-base-units-and-active-provenance
    (call-with-startup-settings-reader-test
     (lambda ()
       (let* ((pg::*startup-installed-configuration* nil)
              (pg::*startup-server-settings* (pg::startup-default-settings "/tmp/data/"))
              (pg::*startup-native-inputs* (make-hash-table :test #'equal)))
         (setf (gethash "checkpoint_timeout" pg::*startup-server-settings*)
               (list :value 90 :source :file :sourcefile "/tmp/include.conf" :sourceline 7)
               (gethash "port" pg::*startup-server-settings*)
               (list :value 5433 :source :command-line :pending-restart t :desired-value 5434))
         (setf pg::*startup-installed-configuration*
               (prepare-reader-test-configuration pg::*startup-server-settings* pg::*startup-native-inputs*))
         (let* ((rows (pg::startup-settings-rows))
                (timeout (find "checkpoint_timeout" rows :key (lambda (row) (aref row 0)) :test #'equal))
                (port (find "port" rows :key (lambda (row) (aref row 0)) :test #'equal)))
           (ok (equalp timeout (vector "checkpoint_timeout" "90" "s" "sighup" "integer"
                                       "configuration file" pg::+null+ "/tmp/include.conf" 7 nil)))
           (ok (equal "5433" (aref port 1)))
           (ok (eq pg::+null+ (aref port 7)))
           (ok (aref port 9))
           (ok (equal "90s" (pg::startup-setting-show-value "checkpoint_timeout")))
           (ok (equal '(1 2 3 7 8 9 12 15 16 17)
                      (mapcar #'fourth pg::+sql-settings-fields+))))))))

(deftest startup-removing-file-postmaster-default-still-needs-restart
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (configuration (merge-pathnames "postgresql.conf" root))
             (pg::*startup-installed-configuration* nil)
             (pg::*startup-server-settings* nil)
             (pg::*startup-native-inputs* nil) (pg::*startup-command-overrides* nil)
             (pg::*physical-restartpoint-timeout* 300)
             (pg::*physical-restartpoint-wal-bytes* 1073741824)
             (pg::*max-slot-wal-keep-bytes* 1073741824)
             (pg::*wal-slot-retention-policy* nil)
             (pg::*max-replication-slots* 10))
        (write-startup-config configuration (format nil "port=5433~%"))
        (multiple-value-bind (native overrides) (pg::startup-cli-inputs (list "-D" (namestring root)))
          (install-component-startup-settings (pg::startup-load-settings native overrides) native overrides))
        (write-startup-config configuration "")
        (reload-component-startup-settings)
        (let ((entry (gethash "port" pg::*startup-server-settings*)))
          (ok (= 5433 (getf entry :value)))
          (ok (eq :file (getf entry :source)))
          (ok (getf entry :pending-restart)))
        (write-startup-config configuration (format nil "port=5433~%"))
        (reload-component-startup-settings)
        (ok (not (getf (gethash "port" pg::*startup-server-settings*) :pending-restart))))))

(deftest startup-arguments-consume-values-and-reject-unknown-input
    (multiple-value-bind (native overrides)
        (pg::startup-cli-inputs '("-D" "--directory-is-a-value" "-p5455" "-cport=5456"))
      (ok (equal "--directory-is-a-value" (gethash "pgdata" native)))
      (ok (equal "5456" (gethash "port" overrides))))
  (dolist (args '(("--typo=1") ("--bad" "value") ("unexpected") ("-p") ("-c" "port")))
    (ok (intake-fails-p (lambda () (pg::startup-cli-inputs args)))))
  (multiple-value-bind (native overrides)
      (pg::startup-cli-inputs '("-c" "config_file=first" "--config-file=second"))
    (declare (ignore overrides))
    (ok (equal "second" (gethash "config_file" native)))))

(deftest startup-config-output-distinguishes-settings-from-the-legacy-control-port
    (dolist (args '(("-C" "port") ("-Cport")))
      (multiple-value-bind (native overrides) (pg::startup-cli-inputs args)
        (declare (ignore overrides))
        (ok (equal "port" (gethash "config-output" native)))
        (ok (null (gethash "control-port" native)))))
  (multiple-value-bind (native overrides) (pg::startup-cli-inputs '("-C" "6433"))
    (declare (ignore overrides))
    (ok (equal "6433" (gethash "control-port" native)))
    (ok (null (gethash "config-output" native))))
  (dolist (args '(("-C" "port" "-C" "6433") ("-Cport" "-C6433")))
    (multiple-value-bind (native overrides) (pg::startup-cli-inputs args)
      (declare (ignore overrides))
      (ok (equal "6433" (gethash "control-port" native)))
      (ok (null (gethash "config-output" native)))))
  (dolist (args '(("-C" "6433" "-C" "port") ("-C6433" "-Cport")))
    (multiple-value-bind (native overrides) (pg::startup-cli-inputs args)
      (declare (ignore overrides))
      (ok (equal "port" (gethash "config-output" native)))
      (ok (null (gethash "control-port" native)))))
  (multiple-value-bind (native overrides) (pg::startup-cli-inputs '("--control-port" "6434"))
    (declare (ignore overrides))
    (ok (equal "6434" (gethash "control-port" native)))))

(deftest startup-config-output-uses-file-auto-and-command-line-precedence
    (with-physical-store-directory (root)
      (let* ((configuration (merge-pathnames "postgresql.conf" root))
             (auto (merge-pathnames "postgresql.auto.conf" root))
             (pg::*startup-installed-configuration* nil)
             (pg::*startup-server-settings* :unchanged)
             (pg::*pgdata* :unchanged)
             (args (list "-D" (namestring root))))
        (write-startup-config configuration (format nil "port=5540~%checkpoint_timeout='90s'~%"))
        (write-startup-config auto (format nil "port=5541~%"))
        (ok (equal "5541" (pg::startup-configuration-output (append args '("-C" "port")))))
        (ok (equal "5542" (pg::startup-configuration-output
                           (append args '("-c" "port=5542" "-C" "PORT")))))
        (ok (equal "90" (pg::startup-configuration-output
                         (append args '("-C" "checkpoint_timeout")))))
        (ok (equal "" (pg::startup-configuration-output (append args '("-C" "restore_command")))))
        (ok (equal (string-right-trim "/" (namestring root))
                   (pg::startup-configuration-output (append args '("-C" "data_directory")))))
        (ok (intake-fails-p
             (lambda () (pg::startup-configuration-output (append args '("-C" "unknown_setting"))))))
        (ok (eq :unchanged pg::*startup-server-settings*))
        (ok (eq :unchanged pg::*pgdata*))
        (ok (null (pg::startup-configuration-output (append args '("--control-port" "6433")))))
        (ok (not (probe-file (merge-pathnames "postmaster.pid" root)))))))

(deftest startup-archive-admits-primary-and-standby-modes
    (with-physical-store-directory (root)
      (let* ((configuration (merge-pathnames "postgresql.conf" root))
             (args (list "-D" (namestring root))))
        (write-startup-config configuration "archive_command='cp %p %f'")
        (ok (equal "off" (pg::startup-configuration-output (append args '("-C" "archive_mode")))))
        (ok (equal "(disabled)" (pg::startup-configuration-output
                                 (append args '("-C" "archive_command")))))
        (write-startup-config configuration (format nil "archive_mode=yes~%archive_command='cp %p %f'~%"))
        (ok (equal "on" (pg::startup-configuration-output (append args '("-C" "archive_mode")))))
        (ok (equal "cp %p %f" (pg::startup-configuration-output
                               (append args '("-C" "archive_command")))))
        (ok (equal "always" (pg::startup-configuration-output
                             (append args '("-c" "archive_mode=always" "-C" "archive_mode")))))
        (multiple-value-bind (native overrides) (pg::startup-cli-inputs args)
          (ok (equal "on" (pg::startup-setting-value
                           (pg::startup-load-settings native overrides) "archive_mode"))))
        (multiple-value-bind (native overrides)
            (pg::startup-cli-inputs (append args '("-c" "archive_mode=always")))
          (ok (equal "always" (pg::startup-setting-value
                               (pg::startup-load-settings native overrides) "archive_mode")))))))

(deftest startup-config-output-does-not-create-a-missing-data-directory
    (with-physical-store-directory (root)
      (let* ((missing (merge-pathnames "absent/" root))
             (args (list "-D" (namestring missing) "-C" "port")))
        (ok (intake-fails-p (lambda () (pg::startup-configuration-output args))))
        (ok (not (probe-file missing))))))

(deftest startup-describe-config-matches-c-reset-fields-without-installation
    (let* ((pg::*startup-installed-configuration* nil)
           (pg::*startup-server-settings* :unchanged)
           (pg::*pgdata* :unchanged)
           (rows (pg::startup-description-rows)))
      (ok (= (length rows) (length pg::*startup-setting-specs*)))
      (ok (= (length rows) (length (remove-duplicates rows :key #'first :test #'string=))))
      (ok (every (lambda (row) (and (= 9 (length row)) (every #'stringp row))) rows))
      (ok (equal (subseq (assoc "max_connections" rows :test #'string=) 3 7)
                 '("INTEGER" "0" "1" "262143")))
      (ok (equal (subseq (assoc "hot_standby" rows :test #'string=) 3 7)
                 '("BOOLEAN" "FALSE" "" "")))
      (ok (equal (subseq (assoc "wal_level" rows :test #'string=) 3 7)
                 '("ENUM" "replica" "" "")))
      (ok (equal (subseq (assoc "hba_file" rows :test #'string=) 3 7)
                 '("STRING" "" "" "")))
      (ok (every (lambda (row)
                   (notany (lambda (field)
                             (or (find #\Tab field) (find #\Newline field)))
                           row))
                 rows))
      (let* ((text (with-output-to-string (stream) (pg::startup-print-description stream)))
             (lines (uiop:split-string (string-right-trim '(#\Newline) text)
                                       :separator '(#\Newline))))
        (ok (= (length lines) (length rows)))
        (ok (every (lambda (line) (= 8 (count #\Tab line))) lines)))
      (ok (eq :unchanged pg::*startup-server-settings*))
      (ok (eq :unchanged pg::*pgdata*))))

(cl-spec:defproperty signed-binary-prefix-preserves-int32-values
    ((number (range integer -2147483648 2147483647)))
  (:about pg::startup-numeric-prefix)
  (:trials (:normal 200))
  (multiple-value-bind (parsed unit)
      (pg::startup-numeric-prefix (format nil "~:[0b~;-0b~]~b" (minusp number) (abs number)))
    (and (= parsed number) (string= unit ""))))

(deftest generated-signed-binary-prefix-roundtrip
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'signed-binary-prefix-preserves-int32-values :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest signed-integer-gucs-accept-c23-binary-prefixes
    (dolist (case '(("max_connections" "0b1100100" 100)
                    ("max_connections" "0b10000000" 128)
                    ("max_connections" "+0B1010" 10)
                    ("max_slot_wal_keep_size" "-0b1" -1)
                    ("checkpoint_timeout" "0b11110s" 30)
                    ("max_wal_size" "0b10GB" 2048)))
      (destructuring-bind (name text expected) case
        (ok (= expected (pg::startup-normalize-setting name text)))))
  (dolist (text (list "0b" "0b2" "0b10e1" "0b10.5"
                      (concatenate 'string "0b" (make-string 80 :initial-element #\1))))
    (ok (intake-fails-p
         (lambda () (pg::startup-normalize-setting "max_connections" text))))))

(deftest startup-integer-conversion-matches-pinned-c-rounding
    (dolist (case '(("port" "0x1538" 5432) ("port" "012470" 5432)
                    ("port" "5432.5" 5432) ("port" "5433.5" 5434)
                    ("port" "1e3" 1000) ("checkpoint_timeout" "30.5001s" 30)
                    ("checkpoint_timeout" "1.5min" 90)
                    ("max_wal_size" "1.4998MB" 2) ("max_wal_size" "1.1GB" 1126)
                    ("max_slot_wal_keep_size" "-1" -1)))
      (destructuring-bind (name text expected) case
        (ok (= expected (pg::startup-normalize-setting name text)))))
  (dolist (case '(("port" "08") ("port" "65536") ("checkpoint_timeout" "29s")
                  ("max_wal_size" "1MB") ("max_wal_size" "1gb") ("port" "NaN")))
    (destructuring-bind (name text) case
      (ok (intake-fails-p (lambda () (pg::startup-normalize-setting name text)))))))

(deftest cluster-name-clips-startup-bytes-before-escaping-nonprintable-bytes
    (dolist (case (list (list "" "") (list "research" "research")
                        (list (make-string 70 :initial-element #\a)
                              (make-string 63 :initial-element #\a))
                        (list (concatenate 'string (make-string 62 :initial-element #\a) "é")
                              (concatenate 'string (make-string 62 :initial-element #\a) "\\xc3"))
                        (list (concatenate 'string (make-string 61 :initial-element #\a) "é")
                              (concatenate 'string (make-string 61 :initial-element #\a) "\\xc3\\xa9"))
                        (list (string #\Newline) "\\x0a")))
      (destructuring-bind (input expected) case
        (ok (equal expected (pg::startup-normalize-setting "cluster_name" input)))))
  (ok (eq :postmaster (pg::startup-setting-descriptor-context (pg::find-startup-setting "cluster_name")))) )

(cl-spec:defproperty cluster-name-preserves-printable-ascii-within-name-bound
    ((size (range integer 0 100)) (byte (range integer 32 126)))
  (:about pg::startup-normalize-setting)
  (:trials (:normal 200))
  (let ((input (make-string size :initial-element (code-char byte))))
    (equal (subseq input 0 (min size 63))
           (pg::startup-normalize-setting "cluster_name" input))))

(deftest generated-cluster-name-ascii-normalization
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'cluster-name-preserves-printable-ascii-within-name-bound
                                       :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest startup-config-literals-and-escapes-do-not-use-the-lisp-reader
    (multiple-value-bind (name value)
        (pg::startup-config-line "listen_addresses = '\\06127.0.0.1' # comment")
      (ok (equal "listen_addresses" name))
      (ok (equal "127.0.0.1" (pg::startup-input-text value))))
  (multiple-value-bind (name value)
      (pg::startup-config-line "data_directory 'a''b\\\\c#literal'")
    (declare (ignore name))
    (ok (equal "a'b\\c#literal" (pg::startup-input-text value))))
  (multiple-value-bind (name value)
      (pg::startup-config-line "data_directory = '#.(error \"not Lisp\")'")
    (declare (ignore name))
    (ok (equal "#.(error \"not Lisp\")" (pg::startup-input-text value))))
  (dolist (line '("port =" "port = 1 2" "port = 'unterminated"
                  "listen_addresses = *" "listen_addresses = 127.0.0.1"))
    (ok (intake-fails-p (lambda () (pg::startup-config-line line))))))

(deftest startup-config-octal-escapes-preserve-utf8-octets
    (multiple-value-bind (name value)
        (pg::startup-config-line "cluster_name='\\303\\251'")
      (ok (equal "cluster_name" name))
      (ok (equal "é" (pg::startup-input-text value))))
  (with-physical-store-directory (root)
    (let ((configuration (merge-pathnames "postgresql.conf" root))
          (table (make-hash-table :test #'equal)))
      (write-startup-config configuration "cluster_name='\\303\\251'")
      (pg::startup-read-config configuration table)
      (ok (equal "\\xc3\\xa9" (pg::startup-setting-value table "cluster_name"))))))

(deftest startup-config-octal-consumption-wraps-bytes-and-uses-c-string-nul-boundary
    (multiple-value-bind (name value) (pg::startup-config-line "cluster_name='\\7779'")
      (declare (ignore name))
      (ok (typep value '(vector (unsigned-byte 8))))
      (ok (equalp #(255 57) value))
      (ok (equal "\\xff9" (pg::startup-normalize-setting "cluster_name" value))))
  (multiple-value-bind (name value) (pg::startup-config-line "cluster_name='\\000'")
    (declare (ignore name))
    (ok (zerop (length value)))
    (ok (equal "" (pg::startup-normalize-setting "cluster_name" value)))))

(deftest startup-config-unicode-includes-resolve-literal-and-octal-bytes
    (with-physical-store-directory (root)
      (let ((path (merge-pathnames "postgresql.conf" root)))
        (write-startup-config (merge-pathnames "é.conf" root) "cluster_name='included'")
        (dolist (line '("include='é.conf'" "include='\\303\\251.conf'"))
          (write-startup-config path line)
          (let ((table (make-hash-table :test #'equal)))
            (pg::startup-read-config path table)
            (ok (equal "included" (pg::startup-setting-value table "cluster_name")))))
        (write-startup-config path "include='\\377'")
        (ok (intake-fails-p
             (lambda () (pg::startup-read-config path (make-hash-table :test #'equal))))))))

(deftest startup-includes-auto-conf-and-cli-have-ordered-precedence
    (with-physical-store-directory (root)
      (let* ((configuration (merge-pathnames "postgresql.conf" root))
             (included (merge-pathnames "extra" root))
             (directory (merge-pathnames "conf.d/" root))
             (data (merge-pathnames "data/" root)))
        (ensure-directories-exist (merge-pathnames "placeholder" data))
        (write-startup-config included (format nil "port = 5455~%"))
        (write-startup-config (merge-pathnames "10.conf" directory) (format nil "port = 5456~%"))
        (write-startup-config (merge-pathnames "20.conf" directory) (format nil "port = 5457~%"))
        (write-startup-config (merge-pathnames ".hidden.conf" directory) "not_valid")
        (write-startup-config (merge-pathnames "ignored.txt" directory) "not_valid")
        (write-startup-config configuration
                              (format nil "port=5454~%include='extra'~%include_dir='conf.d'~%data_directory='~a'~%port=5458~%"
                                      (namestring data)))
        (write-startup-config (merge-pathnames "postgresql.auto.conf" data) (format nil "port=5459~%"))
        (multiple-value-bind (native overrides)
            (pg::startup-cli-inputs (list "-D" (namestring root) "--port=5460"))
          (let ((settings (pg::startup-load-settings native overrides)))
            (ok (= 5460 (pg::startup-setting-value settings "port")))
            (ok (eq :command-line (getf (gethash "port" settings) :source))))
          (remhash "port" overrides)
          (let ((settings (pg::startup-load-settings native overrides)))
            (ok (= 5459 (pg::startup-setting-value settings "port")))
            (ok (equal (namestring (merge-pathnames "postgresql.auto.conf" data))
                       (getf (gethash "port" settings) :sourcefile))))))))

(deftest startup-file-values-validate-only-the-last-assignment
    (with-physical-store-directory (root)
      (let* ((primary (merge-pathnames "postgresql.conf" root))
             (included (merge-pathnames "conf.d/10.conf" root))
             (winner (merge-pathnames "conf.d/20.conf" root))
             (data (merge-pathnames "cluster/" root))
             (auto (merge-pathnames "postgresql.auto.conf" data)))
        (multiple-value-bind (native overrides)
            (pg::startup-cli-inputs (list "-D" (namestring root)))
          (flet ((settings () (pg::startup-load-settings native overrides)))
            (write-startup-config primary
                                  (format nil "checkpoint_timeout=invalid~%include_dir='conf.d'~%DATA_DIRECTORY=''~%Data_Directory='~a'~%" data))
            (write-startup-config included "CHECKPOINT_TIMEOUT=invalid")
            (write-startup-config winner (format nil "# last include~%Checkpoint_Timeout=120s~%"))
            (ensure-directories-exist auto)
            (let ((entry (gethash "checkpoint_timeout" (settings))))
              (ok (= 120 (getf entry :value)))
              (ok (equal (namestring winner) (getf entry :sourcefile)))
              (ok (= 2 (getf entry :sourceline))))
            (write-startup-config winner (format nil "checkpoint_timeout=120s~%CHECKPOINT_TIMEOUT=bad~%"))
            (setf (gethash "checkpoint_timeout" overrides) "90s")
            (ok (handler-case (progn (settings) nil)
                  (error (condition)
                    (search (format nil "~a:2:" winner) (princ-to-string condition)))))
            (write-startup-config auto "checkpoint_timeout=61s")
            (ok (= 90 (pg::startup-setting-value (settings) "checkpoint_timeout")))
            (remhash "checkpoint_timeout" overrides)
            (let ((entry (gethash "checkpoint_timeout" (settings))))
              (ok (= 61 (getf entry :value)))
              (ok (equal (namestring auto) (getf entry :sourcefile))))
            (dolist (invalid '("checkpoint_timeout='unterminated" "unsupported_future_setting=1"
                               "include='missing'"))
              (write-startup-config included invalid)
              (ok (intake-fails-p #'settings))))))))

(deftest startup-config-symlink-includes-stay-relative-to-the-config-name
    (with-physical-store-directory (root)
      (let* ((configuration (merge-pathnames "postgresql.conf" root))
             (real (merge-pathnames "shared/actual.conf" root))
             (table (make-hash-table :test #'equal)))
        (write-startup-config real (format nil "include='extra'~%"))
        (write-startup-config (merge-pathnames "extra" root) (format nil "port=5455~%"))
        (write-startup-config (merge-pathnames "shared/extra" root) (format nil "port=9999~%"))
        (sb-posix:symlink (namestring real) (namestring configuration))
        (pg::startup-read-config configuration table)
        (ok (= 5455 (pg::startup-setting-value table "port"))))))

(deftest startup-config-fails-closed-on-missing-unsupported-or-cyclic-input
    (with-physical-store-directory (root)
      (let ((configuration (merge-pathnames "postgresql.conf" root))
            (table (make-hash-table :test #'equal)))
        (ok (intake-fails-p (lambda () (pg::startup-read-config configuration table))))
        (write-startup-config configuration (format nil "include='postgresql.conf'~%"))
        (ok (intake-fails-p (lambda () (pg::startup-read-config configuration table))))
        (write-startup-config configuration (format nil "unsupported_future_setting='must-not-be-ignored'~%"))
        (ok (intake-fails-p (lambda () (pg::startup-read-config configuration table))))
        (write-startup-config configuration (format nil "include_if_exists='missing'~%port=5455~%"))
        (pg::startup-read-config configuration table)
        (ok (= 5455 (pg::startup-setting-value table "port"))))))

(deftest startup-reload-keeps-postmaster-settings-and-applies-valid-sighup-values
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (configuration (merge-pathnames "postgresql.conf" root))
             (pg::*startup-installed-configuration* nil)
             (pg::*startup-server-settings* nil)
             (pg::*startup-native-inputs* nil) (pg::*startup-command-overrides* nil)
             (pg::*physical-restartpoint-timeout* 300)
             (pg::*physical-restartpoint-wal-bytes* 1073741824)
             (pg::*max-slot-wal-keep-bytes* 1073741824)
             (pg::*wal-slot-retention-policy* nil)
             (pg::*max-replication-slots* 10))
        (write-startup-config configuration (format nil "port=5454~%cluster_name='original cluster'~%checkpoint_timeout='30s'~%"))
        (multiple-value-bind (native overrides) (pg::startup-cli-inputs (list "-D" (namestring root)))
          (install-component-startup-settings (pg::startup-load-settings native overrides) native overrides))
        (write-startup-config configuration (format nil "port=5455~%cluster_name='replacement cluster'~%checkpoint_timeout='90s'~%"))
        (reload-component-startup-settings)
        (ok (= 5454 (pg::startup-setting-value pg::*startup-server-settings* "port")))
        (ok (getf (gethash "port" pg::*startup-server-settings*) :pending-restart))
        (ok (= 90 pg::*physical-restartpoint-timeout*))
        (ok (equal "original cluster" (pg::startup-setting-show-value "cluster_name")))
        (ok (equal "replacement cluster"
                   (pg::startup-configuration-output
                    (list "-D" (namestring root) "-C" "cluster_name"))))
        (let ((row (pg::startup-settings-row
                    "cluster_name" (gethash "cluster_name" pg::*startup-server-settings*))))
          (ok (equal "original cluster" (aref row 1)))
          (ok (equal "postmaster" (aref row 3)))
          (ok (aref row 9)))
        (let ((installed pg::*startup-server-settings*))
          (write-startup-config configuration
                                (format nil "checkpoint_timeout='120s'~%data_directory='\\377'~%"))
          (ok (intake-fails-p (lambda () (reload-component-startup-settings))))
          (ok (eq installed pg::*startup-server-settings*))
          (ok (= 90 pg::*physical-restartpoint-timeout*)))
        (write-startup-config configuration (format nil "checkpoint_timeout='120s'~%unknown_parameter=1~%"))
        (ok (intake-fails-p (lambda () (reload-component-startup-settings))))
        (ok (= 90 pg::*physical-restartpoint-timeout*))
        (ok (= 5454 (pg::startup-setting-value pg::*startup-server-settings* "port"))))))

(deftest wal-keep-reload-installs-only-valid-settings-and-exposes-provenance
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (configuration (merge-pathnames "postgresql.conf" root))
             (pg::*startup-installed-configuration* nil)
             (pg::*startup-server-settings* nil)
             (pg::*startup-native-inputs* nil) (pg::*startup-command-overrides* nil)
             (pg::*wal-keep-size-mb* 0)
             (pg::*physical-restartpoint-timeout* 300)
             (pg::*physical-restartpoint-wal-bytes* 1073741824)
             (pg::*max-slot-wal-keep-bytes* 1073741824)
             (pg::*wal-slot-retention-policy* nil)
             (pg::*max-replication-slots* 10)
             (pg::*max-connections* 100) (pg::*max-wal-senders* 10))
        (write-startup-config configuration (format nil "wal_keep_size='1GB'~%"))
        (multiple-value-bind (native overrides) (pg::startup-cli-inputs (list "-D" (namestring root)))
          (install-component-startup-settings (pg::startup-load-settings native overrides) native overrides))
        (ok (= 1024 pg::*wal-keep-size-mb*))
        (ok (equal "1GB" (pg::startup-setting-show-value "wal_keep_size")))
        (ok (equal "1024" (pg::startup-configuration-output
                           (list "-D" (namestring root) "-C" "wal_keep_size"))))
        (write-startup-config configuration (format nil "wal_keep_size='17MB'~%"))
        (reload-component-startup-settings)
        (ok (= 17 pg::*wal-keep-size-mb*))
        (let* ((entry (gethash "wal_keep_size" pg::*startup-server-settings*))
               (row (pg::startup-settings-row "wal_keep_size" entry)))
          (ok (equal "17" (aref row 1)))
          (ok (equal "MB" (aref row 2)))
          (ok (equal "sighup" (aref row 3)))
          (ok (equal "integer" (aref row 4)))
          (ok (not (getf entry :pending-restart))))
        (ok (intake-fails-p (lambda () (pg::startup-check-session-setting "wal_keep_size"))))
        (write-startup-config configuration (format nil "wal_keep_size=-1~%"))
        (ok (intake-fails-p (lambda () (reload-component-startup-settings))))
        (ok (= 17 pg::*wal-keep-size-mb*))
        (write-startup-config configuration "")
        (reload-component-startup-settings)
        (ok (= 0 pg::*wal-keep-size-mb*)))))
