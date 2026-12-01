;;;; follow-controller-handoff-tests.lisp -- Follow handoff, publication, and superseded attempts.

(in-package #:pg-physical-tests)

(defun follow-controller-test-view (fork)
  (let ((text (store-history-text 1 fork)))
    (list :parent 1 :source 2 :child 2 :fork fork :history-text text
          :child-history text
          :history (pg::timeline-check-lineage (pg::timeline-parse-history 2 text)))))

(defun follow-controller-test-advance (store)
  (let ((cursor (pg::physical-store-flushed-lsn store)))
    (dolist (raw (list (pg::wal-encode-record pg::+wal-record-batch-start+ 0 cursor (empty-octets))
                       (pg::wal-encode-record pg::+wal-record-commit+ 70 (+ cursor 32)
                                              (pg::wal-encode-commit-timestamp 42))))
      (pg::physical-store-input store cursor raw)
      (incf cursor (length raw)))
    (pg::physical-store-flush store)
    (setf pg::*last-replay-lsn* cursor pg::*next-xid* 71 pg::*xid-batch-end* 71
          (getf pg::*physical-recovery-state* :required-applied) cursor
          (getf pg::*physical-recovery-state* :required-timeline) 1
          (getf pg::*physical-recovery-state* :observed-next-xid) 71
          (getf pg::*physical-recovery-state* :source-reservation)
          (list :version 1 :through cursor :bound 1002 :complete t)
          pg::*physical-recovery-state*
          (pg::physical-recovery-write-control pg::*physical-recovery-state* 2 cursor 71))
    cursor))

(defun follow-controller-test-publish-after-restartpoint (root store)
  (declare (ignore root))
  (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
  (let* ((fork (follow-controller-test-advance store))
         (view (follow-controller-test-view fork))
         (operation (pg::make-physical-follow-operation :host "127.0.0.1" :port 5433 :prefix "test"))
         (pg::*physical-follow-operation* operation)
         (pg::*physical-follow-controller-blocked-p* nil)
         (pg::*physical-follow-controller-stopping-p* nil))
    (pg::physical-follow-save-config '(1 "127.0.0.1" 5432 "old_bootstrap"))
    (pg::physical-follow-operation-initial-config operation)
    (multiple-value-bind (entry snapshot) (pg::physical-follow-operation-intent operation view)
      (let ((anchor (copy-list (getf entry :request))))
        (ok (= 152 (pg::physical-receive-control-floor (getf snapshot :before))))
        (call-with-promotion-exclusion
         (lambda () (pg::physical-store-compact store fork #'pg::physical-restartpoint-publish)))
        (setf (getf anchor :history-text) (getf view :history-text)
              (getf anchor :eor-octets) (coerce (store-history-eor fork 2 1) 'list))
        (let* ((active (pg::physical-follow-operation-publish operation view entry anchor))
               (binding (fifth active))
               (control (pg::physical-recovery-read-control pg::*pgdata*)))
          (ok (eq :active (getf binding :phase)))
          (ok (= fork (sixth (getf binding :before))))
          (ok (= fork (first (getf (getf binding :recovery) :restartpoint))))
          (ok (= fork (getf control :applied)))
          (ok (= 71 (getf control :next-xid)))
          (ok (= 1 (pg::physical-recovery-replay-timeline)))
          (ok (= 2 (pg::physical-store-selected-timeline store)))
          (ok (equal "old_bootstrap" (getf (first (getf (sixth active) :cleanup)) :pin)))
          (ok (equal active (pg::physical-follow-read-config))))))))

(deftest follow-controller-refreshes-restartpoint-witness-after-source-preparation
    (call-with-promotion-fixture #'follow-controller-test-publish-after-restartpoint
                                 :applied 152 :system-id 42))

(deftest same-timeline-controller-publishes-without-selecting-or-rewinding-history
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root))
       (ok (= 42 (pg::physical-store-system-id store)))
       (ok (= 152 pg::*last-replay-lsn*))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((view (list :source 1 :parent 1 :history-text ""
                          :history (pg::timeline-parse-history 1 "")))
              (operation (pg::make-physical-follow-operation
                          :host "127.0.0.1" :port 5433 :prefix "same"
                          :context (list :requested-slot "next_public")))
              (pg::*physical-follow-operation* operation)
              (pg::*physical-follow-controller-blocked-p* nil)
              (pg::*physical-follow-controller-stopping-p* nil)
              (before (pg::physical-store-control-tuple store)))
         (pg::physical-follow-save-config
          (pg::physical-follow-with-controller
           '(1 "127.0.0.1" 5432 "old_bootstrap")
           '(:version 1 :enabled t :preparing nil :cleanup nil :public-slot "old_public")))
         (pg::physical-follow-operation-initial-config operation)
         (multiple-value-bind (entry snapshot) (pg::physical-follow-operation-intent operation view)
           (declare (ignore snapshot))
           (ok (equal "old_public" (pg::physical-follow-config-public-slot (pg::physical-follow-read-config))))
           (let* ((anchor (append (copy-list (getf entry :request))
                                  (list :kind :same-timeline :history-text "")))
                  (active (pg::physical-follow-operation-publish operation view entry anchor))
                  (binding (fifth active)))
             (ok (equal "next_public" (pg::physical-follow-config-public-slot active)))
             (ok (equal before (getf binding :before)))
             (ok (equal before (getf binding :after)))
             (ok (equal before (pg::physical-store-control-tuple store)))
             (ok (null (pg::physical-store-selection store)))
             (ok (eq :active (getf binding :phase)))
             (ok (pg::physical-follow-check-active-state
                  store (pg::physical-recovery-verify-base-state) active))
             (follow-controller-test-advance store)
             (ok (pg::physical-follow-check-active-state
                  store (pg::physical-recovery-verify-base-state) active))))))
     :applied 152 :system-id 42))

(deftest follow-unattached-first-publication-preserves-unowned-backup
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root))
       (ok (= 42 (pg::physical-store-system-id store)))
       (ok (= 152 pg::*last-replay-lsn*))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((view (list :source 1 :parent 1 :history-text ""
                          :history (pg::timeline-parse-history 1 "")))
              (operation (pg::make-physical-follow-operation
                          :host "127.0.0.1" :port 5433 :prefix "same"))
              (pg::*physical-follow-operation* operation)
              (pg::*physical-follow-controller-blocked-p* nil)
              (pg::*physical-follow-controller-stopping-p* nil)
              (before (pg::physical-store-control-tuple store)))
         (pg::physical-follow-save-config
          (pg::physical-follow-unattached-config-for-base
           (pg::physical-recovery-verify-base-state)))
         (pg::physical-follow-operation-initial-config operation)
         (multiple-value-bind (entry snapshot) (pg::physical-follow-operation-intent operation view)
           (declare (ignore snapshot))
           (let* ((anchor (append (copy-list (getf entry :request))
                                  (list :kind :same-timeline :history-text "")))
                  (active (pg::physical-follow-operation-publish operation view entry anchor))
                  (binding (fifth active))
                  (state (sixth active)))
             (ok (null (getf state :mode)))
             (ok (null (getf state :cleanup)))
             (ok (equal (getf state :unowned-bootstrap)
                        (pg::physical-follow-unowned-bootstrap-from-base
                         (pg::physical-recovery-verify-base-state))))
             (ok (equal before (getf binding :before)))
             (ok (equal before (getf binding :after)))
             (ok (equal before (pg::physical-store-control-tuple store)))
             (ok (null (pg::physical-store-selection store)))
             (ok (eq :active (getf binding :phase)))
             (ok (pg::physical-follow-check-active-state
                  store (pg::physical-recovery-verify-base-state) active))
             (follow-controller-test-advance store)
             (ok (pg::physical-follow-check-active-state
                  store (pg::physical-recovery-verify-base-state) active))))))
     :applied 152 :system-id 42))

(deftest follow-controller-promotion-preserves-bootstrap-retirement-before-manifest-deletion
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root store))
       (pg::physical-follow-save-config '(1 "127.0.0.1" 5432 "original_bootstrap"))
       (let* ((config (pg::physical-follow-promotion-cleanup-config))
              (entry (first (getf (sixth config) :cleanup))))
         (ok (pg::physical-follow-cleanup-only-p config))
         (ok (eq :bootstrap (getf entry :kind)))
         (ok (= 42 (getf (getf entry :request) :system-id)))
         (ok (= 152 (getf (getf entry :request) :base)))
         (pg::physical-follow-save-config config)
         (delete-file (merge-pathnames "physical-backup.manifest" pg::*pgdata*))
         (ok (equal config (pg::physical-follow-promotion-cleanup-config)))))
     :system-id 42))

(deftest follow-unattached-promotion-preserves-unowned-backup-without-routing-cleanup
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root store))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((base (pg::physical-recovery-verify-base-state))
              (unattached (pg::physical-follow-unattached-config-for-base base)))
         (pg::physical-follow-save-config unattached)
         (let ((config (pg::physical-follow-promotion-cleanup-config)))
           (ok (pg::physical-follow-cleanup-only-p config))
           (ok (null (getf (sixth config) :cleanup)))
           (ok (equal (getf (sixth config) :unowned-bootstrap)
                      (getf (sixth unattached) :unowned-bootstrap)))
           (pg::physical-follow-save-config config)
           (delete-file (merge-pathnames "physical-backup.manifest" pg::*pgdata*))
           (ok (equal config (pg::physical-follow-promotion-cleanup-config))))))
     :system-id 42))

(deftest follow-never-attached-promotion-preserves-unowned-backup
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root store))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((base (pg::physical-recovery-verify-base-state))
              (expected (pg::physical-follow-unowned-bootstrap-from-base base))
              (config (pg::physical-follow-promotion-cleanup-config)))
         (ok config)
         (when config
           (ok (pg::physical-follow-cleanup-only-p config))
           (ok (null (getf (sixth config) :cleanup)))
           (ok (equal expected (getf (sixth config) :unowned-bootstrap)))
           (pg::physical-follow-save-config config)
           (delete-file (merge-pathnames "physical-backup.manifest" pg::*pgdata*))
           (ok (equal config (pg::physical-follow-promotion-cleanup-config))))))
     :system-id 42))

(deftest follow-controller-stop-disables-active-binding-without-losing-cleanup
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((base (pg::physical-recovery-verify-base-state))
              (pending (pg::physical-follow-with-controller
                        (follow-pending-proof-config-for-store store base)
                        (follow-controller-test-state :queue (list (follow-controller-test-entry)))))
              (active (progn
                        (pg::physical-follow-save-config pending)
                        (call-with-promotion-exclusion
                         (lambda () (pg::physical-follow-reconcile-pending-store store base pending))))))
         (ok (eq :stopped (pg::physical-follow-stop)))
         (let ((disabled (pg::physical-follow-read-config)))
           (ok (equal (fifth active) (fifth disabled)))
           (ok (equal (getf (sixth active) :cleanup) (getf (sixth disabled) :cleanup)))
           (ok (not (pg::physical-follow-controller-enabled-p disabled)))
           (pg::physical-follow-autostart)
           (ok (null pg::*physical-follow-runtime*)))))
     :system-id 42))

(defun call-with-controller-intent (function &key before-intent)
  (call-with-promotion-fixture
   (lambda (root store)
     (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
     (let* ((view (follow-controller-test-view (pg::physical-store-flushed-lsn store)))
            (operation (pg::make-physical-follow-operation :host "127.0.0.1" :port 5433 :prefix "cut"))
            (pg::*physical-follow-operation* operation)
            (pg::*physical-follow-controller-blocked-p* nil)
            (pg::*physical-follow-controller-stopping-p* nil))
       (pg::physical-follow-save-config '(1 "127.0.0.1" 5432 "old_bootstrap"))
       (when before-intent (funcall before-intent operation))
       (pg::physical-follow-operation-initial-config operation)
       (multiple-value-bind (entry snapshot) (pg::physical-follow-operation-intent operation view)
         (funcall function root store operation view entry snapshot))))
   :system-id 42))

(deftest superseded-controller-recovery-fences-owned-preparation-cleanup
    (call-with-controller-intent
     (lambda (root store operation view entry snapshot)
       (declare (ignore root store view snapshot))
       (let ((pg::*physical-follow-desired*
               (pg::physical-follow-next-desired
                nil "" "" "walreceiver"
                (getf pg::*physical-recovery-state* :timeline-policy) t))
             (save (symbol-function 'pg::physical-follow-controller-save-config))
             (events nil))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-controller-save-config)
                      (lambda (config)
                        (push (list (not sb-sys:*interrupts-enabled*)
                                    (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*))
                              events)
                        (funcall save config)))
                (pg::physical-follow-operation-recover operation)
                (ok (equal '((t t)) events))
                (let ((saved (pg::physical-follow-read-config)))
                  (ok (equal saved (pg::physical-follow-operation-config operation)))
                  (ok (null (getf (sixth saved) :preparing)))
                  (ok (equal (list entry) (getf (sixth saved) :cleanup))))
                (ok (null pg::*physical-follow-runtime*))
                (ok (not pg::*physical-recovery-failed-p*)))
           (setf (symbol-function 'pg::physical-follow-controller-save-config) save))))))

(deftest follow-controller-cancelled-preparation-preserves-old-source-and-queues-exact-abort
    (call-with-controller-intent
     (lambda (root store operation view entry snapshot)
       (declare (ignore root store view snapshot))
       (setf (pg::physical-follow-operation-cancelled-p operation) t)
       (pg::physical-follow-operation-recover operation)
       (let ((saved (pg::physical-follow-read-config)))
         (ok (equal '(1 "127.0.0.1" 5432 "old_bootstrap")
                    (pg::physical-follow-effective-config saved)))
         (ok (null (getf (sixth saved) :preparing)))
         (ok (equal (list entry) (getf (sixth saved) :cleanup)))
         (ok (null pg::*physical-follow-runtime*))
         (ok (not pg::*physical-recovery-failed-p*))))))

(deftest follow-failed-slot-replacement-restores-old-slot-and-private-cleanup-only
    (let ((original (symbol-function 'pg::physical-follow-launch))
          (resumed nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-follow-launch)
                   (lambda (config &optional generation configured-p) (declare (ignore generation configured-p)) (setf resumed config) :started))
             (call-with-controller-intent
              (lambda (root store operation view entry snapshot)
                (declare (ignore root store view snapshot))
                (ok (equal "public_a" (pg::physical-follow-config-public-slot (pg::physical-follow-read-config))))
                (pg::physical-follow-operation-recover operation)
                (let* ((saved (pg::physical-follow-read-config))
                       (runtime (pg::make-physical-follow-runtime :pin (fourth saved) :config resumed))
                       (command (pg::parse-replication-command (pg::physical-follow-start-query runtime 152))))
                  (ok (equal "public_a" (pg::physical-follow-config-public-slot saved)))
                  (ok (equal saved resumed))
                  (ok (equal "public_a" (pg::logical-replication-command-slot-name command)))
                  (ok (equal "old_bootstrap" (pg::physical-stream-proof-pin command)))
                  (ok (equal (list entry) (getf (sixth saved) :cleanup)))
                  (ok (null (getf entry :public-slot)))
                  (ok (null (getf (sixth saved) :preparing)))
                  (ok (not pg::*physical-recovery-failed-p*))))
              :before-intent
              (lambda (operation)
                (setf (pg::physical-follow-operation-context operation) (list :requested-slot "public_b"))
                (pg::physical-follow-save-config
                 (pg::physical-follow-with-controller
                  (pg::physical-follow-read-config)
                  '(:version 1 :enabled t :preparing nil :cleanup nil :public-slot "public_a"))))))
        (setf (symbol-function 'pg::physical-follow-launch) original))))

(deftest follow-controller-uncertain-pending-publication-fences-without-resuming-old-source
    (call-with-controller-intent
     (lambda (root store operation view entry snapshot)
       (declare (ignore root store snapshot))
       (let ((anchor (copy-list (getf entry :request)))
             (pg::*physical-follow-test-hook*
               (lambda (point) (when (eq point :after-controller-pending) (error "pending cut")))))
         (setf (getf anchor :history-text) (getf view :history-text)
               (getf anchor :eor-octets) (coerce (store-history-eor (getf view :fork) 2 1) 'list))
         (ok (signals (pg::physical-follow-operation-publish operation view entry anchor) 'error))
         (pg::physical-follow-operation-recover operation)
         (ok pg::*physical-recovery-failed-p*)
         (ok (eq :pending (getf (fifth (pg::physical-follow-read-config)) :phase)))
         (ok (null pg::*physical-follow-runtime*))))))

(deftest superseded-controller-launch-cannot-report-started-or-clear-current-error
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root store))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((config '(1 "127.0.0.1" 5432 "accepted_source"))
              (operation (pg::make-physical-follow-operation))
              (pg::*physical-follow-operation* operation)
              (pg::*physical-follow-controller-blocked-p* nil)
              (pg::*physical-follow-controller-stopping-p* nil)
              (pg::*physical-follow-auto-error* nil)
              (pg::*physical-follow-auto-retry-after* 123)
              (pg::*physical-follow-controller-errors* (make-hash-table :test #'equal))
              (replacement (pg::physical-follow-next-desired
                            nil "host=replacement" "" "rx"
                            (getf pg::*physical-recovery-state* :timeline-policy) t))
              (names '(pg::physical-follow-operation-initial-config pg::physical-follow-operation-connect
                       pg::physical-follow-controller-source-view pg::physical-follow-operation-intent
                       pg::pg-client-native-prepare pg::physical-follow-operation-publish pg::physical-follow-launch))
              (saved (mapcar (lambda (name) (cons name (symbol-function name))) names)))
         (pg::physical-follow-save-config config)
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-operation-initial-config)
                      (lambda (op) (setf (pg::physical-follow-operation-config op) config))
                      (symbol-function 'pg::physical-follow-operation-connect)
                      (lambda (op) (declare (ignore op)) nil)
                      (symbol-function 'pg::physical-follow-controller-source-view)
                      (lambda (&rest args) (declare (ignore args)) '(:action :attach))
                      (symbol-function 'pg::physical-follow-operation-intent)
                      (lambda (&rest args) (declare (ignore args)) (values nil nil))
                      (symbol-function 'pg::pg-client-native-prepare)
                      (lambda (&rest args) (declare (ignore args)) nil)
                      (symbol-function 'pg::physical-follow-operation-publish)
                      (lambda (op &rest args)
                        (declare (ignore args))
                        (setf (getf (pg::physical-follow-operation-context op) :committed) t
                              (pg::physical-follow-operation-result op) config))
                      (symbol-function 'pg::physical-follow-launch)
                      (lambda (&rest args)
                        (declare (ignore args))
                        (pg::physical-follow-install-desired replacement)
                        (setf pg::*physical-follow-auto-error* '(:current-error))
                        :started))
                (pg::physical-follow-operation-run operation)
                (ok (eq replacement pg::*physical-follow-desired*))
                (ok (typep (pg::physical-follow-operation-error operation)
                           'pg::physical-follow-generation-changed))
                (ok (equal config (pg::physical-follow-operation-result operation)))
                (ok (equal '(:current-error) pg::*physical-follow-auto-error*))
                (ok (= 123 pg::*physical-follow-auto-retry-after*))
                (ok (not pg::*physical-recovery-failed-p*)))
           (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry))))))))

(deftest retired-controller-error-cannot-overwrite-current-retry-state
    (let* ((old (pg::make-physical-follow-operation))
           (current (pg::make-physical-follow-operation))
           (pg::*physical-follow-operation* old)
           (pg::*physical-follow-desired* nil)
           (pg::*physical-follow-controller-blocked-p* nil)
           (pg::*physical-follow-controller-stopping-p* nil)
           (pg::*physical-recovery-failed-p* nil)
           (pg::*physical-follow-auto-error* '(:current-error))
           (pg::*physical-follow-auto-retry-after* 123)
           (pg::*physical-follow-controller-errors* (make-hash-table :test #'equal))
           (failure (make-condition 'simple-error :format-control "retired operation failed"))
           (initial (symbol-function 'pg::physical-follow-operation-initial-config)))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-follow-operation-initial-config)
                   (lambda (operation)
                     (declare (ignore operation))
                     (setf pg::*physical-follow-operation* current)
                     (error failure)))
             (setf (gethash :transition pg::*physical-follow-controller-errors*) "current status error")
             (pg::physical-follow-operation-run old)
             (ok (equal "current status error" (gethash :transition pg::*physical-follow-controller-errors*)))
             (ok (eq failure (pg::physical-follow-operation-error old)))
             (ok (eq current pg::*physical-follow-operation*))
             (ok (equal '(:current-error) pg::*physical-follow-auto-error*))
             (ok (= 123 pg::*physical-follow-auto-retry-after*))
             (ok (not pg::*physical-recovery-failed-p*)))
        (setf (symbol-function 'pg::physical-follow-operation-initial-config) initial))))

(deftest follow-controller-early-rejection-is-contained-before-config-capture
    (let* ((operation (pg::make-physical-follow-operation))
           (pg::*physical-follow-operation* operation)
           (pg::*physical-follow-controller-blocked-p* t)
           (pg::*physical-recovery-failed-p* nil))
      (pg::physical-follow-operation-run operation)
      (ok (typep (pg::physical-follow-operation-error operation) 'error))
      (ok (null pg::*physical-follow-operation*))
      (ok (not pg::*physical-recovery-failed-p*))))

(deftest follow-controller-full-cleanup-queue-does-not-stop-the-current-receiver
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root store))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((runtime (pg::make-physical-follow-runtime))
              (pg::*physical-follow-runtime* runtime)
              (operation (pg::make-physical-follow-operation))
              (pg::*physical-follow-operation* operation)
              (pg::*physical-follow-controller-blocked-p* nil)
              (pg::*physical-follow-controller-stopping-p* nil)
              (pg::*physical-follow-auto-error* nil)
              (pg::*physical-follow-auto-retry-after* 0)
              (queue (loop for index below pg::+physical-follow-cleanup-capacity+
                           collect (follow-controller-test-entry (format nil "queued_~d" index))))
              (config (pg::physical-follow-with-controller
                       '(1 "127.0.0.1" 5432 "current_source")
                       (follow-controller-test-state :queue queue))))
         (pg::physical-follow-save-config config)
         (pg::physical-follow-operation-run operation)
         (ok (typep (pg::physical-follow-operation-error operation) 'error))
         (ok (eq runtime pg::*physical-follow-runtime*))
         (ok (not (pg::physical-follow-runtime-stopped-p runtime)))
         (ok (equal config (pg::physical-follow-read-config)))
         (ok (not pg::*physical-recovery-failed-p*))
         (ok (search "cleanup queue is full"
                     (princ-to-string (pg::physical-follow-operation-error operation))))
         (ok (null (pg::physical-follow-operation-config operation)))
         (ok (null (first pg::*physical-follow-auto-error*)))
         (let* ((state (pg::physical-follow-controller-state config))
                (start (symbol-function 'pg::physical-follow-start-operation))
                (attempts nil))
           (setf (getf state :cleanup) (cdr (getf state :cleanup)))
           (pg::physical-follow-save-config (pg::physical-follow-with-controller config state))
           (setf (pg::physical-follow-runtime-receiver-stopped-p runtime) t
                 (pg::physical-follow-runtime-transition runtime)
                 '(:waiting :timeline-history-unavailable :retry-source t)
                 pg::*physical-follow-auto-retry-after* 0)
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-follow-start-operation)
                        (lambda (&rest args) (push args attempts)))
                  (pg::physical-follow-controller-step)
                  (ok (= 1 (length attempts)))
                  (ok (equal (list (second config) (third config) "follow" runtime)
                             (first attempts))))
             (setf (symbol-function 'pg::physical-follow-start-operation) start)))))
     :system-id 42))

(deftest follow-controller-rejects-rewritten-older-forks-before-parent-catchup
    (let* ((segment pg::+wal-segment-size+)
           (old-text (store-history-text 1 1024))
           (old-history (pg::timeline-check-lineage (pg::timeline-parse-history 2 old-text)))
           (source-text (store-history-text 2 (* 4 segment) old-text))
           (bad-text (store-history-text 2 (* 4 segment) (store-history-text 1 2048)))
           (source (pg::timeline-check-lineage (pg::timeline-parse-history 3 source-text)))
           (bad (pg::timeline-check-lineage (pg::timeline-parse-history 3 bad-text)))
           (store (pg::%make-physical-store
                   :system-id 42 :timeline 1 :base-lsn 64 :floor-lsn 64
                   :flushed-lsn (* 3 segment)
                   :selection (list :target 2 :history-text old-text :history old-history))))
      (ok (pg::timeline-prefix-boundary-p 2 (* 3 segment) bad))
      (ok (pg::timeline-prefix-boundary-p 2 (* 3 segment) old-history))
      (ok (pg::physical-follow-check-source-history store source))
      (ok (signals (pg::physical-follow-check-source-history store bad) 'error))
      (ok (not (pg::physical-store-failed-p store)))))
