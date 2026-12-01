;;;; follow-controller-source-tests.lisp -- Source discovery, retained routes, and source observation.

(in-package #:pg-physical-tests)

(deftest fixed-follow-source-discovery-fetches-only-the-permitted-child
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root))
       (let* ((two (store-history-text 1 216))
              (three (concatenate 'string two (store-history-text 2 288)))
              (names '(pg::physical-follow-client-identity pg::pg-client-native-history))
              (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
              (fetched nil))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-client-identity)
                      (lambda (client) (declare (ignore client)) (values 42 3))
                      (symbol-function 'pg::pg-client-native-history)
                      (lambda (client timeline)
                        (declare (ignore client))
                        (push timeline fetched)
                        (pg::string->bytes (ecase timeline (2 two) (3 three)))))
                (dolist (goal '(:latest :current 2))
                  (setf fetched nil)
                  (let* ((policy (if (eq goal :latest) nil
                                     (if (eq goal :current)
                                         (pg::physical-recovery-resolve-timeline-policy
                                          pg::*physical-recovery-state* store nil goal)
                                         (list :target 2 :history (pg::timeline-parse-history 2 two)))))
                         (view (pg::physical-follow-controller-source-view nil policy)))
                    (ok (eq :attach (getf view :action)))
                    (ok (= 3 (getf view :source)))
                    (ok (= 1 (getf view :parent)))
                    (ok (= 216 (getf view :fork)))
                    (if (eq goal :current)
                        (progn
                          (ok (eq :retained-timeline (getf view :proof-kind)))
                          (ok (null (getf view :child-history)))
                          (ok (equal '(3) (reverse fetched))))
                        (progn
                          (ok (eq :descendant (getf view :proof-kind)))
                          (ok (= 2 (getf view :child)))
                          (ok (equal '(3 2) (reverse fetched))))))))
           (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry))))))
     :applied 152 :system-id 42))

(deftest follow-operation-captures-and-rechecks-the-startup-policy
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((policy (pg::physical-recovery-resolve-timeline-policy
                       pg::*physical-recovery-state* store nil :current))
              (operation (pg::make-physical-follow-operation))
              (pg::*physical-follow-operation* operation)
              (pg::*physical-follow-controller-blocked-p* nil)
              (pg::*physical-follow-controller-stopping-p* nil))
         (setf (getf pg::*physical-recovery-state* :timeline-policy) policy)
         (pg::physical-follow-save-config '(1 "127.0.0.1" 5432 "old_bootstrap"))
         (pg::physical-follow-operation-initial-config operation)
         (ok (eq policy (getf (pg::physical-follow-operation-context operation) :timeline-policy)))
         (ok (eq :discover (getf (getf (pg::physical-follow-operation-context operation) :local-decision) :action)))
         (setf (getf pg::*physical-recovery-state* :timeline-policy) (copy-tree policy))
         (ok (signals (pg::physical-follow-operation-check operation) 'pg::physical-follow-controller-cancelled))))
     :applied 152 :system-id 42))

(deftest retained-follow-route-declines-a-local-parent-tail-without-clamping
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((policy (pg::physical-recovery-resolve-timeline-policy
                       pg::*physical-recovery-state* store nil :current))
              (view (append (follow-controller-test-view 216)
                            (list :proof-kind :retained-timeline :fixed-policy policy))))
         (follow-controller-test-advance store)
         (let ((before (pg::physical-store-control-tuple store)))
           (call-with-promotion-exclusion
            (lambda ()
              (ok (handler-case
                      (progn (pg::physical-follow-controller-snapshot view) nil)
                    (pg::physical-follow-route-unavailable (condition)
                      (eq :source-history-exhausted (pg::physical-follow-route-reason condition)))))))
           (ok (equal before (pg::physical-store-control-tuple store)))
           (ok (= 224 pg::*last-replay-lsn*))
           (ok (not pg::*physical-recovery-failed-p*)))))
     :applied 152 :system-id 42))

(defun call-with-retained-follow-config (function &key fork)
  (call-with-promotion-fixture
   (lambda (root store)
     (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
     (pg::wal-atomic-write-bytes (merge-pathnames "PG_VERSION" root)
                                 (pg::string->bytes (format nil "20~%")))
     (let* ((base (pg::physical-recovery-verify-base-state))
            (pending (pg::physical-follow-with-controller
                      (follow-pending-proof-config-for-store store base)
                      (follow-controller-test-state)))
            (binding (fifth pending))
            (anchor (getf binding :anchor)))
       (when fork (setf (getf anchor :history-text) (store-history-text 1 fork)))
       (remf anchor :eor-octets)
       (setf (getf anchor :kind) :retained-timeline
             (getf binding :anchor) anchor
             (getf binding :child-history) nil
             (getf binding :after) (copy-list (getf binding :before)))
       (pg::physical-follow-save-config pending)
       (let ((active (call-with-promotion-exclusion
                      (lambda () (pg::physical-follow-reconcile-pending-store store base pending)))))
         (setf (getf pg::*physical-recovery-state* :timeline-policy)
               (pg::physical-recovery-resolve-timeline-policy base store nil :current))
         (funcall function root store active))))
   :applied 152 :system-id 42))

(deftest retained-source-history-prevents-reusing-its-timeline-on-parent-promotion
    (call-with-retained-follow-config
     (lambda (root store config)
       (declare (ignore store))
       (ok (= 2 (getf (getf (fifth config) :anchor) :source-timeline)))
       (ok (not (probe-file (pg::timeline-history-path 2 root))))
       (let ((pending (call-with-promotion-exclusion
                       (lambda () (pg::physical-promotion-publish-intent)))))
         (ok (= 3 (getf pending :promotion-child)))
         (ok (= 1 (pg::physical-recovery-replay-timeline pending)))
         (ok (not (probe-file (pg::timeline-history-path 2 root))))
         (ok (= 3 (getf (pg::physical-recovery-read-control root) :promotion-child)))))))

(deftest follow-known-timeline-survives-replacement-disable-and-promotion-cleanup
    (call-with-retained-follow-config
     (lambda (root store config)
       (declare (ignore root store))
       (let* ((state (pg::physical-follow-remember-timeline
                      (pg::physical-follow-controller-state config) 19))
              (replacement (pg::physical-follow-with-controller
                            '(1 "127.0.0.1" 5434 "replacement") state)))
         (setf (getf state :enabled) nil)
         (let ((disabled (pg::physical-follow-with-controller replacement state)))
           (pg::physical-follow-save-config disabled)
           (ok (= 19 (getf (pg::physical-follow-controller-state
                            (pg::physical-follow-read-config)) :known-timeline)))
           (let ((cleanup (pg::physical-follow-promotion-cleanup-config)))
             (ok (= 19 (getf (pg::physical-follow-controller-state cleanup) :known-timeline)))
             (ok (pg::physical-follow-no-source-p cleanup))))))))

(deftest legacy-source-timeline-is-remembered-before-replacing-or-retiring-its-anchor
    (call-with-retained-follow-config
     (lambda (root store config)
       (declare (ignore root store))
       (setf (getf (getf (fifth config) :anchor) :source-timeline) 19)
       (pg::physical-follow-check-config config)
       (let* ((before (copy-tree config))
              (state (pg::physical-follow-remember-config-timeline config))
              (lower (pg::physical-follow-remember-timeline state 2)))
         (ok (= 19 (getf lower :known-timeline)))
         (ok (equal before config))
         (pg::physical-follow-save-config config)
         (ok (= 19 (getf (pg::physical-follow-controller-state
                          (pg::physical-follow-promotion-cleanup-config)) :known-timeline)))))))

(deftest promotion-freezes-known-namespace-before-intent-and-ignores-later-policy
    (call-with-promotion-fixture
     (lambda (root store)
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (pg::timeline-write-history 12 1 216 "known target" root)
       (setf (getf pg::*physical-recovery-state* :timeline-policy)
             (pg::physical-recovery-resolve-timeline-policy
              pg::*physical-recovery-state* store nil 12))
       (let ((pending (call-with-promotion-exclusion
                       (lambda () (pg::physical-promotion-publish-intent)))))
         (ok (= 13 (getf pending :promotion-child)))
         (ok (= 12 (getf (pg::physical-follow-controller-state
                          (pg::physical-follow-read-config)) :known-timeline)))
         (ok (not (probe-file (pg::timeline-history-path 2 root))))
         (setf (getf pending :timeline-policy) (list :target 99))
         (ok (= 12 (pg::physical-promotion-timeline-floor pending)))
         (ok (progn (pg::physical-promotion-check-history pending nil) t))
         (let ((config (pg::physical-follow-read-config)))
           (dolist (bad '(1 13))
             (let ((state (pg::physical-follow-controller-state config)))
               (setf (getf state :known-timeline) bad)
               (pg::physical-follow-save-config (pg::physical-follow-with-controller config state))
               (if (= bad 13)
                   (ok (signals (pg::physical-promotion-timeline-floor pending) 'error))
                   (ok (signals (pg::physical-promotion-check-history pending nil) 'error)))))
           (pg::physical-follow-save-config config))))))

(deftest known-timeline-exhaustion-rejects-before-promotion-intent
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root store))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let ((config (pg::physical-follow-with-controller
                      '(1 "127.0.0.1" 5432 "old_source")
                      (pg::physical-follow-remember-timeline
                       (follow-controller-test-state) 4294967295))))
         (pg::physical-follow-save-config config)
         (ok (signals (call-with-promotion-exclusion
                       (lambda () (pg::physical-promotion-publish-intent))) 'error))
         (ok (= 2 (getf pg::*physical-recovery-state* :phase)))
         (ok (= 2 (getf (pg::physical-recovery-read-control pg::*pgdata*) :phase)))
         (ok (equal config (pg::physical-follow-read-config)))
         (ok (not pg::*physical-recovery-failed-p*))))))

(deftest cleanup-only-recovery-preserves-retired-source-namespace-through-promotion
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root store))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let ((entry (follow-controller-test-entry "retired_high_source")))
         (setf (getf (getf entry :request) :source-timeline) 19)
         (pg::physical-follow-save-config
          (list 1 nil nil nil nil
                (follow-controller-test-state :enabled nil :queue (list entry))))
         (let ((connect (symbol-function 'pg::physical-follow-cleanup-connect))
               (abort (symbol-function 'pg::pg-client-native-abort))
               (pg::*physical-follow-controller-errors* (make-hash-table :test #'equal))
               (pg::*physical-follow-cleanup-retry-after* (make-hash-table :test #'equal))
               (acks 0))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-follow-cleanup-connect)
                        (lambda (record) (declare (ignore record)) nil)
                        (symbol-function 'pg::pg-client-native-abort)
                        (lambda (&rest args) (declare (ignore args)) (incf acks)))
                  (pg::physical-follow-controller-cleanup entry)
                  (ok (= 1 acks))
                  (let ((state (pg::physical-follow-controller-state (pg::physical-follow-read-config))))
                    (ok (null (getf state :cleanup)))
                    (ok (= 19 (getf state :known-timeline)))))
             (setf (symbol-function 'pg::physical-follow-cleanup-connect) connect
                   (symbol-function 'pg::pg-client-native-abort) abort)))
         (let ((pending (call-with-promotion-exclusion
                         (lambda () (pg::physical-promotion-publish-intent)))))
           (ok (= 20 (getf pending :promotion-child)))
           (ok (= 19 (pg::physical-promotion-timeline-floor pending)))
           (ok (progn (pg::physical-promotion-check-history pending nil) t)))))))

(deftest promotion-known-timeline-save-cuts-leave-phase-two-retryable
    (dolist (point '(:before-follow-config-fsync :after-follow-config-fsync
                     :before-follow-config-rename :after-follow-config-rename
                     :after-follow-config-directory-fsync))
      (call-with-retained-follow-config
       (lambda (root store config)
         (declare (ignore config))
         (let ((before (pg::physical-store-control-tuple store))
               (hits 0))
           (let ((pg::*physical-follow-test-hook*
                   (lambda (at) (when (eq at point) (incf hits) (error "floor save cut")))))
             (ok (signals (call-with-promotion-exclusion
                           (lambda () (pg::physical-promotion-publish-intent))) 'error)))
           (ok (= 1 hits))
           (ok (= 2 (getf pg::*physical-recovery-state* :phase)))
           (ok (= 2 (getf (pg::physical-recovery-read-control root) :phase)))
           (ok (equal before (pg::physical-store-control-tuple store)))
           (ok (not pg::*physical-recovery-failed-p*))
           (let ((known (getf (pg::physical-follow-controller-state
                               (pg::physical-follow-read-config)) :known-timeline)))
             (if (member point '(:after-follow-config-rename :after-follow-config-directory-fsync))
                 (ok (eql 2 known))
                 (ok (null known))))
           (let ((pending (call-with-promotion-exclusion
                           (lambda () (pg::physical-promotion-publish-intent)))))
             (ok (= 3 (getf pending :promotion-child)))
             (ok (progn (pg::physical-promotion-check-history pending nil) t))))))))

(deftest cold-pending-reconstruction-uses-frozen-known-timeline
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (pg::physical-follow-save-config
        (pg::physical-follow-with-controller
         '(1 "127.0.0.1" 5432 "old_source")
         (pg::physical-follow-remember-timeline (follow-controller-test-state) 19)))
       (call-with-promotion-exclusion (lambda () (pg::physical-promotion-publish-intent)))
       (let ((pg::*physical-receive-store* nil))
         (multiple-value-bind (pending metadata prefix generation)
             (pg::physical-promotion-read-pending-state)
           (declare (ignore metadata prefix generation))
           (ok (= 20 (getf pending :promotion-child)))
           (ok (= 19 (pg::physical-promotion-timeline-floor pending)))
           (ok (progn (pg::physical-promotion-check-history pending nil) t))))
       (ok (= 1 (pg::physical-store-selected-timeline store))))
     :system-id (pg::physical-store-update-digest
                 #xCBF29CE484222325 (pg::string->bytes "history-source"))))

(deftest legacy-pending-intent-cannot-reuse-an-observed-source-timeline
    (call-with-retained-follow-config
     (lambda (root store config)
       (declare (ignore root store))
       (let ((pending (call-with-promotion-exclusion
                       (lambda () (pg::physical-promotion-publish-intent)))))
         (let ((state (pg::physical-follow-controller-state (pg::physical-follow-read-config))))
           (remf state :known-timeline)
           (pg::physical-follow-save-config (pg::physical-follow-with-controller config state)))
         (let ((colliding (copy-list pending)))
           (setf (getf colliding :promotion-child) 2)
           (ok (signals (pg::physical-promotion-timeline-floor colliding) 'error)))
         (pg::timeline-write-history 2 1 152 "legacy observed source")
         (ok (= 1 (pg::physical-promotion-timeline-floor pending)))
         (ok (progn (pg::physical-promotion-check-history pending nil) t))))))

(deftest retained-receiver-completion-is-a-timeline-end-event
    (dolist (copy '(nil t))
      (call-with-retained-follow-config
       (lambda (root store config)
         (declare (ignore root))
         (let* ((fork (pg::physical-store-flushed-lsn store))
                (runtime (pg::make-physical-follow-runtime :host "127.0.0.1" :port 1
                                                           :pin (fourth config) :config config))
                (pg::*physical-follow-statistics* nil)
                (names '(pg::physical-follow-client-identity pg::physical-client-start
                         pg::physical-client-receive pg::physical-client-finish
                         pg::physical-follow-feedback))
                (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
                (feedback 0) (finished 0))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-follow-client-identity)
                        (lambda (client) (declare (ignore client)) (values 42 2))
                        (symbol-function 'pg::physical-client-start)
                        (lambda (client query)
                          (declare (ignore client))
                          (ok (search "timeline '1'" query))
                          (if copy :copy-both (list :switch 2 fork)))
                        (symbol-function 'pg::physical-client-receive)
                        (lambda (client) (declare (ignore client)) (values :done nil))
                        (symbol-function 'pg::physical-client-finish)
                        (lambda (client next limit)
                          (declare (ignore client))
                          (incf finished)
                          (ok (= 2 next)) (ok (= fork limit))
                          (list :switch next limit))
                        (symbol-function 'pg::physical-follow-feedback)
                        (lambda (client &optional runtime) (declare (ignore client runtime)) (incf feedback)))
                  (ok (equal (list :timeline-end :timeline 1 :fork fork :next 2)
                             (pg::physical-follow-bound-stream nil runtime fork)))
                  (ok (= (if copy 1 0) feedback finished))
                  (ok (= fork (pg::physical-store-flushed-lsn store)))
                  (ok (not pg::*physical-recovery-failed-p*)))
             (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry)))))))))

(deftest fixed-timeline-completion-stops-only-receipt-and-parent-replay-continues
    (dolist (paused '(nil t))
      (call-with-retained-follow-config
       (lambda (root store config)
         (declare (ignore root))
         (let* ((pg::*physical-replay-paused-p* paused)
                (pg::*physical-follow-operation* nil)
                (pg::*physical-follow-controller-blocked-p* nil)
                (pg::*physical-follow-controller-stopping-p* nil)
                (pg::*physical-follow-auto-error* nil)
                (pg::*physical-follow-auto-retry-after* 0)
                (receive (symbol-function 'pg::physical-follow-receiver-loop))
                (handoff (symbol-function 'pg::physical-follow-start-operation))
                (handoffs 0))
           (pg::clog-init)
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-follow-receiver-loop)
                        (lambda (runtime)
                          (loop until (pg::physical-follow-receiver-stopped-p runtime)
                                do (sleep 0.005)))
                        (symbol-function 'pg::physical-follow-start-operation)
                        (lambda (&rest args) (declare (ignore args))
                          (incf handoffs) (error "unexpected child handoff")))
                  (sb-thread:with-mutex (pg::*physical-follow-command-lock*)
                    (pg::physical-follow-launch config))
                  (let* ((runtime pg::*physical-follow-runtime*)
                         (receiver (pg::physical-follow-runtime-receiver-thread runtime))
                         (replay (pg::physical-follow-runtime-replay-thread runtime)))
                    (ok receiver)
                    (pg::with-live-operation
                      (pg::physical-recovery-receive
                       152 (pg::wal-encode-record pg::+wal-record-batch-start+ 0 152 (empty-octets)))
                      (pg::physical-recovery-receive
                       184 (pg::wal-encode-record pg::+wal-record-commit+ 70 184
                                                  (pg::wal-encode-commit-timestamp 42)))
                      (pg::physical-recovery-flush))
                    (setf (pg::physical-follow-runtime-transition runtime)
                          '(:timeline-end :timeline 1 :fork 224 :next 2))
                    (ok (eq :replay-only (pg::physical-follow-controller-step)))
                    (ok (zerop handoffs))
                    (ok (not (sb-thread:thread-alive-p receiver)))
                    (ok (eq replay (pg::physical-follow-runtime-replay-thread runtime)))
                    (ok (sb-thread:thread-alive-p replay))
                    (ok (not (pg::physical-follow-runtime-stopped-p runtime)))
                    (ok (eql paused pg::*physical-replay-paused-p*))
                    (ok (equal config (pg::physical-follow-read-config)))
                    (setf pg::*physical-replay-paused-p* nil)
                    (pg::physical-recovery-replay)
                    (ok (= 224 pg::*last-replay-lsn*))
                    (ok (= 71 pg::*next-xid*))
                    (ok (= 224 (pg::physical-store-flushed-lsn store)))
                    (ok (not pg::*physical-recovery-failed-p*))))
             (sb-thread:with-mutex (pg::*physical-follow-command-lock*)
               (pg::physical-follow-quiesce-runtime))
             (setf (symbol-function 'pg::physical-follow-receiver-loop) receive
                   (symbol-function 'pg::physical-follow-start-operation) handoff)
             (when pg::*clog-stream* (close pg::*clog-stream*) (setf pg::*clog-stream* nil)))))
       :fork 224)))

(deftest cold-completed-retained-binding-starts-replay-without-contacting-source
    (call-with-retained-follow-config
     (lambda (root store config)
       (declare (ignore root))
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
                                      (pg::*active-xids* pg::*active-xids*)
                                      (pg::*physical-follow-operation* nil)
                                      (pg::*physical-follow-controller-blocked-p* nil)
                                      (pg::*physical-follow-controller-stopping-p* nil)
                                      (receive (symbol-function 'pg::physical-follow-receiver-loop))
                                      (handoff (symbol-function 'pg::physical-follow-start-operation))
                                      (contacts 0))
            (unwind-protect
                 (progn
                   (setf (symbol-function 'pg::physical-follow-receiver-loop)
                         (lambda (runtime) (declare (ignore runtime)) (incf contacts))
                         (symbol-function 'pg::physical-follow-start-operation)
                         (lambda (&rest args) (declare (ignore args))
                           (incf contacts) (error "unexpected source discovery")))
                   (pg::physical-recovery-prepare :timeline-goal :current)
                   (pg::physical-recovery-open-storage)
                   (pg::physical-follow-autostart)
                   (let ((runtime pg::*physical-follow-runtime*))
                     (ok runtime)
                     (ok (null (pg::physical-follow-runtime-receiver-thread runtime)))
                     (ok (pg::physical-follow-runtime-receiver-stopped-p runtime))
                     (ok (sb-thread:thread-alive-p (pg::physical-follow-runtime-replay-thread runtime)))
                     (ok (equal '(:waiting :timeline-target-reached)
                                (pg::physical-follow-runtime-transition runtime))))
                   (pg::physical-follow-controller-step)
                   (pg::physical-follow-controller-step)
                   (ok (zerop contacts))
                   (ok (equal config (pg::physical-follow-read-config)))
                   (ok (not pg::*physical-recovery-failed-p*)))
              (sb-thread:with-mutex (pg::*physical-follow-command-lock*)
                (pg::physical-follow-quiesce-runtime))
              (setf (symbol-function 'pg::physical-follow-receiver-loop) receive
                    (symbol-function 'pg::physical-follow-start-operation) handoff)
              (when pg::*clog-stream* (close pg::*clog-stream*) (setf pg::*clog-stream* nil))
              (when pg::*physical-receive-store*
                (pg::physical-store-close pg::*physical-receive-store*)))))))))

(deftest manual-follow-operation-publishes-retained-proof-or-reports-unavailable
    (dolist (goal '(:current 2))
      (call-with-promotion-fixture
       (lambda (root store)
         (declare (ignore root))
         (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
         (let* ((two (store-history-text 1 216))
                (source (if (eq goal :current)
                            (concatenate 'string two (store-history-text 2 288))
                            (store-history-text 1 240)))
                (policy (if (eq goal :current)
                            (pg::physical-recovery-resolve-timeline-policy
                             pg::*physical-recovery-state* store nil goal)
                            (list :target 2 :history (pg::timeline-parse-history 2 two))))
                (operation (pg::make-physical-follow-operation :host "127.0.0.1" :port 5433 :prefix "route"))
                (pg::*physical-follow-operation* operation)
                (pg::*physical-follow-controller-blocked-p* nil)
                (pg::*physical-follow-controller-stopping-p* nil)
                (pg::*physical-follow-auto-error* nil)
                (old '(1 "127.0.0.1" 5432 "old_bootstrap"))
                (before (pg::physical-store-control-tuple store))
                (names '(pg::physical-follow-operation-connect pg::physical-follow-client-identity
                         pg::pg-client-native-history pg::pg-client-native-prepare pg::physical-follow-launch))
                (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
                (prepared nil) (launched nil))
           (setf (getf pg::*physical-recovery-state* :timeline-policy) policy)
           (pg::physical-follow-save-config old)
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-follow-operation-connect)
                        (lambda (op) (declare (ignore op)) nil)
                        (symbol-function 'pg::physical-follow-client-identity)
                        (lambda (client) (declare (ignore client)) (values 42 3))
                        (symbol-function 'pg::pg-client-native-history)
                        (lambda (client timeline)
                          (declare (ignore client))
                          (unless (= timeline 3) (error "unexpected child history request"))
                          (pg::string->bytes source))
                        (symbol-function 'pg::pg-client-native-prepare)
                        (lambda (client pin request)
                          (declare (ignore client pin))
                          (setf prepared request)
                          (append (copy-list request) (list :history-text source)))
                        (symbol-function 'pg::physical-follow-launch)
                        (lambda (config &optional generation configured-p) (declare (ignore generation configured-p)) (setf launched config) :started))
                  (pg::physical-follow-operation-run operation)
                  (ok (null (pg::physical-follow-operation-error operation)))
                  (ok (equal before (pg::physical-store-control-tuple store)))
                  (if (eq goal :current)
                      (progn
                        (ok (eq :started (pg::physical-follow-operation-result operation)))
                        (ok (eq :retained-timeline (getf prepared :kind)))
                        (ok (eq :retained-timeline (getf (getf (fifth launched) :anchor) :kind)))
                        (ok (and (equal before (getf (fifth launched) :before))
                                 (equal before (getf (fifth launched) :after)))))
                      (progn
                        (ok (equal '(:not-attached :reason :timeline-history-unavailable)
                                   (pg::physical-follow-operation-result operation)))
                        (ok (null prepared)) (ok (null launched))
                        (ok (equal (append old '(nil (:version 1 :enabled t :preparing nil :cleanup nil
                                                      :known-timeline 3)))
                                   (pg::physical-follow-read-config)))))
                  (ok (not pg::*physical-recovery-failed-p*)))
             (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry))))))
       :applied 152 :system-id 42)))

(deftest unavailable-source-discovery-reserves-its-timeline-without-accepting-the-route
    (call-with-promotion-fixture
     (lambda (root store)
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (pg::timeline-write-history 2 1 216 "fixed target" root)
       (let* ((policy (pg::physical-recovery-resolve-timeline-policy
                       pg::*physical-recovery-state* store nil 2))
              (old '(1 "127.0.0.1" 5432 "accepted_source"))
              (operation (pg::make-physical-follow-operation
                          :host "127.0.0.1" :port 5433 :prefix "unavailable"))
              (pg::*physical-follow-operation* operation)
              (pg::*physical-follow-controller-blocked-p* nil)
              (pg::*physical-follow-controller-stopping-p* nil)
              (pg::*physical-follow-auto-error* nil)
              (pg::*physical-follow-auto-retry-after* 0)
              (names '(pg::physical-follow-operation-connect pg::physical-follow-client-identity
                       pg::pg-client-native-history pg::pg-client-native-prepare))
              (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
              (before (pg::physical-store-control-tuple store))
              (prepares 0))
         (setf (getf pg::*physical-recovery-state* :timeline-policy) policy)
         (pg::physical-follow-save-config old)
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-operation-connect)
                      (lambda (op) (declare (ignore op)) nil)
                      (symbol-function 'pg::physical-follow-client-identity)
                      (lambda (client) (declare (ignore client)) (values 42 19))
                      (symbol-function 'pg::pg-client-native-history)
                      (lambda (client timeline) (declare (ignore client))
                        (assert (= timeline 19))
                        (pg::string->bytes (store-history-text 1 240)))
                      (symbol-function 'pg::pg-client-native-prepare)
                      (lambda (&rest args) (declare (ignore args)) (incf prepares)
                              (error "unavailable route must not prepare")))
                (pg::physical-follow-operation-run operation)
                (ok (null (pg::physical-follow-operation-error operation)))
                (ok (equal '(:not-attached :reason :timeline-history-unavailable)
                           (pg::physical-follow-operation-result operation)))
                (ok (zerop prepares))
                (ok (equal before (pg::physical-store-control-tuple store)))
                (let* ((config (pg::physical-follow-read-config))
                       (state (pg::physical-follow-controller-state config)))
                  (ok (equal (pg::physical-follow-effective-config old)
                             (pg::physical-follow-effective-config config)))
                  (ok (eql 19 (getf state :known-timeline)))
                  (ok (null (getf state :preparing)))
                  (ok (null (getf state :cleanup))))
                (let ((pending (call-with-promotion-exclusion
                                (lambda () (pg::physical-promotion-publish-intent)))))
                  (ok (= 20 (getf pending :promotion-child)))
                  (ok (= 1 (pg::physical-recovery-replay-timeline pending)))))
           (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry))))))
     :applied 152 :system-id 42))

(deftest source-observer-runs-only-after-same-system-complete-history-validation
    (dolist (mode '(:wrong-system :bad-history :unavailable :rewritten :bad-child))
      (call-with-promotion-fixture
       (lambda (root store)
         (declare (ignore root))
         (let* ((two (store-history-text 1 216))
                (policy (when (eq mode :unavailable)
                          (list :target 2 :history (pg::timeline-parse-history 2 two))))
                (observed nil) (fetched nil)
                (identity (symbol-function 'pg::physical-follow-client-identity))
                (history (symbol-function 'pg::pg-client-native-history)))
           (when (eq mode :rewritten)
             (pg::physical-store-select-history store 2 (store-history-text 1 152)
                                                (store-history-eor 152 2 1)))
           (let ((before (pg::physical-store-control-tuple store)))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'pg::physical-follow-client-identity)
                          (lambda (client) (declare (ignore client))
                            (values (if (eq mode :wrong-system) 43 42) 19))
                          (symbol-function 'pg::pg-client-native-history)
                          (lambda (client timeline)
                            (declare (ignore client))
                            (push timeline fetched)
                            (when (= timeline 2) (error "child history unavailable"))
                            (pg::string->bytes
                             (case mode
                               (:bad-history "invalid history")
                               (:bad-child (concatenate 'string two (store-history-text 2 288)))
                               (t (store-history-text 1 240))))))
                    (flet ((discover ()
                             (pg::physical-follow-controller-source-view
                              nil policy (lambda (timeline system-id)
                                           (assert (= system-id 42))
                                           (push timeline observed)))))
                      (if (eq mode :unavailable)
                          (ok (eq :unavailable (getf (discover) :action)))
                          (ok (signals (discover) 'error))))
                    (if (member mode '(:wrong-system :bad-history))
                        (ok (null observed))
                        (ok (equal '(19) observed)))
                    (when (eq mode :wrong-system) (ok (null fetched)))
                    (when (eq mode :bad-child) (ok (equal '(2 19) fetched)))
                    (ok (equal before (pg::physical-store-control-tuple store))))
               (setf (symbol-function 'pg::physical-follow-client-identity) identity
                     (symbol-function 'pg::pg-client-native-history) history)))))
       :applied 152 :system-id 42)))

(deftest observed-source-config-save-holds-the-generation-fence
    (call-with-promotion-fixture
     (lambda (root store)
       (declare (ignore root store))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (let* ((old '(1 "127.0.0.1" 5432 "accepted_source"))
              (runtime (pg::make-physical-follow-runtime :config old))
              (operation (pg::make-physical-follow-operation :runtime runtime))
              (pg::*physical-follow-runtime* runtime)
              (pg::*physical-follow-operation* operation)
              (pg::*physical-follow-controller-blocked-p* nil)
              (pg::*physical-follow-controller-stopping-p* nil)
              (save (symbol-function 'pg::physical-follow-controller-save-config))
              (events nil))
         (pg::physical-follow-save-config old)
         (pg::physical-follow-operation-initial-config operation)
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-follow-controller-save-config)
                      (lambda (config)
                        (push (list (plusp pg::*live-operation-depth*)
                                    (sb-thread:holding-mutex-p pg::*physical-follow-generation-lock*)
                                    (not sb-sys:*interrupts-enabled*))
                              events)
                        (funcall save config)))
                (ok (= 19 (pg::physical-follow-operation-remember-source operation 19)))
                (ok (equal '((t t t)) events))
                (ok (= 19 (getf (pg::physical-follow-controller-state
                                 (pg::physical-follow-read-config))
                                :known-timeline)))
                (let ((pg::*physical-follow-desired*
                        (pg::physical-follow-next-desired
                         nil "" "" "walreceiver"
                         (getf pg::*physical-recovery-state* :timeline-policy) t)))
                  (ok (signals (pg::physical-follow-operation-remember-source operation 20)
                               'pg::physical-follow-generation-changed))
                  (ok (equal '((t t t)) events))
                  (ok (= 19 (getf (pg::physical-follow-controller-state
                                   (pg::physical-follow-read-config))
                                  :known-timeline)))
                  (ok (= 20 (pg::physical-promotion-timeline-floor pg::*physical-recovery-state*)))))
           (setf (symbol-function 'pg::physical-follow-controller-save-config) save))))))

(deftest source-observation-save-failures-and-cancellation-preserve-the-old-runtime
    (dolist (mode '(:before-follow-config-fsync :after-follow-config-fsync
                    :before-follow-config-rename :after-follow-config-rename
                    :after-follow-config-directory-fsync :cancel-before
                    :cancel-after-rename :cancel-after-sync))
      (call-with-promotion-fixture
       (lambda (root store)
         (declare (ignore root))
         (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
         (let* ((old '(1 "127.0.0.1" 5432 "accepted_source"))
                (runtime (pg::make-physical-follow-runtime :config old))
                (operation (pg::make-physical-follow-operation
                            :host "127.0.0.1" :port 5433 :prefix "observed" :runtime runtime
                            :context (list :automatic-p t)))
                (pg::*physical-follow-runtime* runtime)
                (pg::*physical-follow-operation* operation)
                (pg::*physical-follow-controller-blocked-p* nil)
                (pg::*physical-follow-controller-stopping-p* nil)
                (pg::*physical-follow-auto-error* nil)
                (pg::*physical-follow-auto-retry-after* 0)
                (pg::*physical-replay-paused-p* t)
                (names '(pg::physical-follow-operation-connect pg::physical-follow-client-identity
                         pg::pg-client-native-history pg::pg-client-native-prepare))
                (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
                (before (pg::physical-store-control-tuple store))
                (prepares 0))
           (setf (getf pg::*physical-recovery-state* :timeline-policy)
                 (list :target 2 :history (pg::timeline-parse-history 2 (store-history-text 1 216))))
           (pg::physical-follow-save-config old)
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-follow-operation-connect)
                        (lambda (op) (declare (ignore op)) nil)
                        (symbol-function 'pg::physical-follow-client-identity)
                        (lambda (client)
                          (declare (ignore client))
                          (when (eq mode :cancel-before)
                            (setf (pg::physical-follow-operation-cancelled-p operation) t))
                          (values 42 19))
                        (symbol-function 'pg::pg-client-native-history)
                        (lambda (client timeline)
                          (declare (ignore client timeline))
                          (pg::string->bytes (store-history-text 1 240)))
                        (symbol-function 'pg::pg-client-native-prepare)
                        (lambda (&rest args) (declare (ignore args)) (incf prepares)
                                (error "observation failure must not prepare")))
                  (let ((pg::*physical-follow-test-hook*
                          (lambda (at)
                            (cond ((eq at mode) (error "observation save cut"))
                                  ((or (and (eq mode :cancel-after-rename)
                                            (eq at :after-follow-config-rename))
                                       (and (eq mode :cancel-after-sync)
                                            (eq at :after-follow-config-directory-fsync)))
                                   (setf (pg::physical-follow-operation-cancelled-p operation) t))))))
                    (pg::physical-follow-operation-run operation))
                  (if (member mode '(:cancel-before :cancel-after-rename :cancel-after-sync))
                      (ok (typep (pg::physical-follow-operation-error operation)
                                 'pg::physical-follow-controller-cancelled))
                      (ok (typep (pg::physical-follow-operation-error operation)
                                 'pg::physical-follow-observation-save-failed)))
                  (ok (null pg::*physical-follow-auto-error*))
                  (if (member mode '(:cancel-before :cancel-after-rename :cancel-after-sync))
                      (ok (zerop pg::*physical-follow-auto-retry-after*))
                      (ok (> pg::*physical-follow-auto-retry-after* (get-internal-real-time))))
                  (ok (eq runtime pg::*physical-follow-runtime*))
                  (ok (not (pg::physical-follow-runtime-stopped-p runtime)))
                  (ok (not (pg::physical-follow-runtime-receiver-stopped-p runtime)))
                  (ok pg::*physical-replay-paused-p*)
                  (ok (zerop prepares))
                  (ok (equal before (pg::physical-store-control-tuple store)))
                  (ok (not pg::*physical-recovery-failed-p*))
                  (let* ((config (pg::physical-follow-read-config))
                         (known (getf (pg::physical-follow-controller-state config) :known-timeline)))
                    (ok (equal (pg::physical-follow-effective-config old)
                               (pg::physical-follow-effective-config config)))
                    (if (member mode '(:after-follow-config-rename :after-follow-config-directory-fsync
                                       :cancel-after-rename :cancel-after-sync))
                        (ok (eql 19 known))
                        (ok (null known))))
                  (ok (= 19 (pg::physical-promotion-timeline-floor pg::*physical-recovery-state*)))
                  (if (member mode '(:before-follow-config-rename :cancel-before))
                      (progn
                        (sb-thread:with-mutex (pg::*physical-follow-command-lock*)
                          (pg::physical-follow-quiesce-runtime))
                        (let ((pending (call-with-promotion-exclusion
                                        (lambda () (pg::physical-promotion-publish-intent)))))
                          (ok (= 20 (getf pending :promotion-child)))
                          (ok (= 19 (getf (pg::physical-follow-controller-state
                                           (pg::physical-follow-read-config)) :known-timeline)))))
                      (let* ((retry (pg::make-physical-follow-operation :runtime runtime))
                             (pg::*physical-follow-operation* retry))
                        (pg::physical-follow-operation-initial-config retry)
                        (pg::physical-follow-operation-remember-source retry 19)
                        (ok (= 19 (getf (pg::physical-follow-controller-state
                                         (pg::physical-follow-read-config)) :known-timeline))))))
             (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry))))))
       :applied 152 :system-id 42)))

(deftest follow-retarget-apis-return-the-not-attached-result
    (let* ((result '(:not-attached :reason :timeline-history-unavailable))
           (operation (pg::make-physical-follow-operation
                       :result result
                       :thread (sb-thread:make-thread (lambda () nil) :name "follow-result-fixture")))
           (names '(pg::physical-follow-ensure-attachment-state
                    pg::physical-follow-controller-start-worker pg::physical-follow-start-operation))
           (saved (mapcar (lambda (name) (cons name (symbol-function name))) names)))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-follow-ensure-attachment-state) (lambda () :ready)
                   (symbol-function 'pg::physical-follow-controller-start-worker)
                   (lambda (&rest args) (declare (ignore args)) nil)
                   (symbol-function 'pg::physical-follow-start-operation)
                   (lambda (&rest args) (declare (ignore args)) operation))
             (ok (equal result (pg::physical-follow-retarget "127.0.0.1" 1 "result")))
             (setf (pg::physical-follow-operation-thread operation)
                   (sb-thread:make-thread (lambda () nil) :name "follow-libpq-result-fixture"))
             (ok (equal result (pg::physical-follow-retarget-conninfo
                                "host=127.0.0.1 port=1" :prefix "result" :fallback "test"))))
        (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry))))))

(deftest cancelling-an-unavailable-fixed-route-does-not-poison-recovery
    (dolist (automatic '(nil t))
      (call-with-promotion-fixture
       (lambda (root store)
         (declare (ignore root))
         (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
         (let* ((policy (pg::physical-recovery-resolve-timeline-policy
                         pg::*physical-recovery-state* store nil :current))
                (operation (pg::make-physical-follow-operation
                            :host "127.0.0.1" :port 5433 :prefix "cancel_route"
                            :context (list :automatic-p automatic)))
                (pg::*physical-follow-operation* operation)
                (pg::*physical-follow-controller-blocked-p* nil)
                (pg::*physical-follow-controller-stopping-p* nil)
                (pg::*physical-follow-auto-error* nil)
                (config '(1 "127.0.0.1" 5432 "old_bootstrap"))
                (names '(pg::physical-follow-operation-connect pg::physical-follow-client-identity
                         pg::pg-client-native-history pg::physical-follow-operation-not-attached))
                (saved (mapcar (lambda (name) (cons name (symbol-function name))) names))
                (handled 0))
           (setf (getf pg::*physical-recovery-state* :timeline-policy) policy)
           (follow-controller-test-advance store)
           (pg::physical-follow-save-config config)
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-follow-operation-connect)
                        (lambda (op) (declare (ignore op)) nil)
                        (symbol-function 'pg::physical-follow-client-identity)
                        (lambda (client) (declare (ignore client)) (values 42 2))
                        (symbol-function 'pg::pg-client-native-history)
                        (lambda (client timeline)
                          (declare (ignore client timeline))
                          (pg::string->bytes (store-history-text 1 216)))
                        (symbol-function 'pg::physical-follow-operation-not-attached)
                        (lambda (op decision)
                          (incf handled)
                          (setf (pg::physical-follow-operation-cancelled-p op) t)
                          (funcall (cdr (assoc 'pg::physical-follow-operation-not-attached saved)) op decision)))
                  (pg::physical-follow-operation-run operation)
                  (ok (= 1 handled))
                  (ok (typep (pg::physical-follow-operation-error operation)
                             'pg::physical-follow-controller-cancelled))
                  (ok (not pg::*physical-recovery-failed-p*))
                  (ok (equal (append config '(nil (:version 1 :enabled t :preparing nil :cleanup nil
                                                   :known-timeline 2)))
                             (pg::physical-follow-read-config)))
                  (ok (= 224 (pg::physical-store-flushed-lsn store))))
             (dolist (entry saved) (setf (symbol-function (car entry)) (cdr entry))))))
       :applied 152 :system-id 42)))

(deftest cached-child-fences-receipt-before-network-even-with-full-cleanup
    (dolist (paused '(nil t))
      (call-with-cached-child-follow-config
       (lambda (root store active fork)
         (declare (ignore root fork))
         (let* ((policy (pg::physical-recovery-resolve-timeline-policy
                         (pg::physical-recovery-verify-base-state) store nil :current))
                (state (pg::physical-follow-controller-state active))
                (queue (loop for index below pg::+physical-follow-cleanup-capacity+
                             collect (follow-controller-test-entry (format nil "waiting_~d" index))))
                (config nil)
                (pg::*physical-replay-paused-p* paused)
                (operation (pg::make-physical-follow-operation :host "unused" :port 1 :prefix "no_attach"
                                                               :context '(:requested-slot "new_public")))
                (pg::*physical-follow-operation* operation)
                (pg::*physical-follow-controller-blocked-p* nil)
                (pg::*physical-follow-controller-stopping-p* nil)
                (pg::*physical-follow-auto-error* nil)
                (contacts 0)
                (connect (symbol-function 'pg::physical-follow-operation-connect)))
           (setf (getf state :cleanup) queue (getf state :public-slot) "keep_public"
                 config (pg::physical-follow-with-controller active state)
                 (getf pg::*physical-recovery-state* :timeline-policy) policy)
           (pg::physical-follow-save-config config)
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-follow-operation-connect)
                        (lambda (op) (declare (ignore op)) (incf contacts) (error "unexpected network")))
                  (sb-thread:with-mutex (pg::*physical-follow-command-lock*)
                    (pg::physical-follow-launch config))
                  (let* ((runtime pg::*physical-follow-runtime*)
                         (replay (pg::physical-follow-runtime-replay-thread runtime)))
                    (pg::physical-follow-operation-run operation)
                    (ok (null (pg::physical-follow-operation-error operation)))
                    (ok (equal '(:not-attached :reason :timeline-target-reached)
                               (pg::physical-follow-operation-result operation)))
                    (ok (zerop contacts))
                    (ok (eq runtime pg::*physical-follow-runtime*))
                    (ok (eq replay (pg::physical-follow-runtime-replay-thread runtime))))
                  (ok (sb-thread:thread-alive-p (pg::physical-follow-runtime-replay-thread pg::*physical-follow-runtime*)))
                  (ok (null (pg::physical-follow-runtime-receiver-thread pg::*physical-follow-runtime*)))
                  (ok (eql paused pg::*physical-replay-paused-p*))
                  (ok (equal config (pg::physical-follow-read-config)))
                  (ok (not pg::*physical-recovery-failed-p*)))
             (setf (symbol-function 'pg::physical-follow-operation-connect) connect)
             (sb-thread:with-mutex (pg::*physical-follow-command-lock*)
               (pg::physical-follow-quiesce-runtime))))))))
