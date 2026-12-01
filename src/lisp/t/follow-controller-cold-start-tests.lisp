;;;; follow-controller-cold-start-tests.lisp -- Cold controller reconciliation and timeline policy.

(in-package #:pg-physical-tests)

(deftest follow-controller-bound-start-selects-the-receive-child
    (call-with-follow-pending-proof
     (lambda (root store candidate base config)
       (declare (ignore root candidate))
       (let* ((active (pg::physical-follow-reconcile-pending-store store base config))
              (pg::*physical-recovery-state* base) (pg::*physical-receive-store* store)
              (runtime (pg::make-physical-follow-runtime
                        :host (second active) :port (third active) :pin (fourth active) :config active))
              (command (pg::parse-replication-command
                        (pg::physical-follow-start-query runtime (pg::physical-store-flushed-lsn store)))))
         (ok (equal "follow" (pg::physical-stream-mode command)))
         (ok (= 2 (pg::physical-stream-u64 (pg::physical-stream-option command "timeline"))))
         (ok (= 64 (pg::parse-replication-lsn (pg::physical-stream-option command "base_lsn"))))))))

(defun follow-controller-test-check-startup (phase root)
  (let ((pg::*wal-ready* nil) (pg::*physical-receive-store* nil)
                              (pg::*physical-recovery-state* nil) (pg::*physical-follow-runtime* nil)
                              (pg::*physical-restartpoint-worker* nil))
    (pg::physical-recovery-prepare)
    (let ((saved (pg::physical-follow-read-config))
          (control (pg::physical-recovery-read-control root)))
      (ok (eq (getf (fifth saved) :phase) :active))
      (ok (null (getf (sixth saved) :preparing)))
      (ok (= (length (getf (sixth saved) :cleanup)) (if (eq phase :preparing) 2 1)))
      (ok (eql (getf control :applied) 216))
      (ok (eql (getf control :next-xid) 50))
      (ok (eql (getf control :history-target) 2))
      (ok (equal (getf pg::*physical-recovery-state* :follow-startup-config) saved))
      (ok (pg::physical-follow-check-startup-admission pg::*physical-recovery-state*))
      (ok (null pg::*wal-ready*))
      (ok (null pg::*physical-receive-store*))
      (values saved control))))

(defun follow-controller-test-cold-phase (phase root store)
  (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
  (let* ((base (pg::physical-recovery-verify-base-state))
         (entry (follow-controller-test-entry "already_retiring"))
         (config (pg::physical-follow-with-controller
                  (follow-pending-proof-config-for-store store base)
                  (follow-controller-test-state :queue (list entry)))))
    (pg::physical-follow-save-config config)
    (unless (eq phase :pending)
      (setf config (call-with-promotion-exclusion
                    (lambda () (pg::physical-follow-reconcile-pending-store store base config)))))
    (when (eq phase :preparing)
      (let ((state (pg::physical-follow-controller-state config)))
        (setf (getf state :preparing) (follow-controller-test-entry "abandoned_preparation")
              config (pg::physical-follow-with-controller config state))
        (pg::physical-follow-save-config config)))
    (pg::physical-store-close store)
    (sb-posix:rename (namestring (pg::physical-store-directory store))
                     (namestring (pg::physical-recovery-spool-directory)))
    (call-with-current-promotion-owner
     (lambda () (follow-controller-test-check-startup phase root)))
    (values)))

(deftest follow-controller-cold-start-reconciles-and-validates-before-dirty-publication
    (dolist (phase '(:pending :active :preparing))
      (call-with-promotion-fixture
       (lambda (root store) (follow-controller-test-cold-phase phase root store))
       :system-id 42)))

(deftest follow-unattached-cold-start-preserves-base-and-abandons-preparation
    (dolist (preparing '(nil t))
      (call-with-promotion-fixture
       (lambda (root store)
         (declare (ignore root))
         (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
         (let* ((base (pg::physical-recovery-verify-base-state))
                (config (pg::physical-follow-unattached-config-for-base base))
                (entry nil))
           (pg::physical-follow-save-config config)
           (when preparing
             (let* ((operation (pg::make-physical-follow-operation
                                :host "127.0.0.1" :port 5433 :prefix "cold"))
                    (pg::*physical-follow-operation* operation)
                    (pg::*physical-follow-controller-blocked-p* nil)
                    (pg::*physical-follow-controller-stopping-p* nil))
               (pg::physical-follow-operation-initial-config operation)
               (setf entry
                     (pg::physical-follow-operation-intent
                      operation (list :source 1 :parent 1 :history-text ""
                                      :history (pg::timeline-parse-history 1 ""))))))
           (pg::physical-store-close store)
           (sb-posix:rename (namestring (pg::physical-store-directory store))
                            (namestring (pg::physical-recovery-spool-directory)))
           (call-with-current-promotion-owner
            (lambda ()
              (let ((pg::*wal-ready* nil)
                    (pg::*physical-receive-store* nil)
                    (pg::*physical-recovery-state* nil)
                    (pg::*physical-follow-runtime* nil)
                    (pg::*physical-restartpoint-worker* nil))
                (pg::physical-recovery-prepare)
                (let* ((saved (pg::physical-follow-read-config))
                       (state (sixth saved)))
                  (ok (pg::physical-follow-unattached-p saved))
                  (ok (null (getf state :preparing)))
                  (ok (equal (if entry (list entry) nil) (getf state :cleanup)))
                  (ok (equal (getf (sixth config) :unowned-bootstrap)
                             (getf state :unowned-bootstrap)))
                  (ok (equal saved (getf pg::*physical-recovery-state* :follow-startup-config)))
                  (ok (pg::physical-follow-check-startup-admission pg::*physical-recovery-state*))
                  (ok (null pg::*physical-follow-runtime*))
                  (ok (null pg::*physical-receive-store*))))))))
       :system-id 42)))

(deftest standard-recovery-signal-policy-is-latched-only-after-base-verification
    (dolist (mode '(nil :standby :both :archive))
      (call-with-promotion-fixture
       (lambda (root store)
         (declare (ignore root))
         (ok (= 42 (pg::physical-store-system-id store)))
         (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
         (when (member mode '(:standby :both))
           (pg::wal-atomic-write-bytes (merge-pathnames "standby.signal" pg::*pgdata*)
                                       (empty-octets)))
         (when (member mode '(:archive :both))
           (pg::wal-atomic-write-bytes (merge-pathnames "recovery.signal" pg::*pgdata*)
                                       (empty-octets)))
         (pg::physical-store-close store)
         (sb-posix:rename (namestring (pg::physical-store-directory store))
                          (namestring (pg::physical-recovery-spool-directory)))
         (call-with-current-promotion-owner
          (lambda ()
            (let ((pg::*wal-ready* nil)
                  (pg::*physical-receive-store* nil)
                  (pg::*physical-recovery-state* nil)
                  (pg::*physical-follow-runtime* nil)
                  (pg::*physical-restartpoint-worker* nil))
              (if (eq mode :archive)
                  (progn
                    (ok (intake-fails-p #'pg::physical-bootstrap-check-startup))
                    (ok (null pg::*physical-recovery-state*)))
                  (progn
                    (pg::physical-bootstrap-check-startup)
                    (ok (eql 2 (getf pg::*physical-recovery-state* :phase)))
                    (ok (eql (not (null mode))
                             (getf pg::*physical-recovery-state* :standard-follow-managed-p)))
                    (ok (null pg::*physical-follow-runtime*))))))))
       :system-id 42)))

(deftest cold-current-timeline-policy-is-latched-before-cached-child-redo
    (call-with-promotion-fixture
     (lambda (root store)
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (pg::wal-atomic-write-bytes (merge-pathnames "PG_VERSION" root)
                                   (pg::string->bytes (format nil "20~%")))
       (let* ((base (pg::physical-recovery-verify-base-state))
              (pending (pg::physical-follow-with-controller
                        (follow-pending-proof-config-for-store store base)
                        (follow-controller-test-state :enabled nil)))
              (fork (pg::physical-store-flushed-lsn store))
              (eor (coerce (getf (getf (fifth pending) :anchor) :eor-octets)
                           '(vector (unsigned-byte 8)))))
         (pg::physical-follow-save-config pending)
         (call-with-promotion-exclusion
          (lambda () (pg::physical-follow-reconcile-pending-store store base pending)))
         (pg::physical-store-input store fork eor)
         (pg::physical-store-flush store)
         (let ((flush (pg::physical-store-flushed-lsn store)))
           (pg::physical-store-close store)
           (sb-posix:rename (namestring (pg::physical-store-directory store))
                            (namestring (pg::physical-recovery-spool-directory)))
           (call-with-current-promotion-owner
            (lambda ()
              (let ((pg::*wal-ready* nil) (pg::*physical-receive-store* nil)
                                          (pg::*physical-recovery-state* nil) (pg::*physical-follow-runtime* nil)
                                          (pg::*physical-restartpoint-worker* nil)
                                          (pg::*wal-checkpoint-snapshot* pg::*wal-checkpoint-snapshot*)
                                          (pg::*wal-poisoned* pg::*wal-poisoned*)
                                          (pg::*active-xids* pg::*active-xids*))
                (unwind-protect
                     (progn
                       (pg::physical-recovery-prepare :timeline-goal :current)
                       (let ((policy (getf pg::*physical-recovery-state* :timeline-policy)))
                         (ok (= 1 (getf policy :target) (getf policy :startup-anchor)))
                         (ok (equal (list fork 1) (getf policy :original-required))))
                       (pg::physical-recovery-open-storage)
                       (ok (= fork pg::*last-replay-lsn*))
                       (ok (= 1 (pg::physical-recovery-replay-timeline)))
                       (ok (= 2 (pg::physical-store-selected-timeline pg::*physical-receive-store*)))
                       (ok (= flush (pg::physical-store-flushed-lsn pg::*physical-receive-store*)))
                       (ok (= fork (getf (pg::physical-recovery-read-control root) :applied)))
                       (ok (not pg::*physical-recovery-failed-p*)))
                  (when pg::*clog-stream* (close pg::*clog-stream*) (setf pg::*clog-stream* nil))
                  (when pg::*physical-receive-store* (pg::physical-store-close pg::*physical-receive-store*)))))))))
     :applied 152 :system-id 42))

(deftest fixed-timeline-policy-allows-parent-promotion-with-uninitialized-cached-child
    (call-with-promotion-fixture
     (lambda (root store)
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (pg::wal-atomic-write-bytes (merge-pathnames "PG_VERSION" root)
                                   (pg::string->bytes (format nil "20~%")))
       (let* ((fork (pg::physical-store-flushed-lsn store))
              (eor (store-history-eor fork 2 1))
              (captured nil)
              (pg::*physical-promotion-stopping-p* nil)
              (pg::*wal-checkpoint-snapshot* pg::*wal-checkpoint-snapshot*)
              (pg::*wal-poisoned* pg::*wal-poisoned*)
              (pg::*active-xids* pg::*active-xids*))
         (pg::physical-store-select-history store 2 (store-history-text 1 fork) eor)
         (setf pg::*physical-recovery-state*
               (pg::physical-recovery-attach-selected-store pg::*physical-recovery-state* store))
         (pg::physical-store-input store fork eor)
         (let ((next (+ fork (length eor))))
           (pg::physical-store-input store next
                                     (pg::wal-encode-record pg::+wal-record-commit+ 3 next (pg::wal-encode-commit-timestamp 42))))
         (pg::physical-store-flush store)
         (pg::physical-recovery-publish-selected-history store)
         (pg::physical-recovery-save-progress fork pg::*next-xid*)
         (multiple-value-bind (metadata catalog prefix digest)
             (pg::physical-restartpoint-read pg::*physical-recovery-state*)
           (declare (ignore catalog prefix digest))
           (setf (getf pg::*physical-recovery-state* :timeline-policy)
                 (pg::physical-recovery-resolve-timeline-policy pg::*physical-recovery-state* store metadata :current)))
         (call-with-current-promotion-owner
          (lambda ()
            (pg::clog-init)
            (unwind-protect
                 (ok (eq :at-intent
                         (block reached
                           (let ((pg::*physical-promotion-test-hook*
                                   (lambda (point)
                                     (when (eq point :after-online-intent)
                                       (setf captured (copy-list pg::*physical-recovery-state*))
                                       (return-from reached :at-intent)))))
                             (pg::physical-recovery-promote)))))
              (when pg::*clog-stream* (close pg::*clog-stream*) (setf pg::*clog-stream* nil)))))
         (ok captured)
         (when captured
           (ok (= 1 (pg::physical-recovery-replay-timeline captured)))
           (ok (= 3 (getf captured :promotion-child)))
           (ok (= fork pg::*last-replay-lsn*)))
         (ok (= 3 (getf (pg::physical-recovery-read-control root) :phase)))
         (pg::physical-store-close store)
         (sb-posix:rename (namestring (pg::physical-store-directory store))
                          (namestring (pg::physical-recovery-spool-directory)))
         (call-with-current-promotion-owner
          (lambda ()
            (let ((pg::*wal-ready* nil) (pg::*physical-recovery-state* nil)
                                        (pg::*physical-receive-store* nil))
              (multiple-value-bind (state metadata prefix generation) (pg::physical-promotion-read-pending-state)
                (ok (null (getf state :timeline-policy)))
                (let ((reopened (pg::physical-promotion-open-pending-store state)))
                  (unwind-protect
                       (ok (eq :validated
                               (call-with-promotion-exclusion
                                (lambda ()
                                  (pg::physical-promotion-validate-cold-state state metadata prefix generation reopened)
                                  (pg::physical-promotion-restore-cold-state state reopened)
                                  (ok (= fork pg::*last-replay-lsn*))
                                  (ok (= 1 (pg::physical-recovery-replay-timeline)))
                                  (ok (= 0 (pg::clog-get 3)))
                                  :validated))))
                    (when pg::*clog-stream* (close pg::*clog-stream*) (setf pg::*clog-stream* nil))
                    (pg::physical-store-close reopened)))))))))
     :applied 152
     :system-id (pg::physical-store-update-digest #xCBF29CE484222325 (pg::string->bytes "history-source"))))

(deftest pending-timeline-policy-still-rejects-later-same-parent-terminal
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root))
       (pg::clog-init)
       (unwind-protect
            (call-with-current-promotion-owner
             (lambda ()
               (call-with-promotion-exclusion
                (lambda ()
                  (let ((pending (pg::physical-promotion-publish-intent)))
                    (pg::physical-store-input store 152 (sample-physical-record 152))
                    (pg::physical-store-input store 184
                                              (pg::wal-encode-record pg::+wal-record-maintenance+ 0 184 (empty-octets)))
                    (pg::physical-store-flush store)
                    (multiple-value-bind (metadata catalog prefix generation) (pg::physical-restartpoint-read pending)
                      (declare (ignore catalog))
                      (let ((message
                              (handler-case
                                  (progn (pg::physical-promotion-check-progress pending metadata prefix generation 3) nil)
                                (error (condition) (princ-to-string condition)))))
                        (ok (and message (search "promotion must replay complete durable receive backlog" message))))))))))
         (when pg::*clog-stream* (close pg::*clog-stream*) (setf pg::*clog-stream* nil))))
     :applied 152
     :system-id (pg::physical-store-update-digest #xCBF29CE484222325 (pg::string->bytes "history-source"))))

(deftest managed-follow-startup-disables-saved-receipt-before-autostart
    (dolist (kind '(:unattached :bootstrap :bound))
      (call-with-promotion-fixture
       (lambda (root store)
         (declare (ignore root))
         (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
         (let* ((base (pg::physical-recovery-verify-base-state))
                (config
                  (case kind
                    (:bootstrap '(1 "127.0.0.1" 5432 "accepted_bootstrap"))
                    (:bound
                     (let ((pending (pg::physical-follow-with-controller
                                     (follow-pending-proof-config-for-store store base)
                                     (follow-controller-test-state))))
                       (pg::physical-follow-save-config pending)
                       (call-with-promotion-exclusion
                        (lambda () (pg::physical-follow-reconcile-pending-store store base pending)))))))
                (full (symbol-function 'pg::physical-follow-launch))
                (replay (symbol-function 'pg::physical-follow-launch-replay-only))
                (full-starts 0) (replay-starts 0))
           (when config (pg::physical-follow-save-config config))
           (setf (getf pg::*physical-recovery-state* :standard-follow-managed-p) t
                 (getf pg::*physical-recovery-state* :follow-startup-config) config)
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-follow-launch)
                        (lambda (saved) (declare (ignore saved)) (incf full-starts))
                        (symbol-function 'pg::physical-follow-launch-replay-only)
                        (lambda (saved)
                          (ok (not (pg::physical-follow-controller-enabled-p saved)))
                          (incf replay-starts)))
                  (call-with-current-promotion-owner #'pg::physical-follow-prepare-managed-startup)
                  (let ((saved (pg::physical-follow-read-config)))
                    (ok (not (pg::physical-follow-controller-enabled-p saved)))
                    (if config
                        (ok (equal (subseq config 0 (min 5 (length config)))
                                   (subseq saved 0 (min 5 (length config)))))
                        (ok (pg::physical-follow-unattached-p saved)))
                    (ok (equal saved (getf pg::*physical-recovery-state* :follow-startup-config))))
                  (ok (zerop (+ full-starts replay-starts)))
                  (pg::physical-follow-autostart)
                  (ok (zerop full-starts))
                  (ok (= 1 replay-starts)))
             (setf (symbol-function 'pg::physical-follow-launch) full
                   (symbol-function 'pg::physical-follow-launch-replay-only) replay))))
       :system-id 42)))

(deftest follow-unattached-cold-start-rejects-required-progress-beyond-durable-spool
    (call-with-promotion-fixture
     (lambda (root store)
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((base (pg::physical-recovery-verify-base-state))
              (config (pg::physical-follow-unattached-config-for-base base)))
         (pg::physical-follow-save-config config)
         (pg::physical-recovery-write-control
          base 2 (+ 8 (pg::physical-store-flushed-lsn store)) pg::*next-xid*)
         (let ((before (lineage-test-bytes (pg::physical-recovery-control-path))))
           (pg::physical-store-close store)
           (sb-posix:rename (namestring (pg::physical-store-directory store))
                            (namestring (pg::physical-recovery-spool-directory)))
           (call-with-current-promotion-owner
            (lambda ()
              (let ((pg::*wal-ready* nil)
                    (pg::*physical-receive-store* nil)
                    (pg::*physical-recovery-state* nil)
                    (pg::*physical-follow-runtime* nil)
                    (pg::*physical-restartpoint-worker* nil))
                (ok (intake-fails-p #'pg::physical-recovery-prepare))
                (ok (null pg::*physical-recovery-state*))
                (ok (null pg::*physical-receive-store*))
                (ok (equalp before (lineage-test-bytes
                                    (pg::physical-recovery-control-path))))))))
         (ok (equal config (pg::physical-follow-read-config)))
         (ok (probe-file root))))
     :system-id 42))
