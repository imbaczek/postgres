;;;; Versioned native recovery state; C DBState semantics, not C disk layout.
(in-package #:pg-physical-tests)

(defun legacy-recovery-control (bytes)
  (let ((legacy (make-array 60 :element-type '(unsigned-byte 8) :initial-element 0)))
    (replace legacy bytes :end1 56 :end2 56)
    (replace legacy #(80 71 82 83 84 65 84 69))
    (pg::wal-set-u32 legacy 56 (pg::wal-crc32 legacy))
    legacy))

(defun sample-resource-fact (&optional (connections 100) (lsn 64))
  (list :resource-parameters (list connections 8 10 0 128) :resource-lsn lsn :resource-timeline 1))

(deftest recovery-storage-refuses-retired-wal-before-installing-runtime-state
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*catalog* nil)
             (pg::*clog-stream* nil)
             (pg::*physical-receive-store* nil)
             (pg::*wal-output-stream* nil)
             (pg::*wal-ready* nil)
             (pg::*relation-streams* (make-hash-table))
             (pg::*physical-recovery-state* (list :phase 2 :wal-namespace :legacy))
             (incarnation pg::*wal-storage-incarnation*)
             (legacy (merge-pathnames "pg_wal/0000000000000063.wal" root)))
        (flet ((refuses-namespace ()
                 (handler-case (progn (pg::physical-recovery-open-storage) nil)
                   (error (condition) (search "timeline-qualified WAL" (princ-to-string condition))))))
          (ok (refuses-namespace))
          (setf (getf pg::*physical-recovery-state* :wal-namespace) :timeline)
          (pg::wal-atomic-write-bytes legacy #(1 2 3))
          (ok (refuses-namespace)))
        (ok (eq incarnation pg::*wal-storage-incarnation*))
        (ok (not pg::*wal-ready*))
        (ok (not (probe-file (merge-pathnames "base/" root))))
        (ok (equalp #(1 2 3) (pg::recovery-read-bytes legacy))))))

(deftest managed-worker-real-thread-holds-its-slot-through-completion
    (let ((pg::*managed-worker-registration-closed-p* nil)
          (pg::*managed-worker-slots* (make-array 1 :initial-element nil))
          (pg::*installed-resource-parameters* (pg::make-resource-parameters 100 1 10 0 128))
          (entered (sb-thread:make-semaphore)) (release (sb-thread:make-semaphore)))
      (let ((handle (pg::managed-worker-register
                     (lambda () (sb-thread:signal-semaphore entered)
                       (sb-thread:wait-on-semaphore release)))))
        (unwind-protect
             (progn
               (ok (eq handle (pg::managed-worker-start handle)))
               (ok (sb-thread:wait-on-semaphore entered :timeout 5))
               (ok (eq :running (pg::managed-worker-status handle)))
               (ok (null (pg::managed-worker-register (lambda () :overflow)))))
          (sb-thread:signal-semaphore release)
          (ok (pg::managed-worker-wait handle :timeout 5)))
        (ok (eq :stopped (pg::managed-worker-status handle)))
        (ok (every #'null pg::*managed-worker-slots*)))))

(deftest managed-worker-launch-failures-do-not-run-or-release-a-live-job-early
    (dolist (point '(:before-gate-create :before-thread-create :after-thread-create))
      (let ((pg::*managed-worker-registration-closed-p* nil)
            (pg::*managed-worker-slots* (make-array 1 :initial-element nil))
            (pg::*installed-resource-parameters* (pg::make-resource-parameters 100 1 10 0 128))
            (ran nil))
        (let ((handle (pg::managed-worker-register (lambda () (setf ran t)))))
          (let ((pg::*managed-worker-test-hook*
                  (lambda (at) (when (eq point at) (error "owned worker launch failure")))))
            (ok (intake-fails-p (lambda () (pg::managed-worker-start handle)))))
          (ok (pg::managed-worker-wait handle :timeout 5))
          (ok (not ran))
          (ok (every #'null pg::*managed-worker-slots*))))))

(deftest managed-worker-error-and-cooperative-stop-release-capacity
    (let ((pg::*managed-worker-registration-closed-p* nil)
          (pg::*managed-worker-slots* (make-array 1 :initial-element nil))
          (pg::*installed-resource-parameters* (pg::make-resource-parameters 100 1 10 0 128)))
      (let ((handle (pg::managed-worker-register (lambda () (error "owned job error")))))
        (pg::managed-worker-start handle)
        (ok (pg::managed-worker-wait handle :timeout 5)))
      (let* ((entered (sb-thread:make-semaphore))
             (handle (pg::managed-worker-register
                      (lambda ()
                        (sb-thread:signal-semaphore entered)
                        (loop until (pg::managed-worker-stop-requested-p) do (sleep 0.001))))))
        (unwind-protect
             (progn
               (pg::managed-worker-start handle)
               (ok (sb-thread:wait-on-semaphore entered :timeout 5)))
          (pg::managed-worker-request-stop handle)
          (ok (pg::managed-worker-wait handle :timeout 5)))
        (ok (every #'null pg::*managed-worker-slots*)))))

(deftest managed-worker-reservations-count-before-start-and-reject-stale-handles
    (let ((pg::*managed-worker-registration-closed-p* nil)
          (pg::*managed-worker-slots* (make-array 1 :initial-element nil))
          (pg::*managed-worker-generation* 0)
          (pg::*installed-resource-parameters* (pg::make-resource-parameters 100 1 10 0 128)))
      (let ((first (pg::managed-worker-register (lambda () :done))))
        (ok (eq :registered (pg::managed-worker-status first)))
        (ok (null (pg::managed-worker-register (lambda () :overflow))))
        (ok (pg::managed-worker-request-stop first))
        (let ((second (pg::managed-worker-register (lambda () :new))))
          (ok (= (pg::managed-worker-handle-slot first) (pg::managed-worker-handle-slot second)))
          (ok (/= (pg::managed-worker-handle-generation first)
                  (pg::managed-worker-handle-generation second)))
          (ok (eq :stopped (pg::managed-worker-status first)))
          (ok (not (pg::managed-worker-request-stop first)))
          (ok (eq :registered (pg::managed-worker-status second)))
          (ok (pg::managed-worker-request-stop second))
          (ok (every #'null pg::*managed-worker-slots*))))))

(deftest managed-worker-zero-capacity-and-unsupported-options-do-not-reserve
    (let ((pg::*managed-worker-registration-closed-p* nil)
          (pg::*managed-worker-slots* (make-array 0))
          (pg::*managed-worker-generation* 0)
          (pg::*installed-resource-parameters* (pg::make-resource-parameters 100 0 10 0 128)))
      (ok (null (pg::managed-worker-register (lambda () :disabled))))
      (dolist (options '((:parallel t) (:database "postgres") (:restart :always)))
        (ok (intake-fails-p
             (lambda () (apply #'pg::managed-worker-register (lambda () :unsupported) options)))))
      (ok (zerop pg::*managed-worker-generation*))))

(deftest managed-worker-cancelled-registration-releases-reservation
    (let ((pg::*managed-worker-slots* (make-array 1 :initial-element nil))
          (pg::*managed-worker-registration-closed-p* nil)
          (pg::*installed-resource-parameters* (pg::make-resource-parameters 100 1 10 0 128))
          (pg::*managed-worker-test-hook*
            (lambda (stage)
              (when (eq stage :after-registration) (error "cancel registration"))))
          (ran nil))
      (ok (intake-fails-p
           (lambda () (pg::start-managed-background-worker (lambda () (setf ran t))))))
      (ok (not ran))
      (ok (every #'null pg::*managed-worker-slots*))))

(deftest managed-worker-shutdown-closes-registration-and-releases-reservations
    (let ((pg::*managed-worker-slots* (make-array 1 :initial-element nil))
          (pg::*managed-worker-registration-closed-p* nil)
          (pg::*installed-resource-parameters* (pg::make-resource-parameters 100 1 10 0 128)))
      (let ((handle (pg::managed-worker-register (lambda () :unused))))
        (ok handle)
        (ok (equal (list handle) (pg::managed-worker-request-shutdown)))
        (ok (eq :stopped (pg::managed-worker-status handle)))
        (ok (pg::managed-worker-wait handle :timeout 0))
        (ok (null (pg::managed-worker-register (lambda () :closed))))
        (ok (every #'null pg::*managed-worker-slots*)))))

(deftest managed-worker-shutdown-waits-for-cooperative-user-code
    (let ((pg::*managed-worker-slots* (make-array 1 :initial-element nil))
          (pg::*managed-worker-registration-closed-p* nil)
          (pg::*installed-resource-parameters* (pg::make-resource-parameters 100 1 10 0 128))
          (entered (sb-thread:make-semaphore))
          (finished (sb-thread:make-semaphore)))
      (let ((handle
              (pg::start-managed-background-worker
               (lambda ()
                 (unwind-protect
                      (progn
                        (sb-thread:signal-semaphore entered)
                        (loop until (pg::managed-worker-stop-requested-p) do (sleep 0.001)))
                   (sb-thread:signal-semaphore finished))))))
        (unwind-protect
             (progn
               (ok (sb-thread:wait-on-semaphore entered :timeout 5))
               (pg::managed-worker-shutdown)
               (ok (sb-thread:wait-on-semaphore finished :timeout 0.001))
               (ok (eq :stopped (pg::managed-worker-status handle)))
               (ok (null (pg::start-managed-background-worker (lambda () :closed)))))
          (pg::managed-worker-request-stop handle)
          (ok (pg::managed-worker-wait handle :timeout 5))))))

(deftest managed-worker-timeout-releases-capacity
    (let ((pg::*managed-worker-slots* (make-array 1 :initial-element nil))
          (pg::*managed-worker-registration-closed-p* nil)
          (pg::*installed-resource-parameters* (pg::make-resource-parameters 100 1 10 0 128)))
      (let ((handle (pg::start-managed-background-worker
                     (lambda () (error 'sb-ext:timeout)))))
        (ok handle)
        (ok (pg::managed-worker-wait handle :timeout 5))
        (ok (eq :stopped (pg::managed-worker-status handle)))
        (ok (every #'null pg::*managed-worker-slots*)))))

(deftest cold-resource-readiness-requires-proof-after-reconstruction
    (let* ((fact (list :resource-parameters (list 100 8 10 0 64)
                       :resource-lsn 192 :resource-timeline 1))
           (pg::*installed-resource-parameters* (pg::make-resource-parameters 100 8 10 0 64))
           (pg::*enable-hot-standby* t)
           (pg::*last-replay-lsn* 192)
           (pg::*physical-recovery-state*
             (list :timeline 1 :replay-timeline 1 :required-applied 192 :required-timeline 1
                   :source-resource-fact fact :required-resource-fact fact)))
      (ok (eq :ready (pg::physical-recovery-check-resource-readiness)))
      (dolist (values '((101 8 10 0 64) (100 9 10 0 64) (100 8 11 0 64)
                        (100 8 10 1 64) (100 8 10 0 65)))
        (setf (getf fact :resource-parameters) (copy-list values))
        (ok (equal "22023" (recovery-state-of #'pg::physical-recovery-check-resource-readiness))))
      (setf (getf pg::*physical-recovery-state* :source-resource-fact) nil
            (getf pg::*physical-recovery-state* :required-resource-fact) nil)
      (ok (equal "22023" (recovery-state-of #'pg::physical-recovery-check-resource-readiness)))
      (let ((pg::*enable-hot-standby* nil))
        (ok (eq :disabled (pg::physical-recovery-check-resource-readiness))))))

(deftest resource-pause-resume-requests-shutdown-without-clearing-the-latch
    (let ((pg::*physical-recovery-state* (list :phase 2))
          (pg::*physical-recovery-failed-p* nil)
          (pg::*physical-shutdown-state* nil)
          (pg::*physical-promotion-stopping-p* nil)
          (pg::*physical-resource-pause* (list :fact nil :shortfalls nil :resume-requested nil))
          (pg::*physical-replay-paused-p* nil)
          (pg::*pm-requested-mode* 0))
      (ok (pg::eval-func "pg_is_wal_replay_paused" nil))
      (ok (string= "paused" (pg::eval-func "pg_get_wal_replay_pause_state" nil)))
      (ok (equal "22023" (recovery-state-of #'pg::check-physical-resource-promotion)))
      (pg::eval-func "pg_wal_replay_resume" nil)
      (ok (= pg::+fast-shutdown+ pg::*pm-requested-mode*))
      (ok (getf pg::*physical-resource-pause* :resume-requested))
      (ok (pg::eval-func "pg_is_wal_replay_paused" nil))
      (ok (not pg::*physical-recovery-failed-p*))
      (ok (not pg::*physical-replay-paused-p*))))

(deftest startup-resource-capacity-installs-one-consistent-tuple-and-lock-pool
    (let ((settings (pg::startup-default-settings "/tmp/resource-capacity-test/"))
          (pg::*installed-resource-parameters* nil)
          (pg::*managed-worker-slots* nil)
          (pg::*managed-worker-registration-closed-p* nil)
          (pg::*relation-lock-object-limit* nil)
          (pg::*relation-lock-owner-limit* nil))
      (let ((installed (pg::startup-install-resource-capacity settings)))
        (ok (equal '(100 8 10 0 128) (pg::resource-parameters-values installed)))
        (progn
          (ok (= 8 (length pg::*managed-worker-slots*)))
          (ok (every #'null pg::*managed-worker-slots*))
          (ok (not pg::*managed-worker-registration-closed-p*)))
        (ok (= 17408 pg::*relation-lock-object-limit*))
        (ok (= 34816 pg::*relation-lock-owner-limit*))
        (ok (intake-fails-p (lambda () (pg::startup-install-resource-capacity settings))))
        (ok (eq installed pg::*installed-resource-parameters*))
        (ok (= 17408 pg::*relation-lock-object-limit*))
        (ok (= 34816 pg::*relation-lock-owner-limit*)))))

(deftest resource-recovery-admission-requires-known-adequate-facts-only-for-hot-standby
    (let* ((local (pg::make-resource-parameters 100 8 10 0 64))
           (fact (list :resource-parameters (list 100 8 10 0 64)
                       :resource-lsn 192 :resource-timeline 1)))
      (ok (eq :disabled (pg::resource-recovery-admission local nil nil)))
      (ok (eq :unknown (pg::resource-recovery-admission local nil t)))
      (ok (eq :ready (pg::resource-recovery-admission local fact t)))
      (setf (first (getf fact :resource-parameters)) 200)
      (multiple-value-bind (decision shortfalls)
          (pg::resource-recovery-admission local fact t)
        (ok (eq :insufficient decision))
        (ok (equal (pg::resource-parameters-shortfalls
                    local (pg::make-resource-parameters 200 8 10 0 64))
                   shortfalls)))
      (ok (eq :disabled (pg::resource-recovery-admission local fact nil)))
      (setf (first (getf fact :resource-parameters)) 50)
      (ok (eq :ready (pg::resource-recovery-admission local fact t)))))

(deftest recovery-control-resources-roundtrip-all-current-layouts
    (dolist (pending '(nil t))
      (dolist (selected '(nil t))
        (dolist (retained (if pending '(nil t) '(nil)))
          (dolist (known '(nil t))
            (let* ((fact (when known (sample-resource-fact)))
                   (arguments (append
                               (when selected '(:applied-timeline 2 :history-target 2 :history-digest 99))
                               (when pending '(:promotion-child 3 :promotion-generation 7
                                               :promotion-source-namespace :timeline))
                               (when retained '(:retained-reference
                                                (:root-id 9 :base-timeline 1 :base 32
                                                 :manifest-digest 456 :end 256 :end-digest 8)))))
                   (bytes (apply #'pg::physical-recovery-control-image
                                 (if pending 3 2) 123 1 456 32 256 1003
                                 :state-time 0 :resource-fact fact arguments))
                   (decoded (pg::physical-recovery-decode-control bytes)))
              (ok (= (+ (if pending 88 72) (if selected 16 0)
                        (if retained 44 0) (if known 48 0)) (length bytes)))
              (ok (equal fact (getf decoded :resource-fact)))
              (when fact
                (setf (first (getf (getf decoded :resource-fact) :resource-parameters)) 101)
                (ok (= 100 (first (getf fact :resource-parameters))))
                (ok (equal fact (getf (pg::physical-recovery-decode-control bytes) :resource-fact))))))))))

(deftest recovery-control-resources-reject-malformed-or-future-facts
    (dolist (change '((:resource-parameters nil) (:resource-parameters (100 8 10 0 9))
                      (:resource-lsn 0) (:resource-lsn 257) (:resource-timeline 0) (:resource-timeline 2)))
      (let ((fact (sample-resource-fact)))
        (setf (getf fact (first change)) (second change))
        (ok (intake-fails-p
             (lambda () (pg::physical-recovery-control-image 2 123 1 456 32 256 1003 :resource-fact fact))))))
  (let ((original (pg::physical-recovery-control-image
                   2 123 1 456 32 256 1003 :resource-fact (sample-resource-fact))))
    (dolist (offset '(68 96 112))
      (let ((bytes (copy-seq original)))
        (setf (aref bytes offset) (logxor 1 (aref bytes offset)))
        (pg::wal-set-u32 bytes 116 0)
        (pg::wal-set-u32 bytes 116 (pg::wal-crc32 bytes))
        (ok (intake-fails-p (lambda () (pg::physical-recovery-decode-control bytes))))))))

(deftest recovery-resource-frontier-keeps-required-facts-while-reconstructing-an-older-seed
    (let* ((old (sample-resource-fact 100 64)) (required (sample-resource-fact 50 192))
                                               (state (list :timeline 1 :replay-timeline 1 :required-applied 256 :required-timeline 1
                                                            :source-resource-fact old :required-resource-fact required)))
      (ok (equal (list 256 1 required nil nil)
                 (multiple-value-list (pg::physical-recovery-control-frontier state 128))))
      (ok (intake-fails-p (lambda () (pg::physical-recovery-control-frontier state 256))))
      (setf (getf state :source-resource-fact) (copy-tree required))
      (ok (equal (list 256 1 required nil nil)
                 (multiple-value-list (pg::physical-recovery-control-frontier state 256))))
      (let ((decreased (sample-resource-fact 25 320)))
        (setf (getf state :source-resource-fact) decreased)
        (ok (equal (list 384 1 decreased nil nil)
                   (multiple-value-list (pg::physical-recovery-control-frontier state 384)))))))

(deftest recovery-control-publishes-required-position-and-fact-in-one-image
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root) (pg::*physical-recovery-state* nil)
                                 (pg::*physical-recovery-failed-p* nil)
                                 (required (sample-resource-fact 50 192))
                                 (state (list :phase 2 :system-id 123 :timeline 1 :manifest-digest 456 :checkpoint 32
                                              :required-applied 256 :required-timeline 1 :observed-next-xid 1003
                                              :source-resource-fact (sample-resource-fact 100 64)
                                              :required-resource-fact required))
                                 (after (pg::physical-recovery-write-control state 2 128 1003))
                                 (disk (pg::physical-recovery-read-control root)))
        (ok (= 256 (getf disk :applied)))
        (ok (equal required (getf disk :resource-fact) ))
        (ok (equal required (getf after :required-resource-fact)))
        (ok (not (eq required (getf after :required-resource-fact))))
        (let* ((before (pg::recovery-read-bytes (pg::physical-recovery-control-path root)))
               (pg::*physical-recovery-control-test-hook*
                 (lambda (point status)
                   (declare (ignore status))
                   (when (eq point :before-rename) (error "injected resource publication failure")))))
          (setf (getf after :source-resource-fact) (sample-resource-fact 25 320))
          (ok (intake-fails-p (lambda () (pg::physical-recovery-write-control after 2 384 1003))))
          (ok (equal required (getf after :required-resource-fact)))
          (ok (equalp before (pg::recovery-read-bytes (pg::physical-recovery-control-path root))))))))

(cl-spec:defproperty recovery-control-positioned-resource-roundtrip
    ((connections (range integer 1 2000))
     (position (range integer 0 18446744073709551615))
     (pending-bit (range integer 0 1))
     (selected-bit (range integer 0 1)))
  (:about pg::physical-recovery-control-image pg::physical-recovery-decode-control)
  (:trials (:normal 200))
  (let* ((applied (+ 256 (mod position 18446744073709551360)))
         (fact (sample-resource-fact connections (- applied 64)))
         (pending (= pending-bit 1))
         (arguments (append (when (= selected-bit 1)
                              '(:applied-timeline 2 :history-target 2 :history-digest 99))
                            (when pending
                              '(:promotion-child 3 :promotion-generation 7
                                :promotion-source-namespace :timeline))))
         (bytes (apply #'pg::physical-recovery-control-image
                       (if pending 3 2) 123 1 456 32 applied 1003 :resource-fact fact arguments))
         (decoded (pg::physical-recovery-decode-control bytes)))
    (and (= applied (getf decoded :applied)) (equal fact (getf decoded :resource-fact)))))

(deftest generated-recovery-control-positioned-resources-roundtrip
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'recovery-control-positioned-resource-roundtrip :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))
      (ok (= 200 (getf data :trials)))))

(defun physical-resource-test-record (connections start)
  (let ((payload (pg::wal-encode-resource-parameters
                  (pg::make-resource-parameters connections 8 10 0 128))))
    (pg::make-wal-record :version pg::+wal-version+ :type 16 :xid 0 :start start :end (+ start 64) :payload payload)))

(deftest resource-replay-transition-replaces-tuples-without-publishing-received-facts
    (let* ((history (pg::timeline-parse-history 1 ""))
           (old (sample-resource-fact 100 64))
           (pg::*physical-recovery-state* (list :source-resource-fact old))
           (increase (pg::physical-resource-fact-next old (physical-resource-test-record 200 128) 1 history))
           (decrease (pg::physical-resource-fact-next increase (physical-resource-test-record 50 256) 1 history)))
      (ok (equal (sample-resource-fact 200 192) increase))
      (ok (equal (sample-resource-fact 50 320) decrease))
      (ok (equal old (getf pg::*physical-recovery-state* :source-resource-fact)))
      (ok (equal old (sample-resource-fact 100 64)))
      (ok (intake-fails-p
           (lambda () (pg::physical-resource-fact-next decrease (physical-resource-test-record 200 128) 1 history))))
      (ok (intake-fails-p
           (lambda () (pg::physical-resource-fact-next old (physical-resource-test-record 200 128) 2 history))))))

(deftest resource-replay-checkpoint-anchor-must-agree-with-the-applied-fact
    (let* ((fact (sample-resource-fact 50 320))
           (snapshot (append '(:version 2 :start 384 :end 552 :redo 384 :next-xid 3
                               :xid-reserved-through 2 :next-oid nil :time 0
                               :timeline 1 :prev-timeline 1 :oldest-active-xid 0)
                             (copy-tree fact)))
           (record (pg::make-wal-record :version pg::+wal-version+ :type 4 :xid 0 :start 384 :end 552
                                        :payload (pg::wal-encode-checkpoint-snapshot snapshot)))
           (history (pg::timeline-parse-history 1 "")))
      (ok (equal fact (pg::physical-resource-fact-next nil record 1 history)))
      (ok (equal fact (pg::physical-resource-fact-next fact record 1 history)))
      (ok (intake-fails-p
           (lambda () (pg::physical-resource-fact-next (sample-resource-fact 200 192) record 1 history))))
      (let ((copied (pg::physical-resource-fact-next fact record 1 history)))
        (setf (first (getf copied :resource-parameters)) 51)
        (ok (= 50 (first (getf fact :resource-parameters)))))))

(deftest resource-replay-carries-parent-facts-across-the-selected-child
    (let* ((fact (sample-resource-fact 100 64))
           (history (pg::timeline-parse-history 2 (format nil "1~c0/00000080~cchild~%" #\Tab #\Tab)))
           (record (pg::make-wal-record :version pg::+wal-version+ :type 6 :xid 0 :start 184 :end 216
                                        :payload (empty-octets))))
      (ok (equal fact (pg::physical-resource-fact-next fact record 2 history)))
      (ok (null (pg::physical-resource-fact-next nil record 2 history)))))

(deftest recovery-control-v3-roundtrips-and-rejects-retired-layouts
    (dolist (phase '(1 2))
      (dolist (state '(2 5))
        (let* ((applied (if (= phase 1) 32 96))
               (bytes (pg::physical-recovery-control-image
                       phase 123 1 456 32 applied 1003 :db-state state :state-time 123456))
               (control (pg::physical-recovery-decode-control bytes))
               (v2 (copy-seq bytes)))
          (ok (= 72 (length bytes)))
          (ok (= 3 (getf control :control-version)))
          (ok (= phase (getf control :phase)))
          (ok (= state (getf control :db-state)))
          (ok (= 123456 (getf control :state-time)))
          (ok (= applied (getf control :applied)))
          (ok (= 1003 (getf control :next-xid)))
          (setf (aref v2 7) (char-code #\2))
          (pg::wal-set-u32 v2 68 0)
          (pg::wal-set-u32 v2 68 (pg::wal-crc32 v2))
          (ok (signals (pg::physical-recovery-decode-control v2) 'error))
          (ok (signals (pg::physical-recovery-decode-control (legacy-recovery-control bytes)) 'error))))))

(deftest recovery-control-v3-rejects-ambiguous-exhaustion-flags
    (dolist (mutation '(hidden-value missing-flag unknown-phase-bit))
      (let ((bytes (pg::physical-recovery-control-image
                    2 123 1 456 32 96 18446744073709551616)))
        (ecase mutation
          (hidden-value (pg::wal-set-u64 bytes 48 3))
          (missing-flag (pg::wal-set-u32 bytes 8 2))
          (unknown-phase-bit (pg::wal-set-u32 bytes 8 #xc0000002)))
        (pg::wal-set-u32 bytes 68 0)
        (pg::wal-set-u32 bytes 68 (pg::wal-crc32 bytes))
        (ok (handler-case (progn (pg::physical-recovery-decode-control bytes) nil)
              (error () t))))))

(deftest recovery-control-rejects-invalid-state-and-corruption
    (dolist (arguments '((0 123 1 0 32 32 1003 :db-state 2)
                         (1 123 1 456 32 32 1003 :db-state 6)
                         (2 123 1 456 32 96 1003 :state-time -9223372036854775809)
                         (2 123 1 456 32 96 1003 :state-time 9223372036854775808)))
      (ok (intake-fails-p (lambda () (apply #'pg::physical-recovery-control-image arguments)))))
  (let ((bytes (pg::physical-recovery-control-image 2 123 1 456 32 96 1003 :state-time 1)))
    (loop for offset below (length bytes)
          do (let ((bad (copy-seq bytes)))
               (setf (aref bad offset) (logxor 1 (aref bad offset)))
               (ok (intake-fails-p (lambda () (pg::physical-recovery-decode-control bad))))))
    ;; Even a CRC-valid unsupported primary state is not a recovery control.
    (pg::wal-set-u32 bytes 56 6)
    (pg::wal-set-u32 bytes 68 0)
    (pg::wal-set-u32 bytes 68 (pg::wal-crc32 bytes))
    (ok (intake-fails-p (lambda () (pg::physical-recovery-decode-control bytes))))))

(cl-spec:defproperty recovery-control-roundtrip-preserves-clean-and-active-state
    ((identifier (range integer 0 18446744073709551615))
     (position (range integer 0 18446744073709551615))
     (time (range integer -9223372036854775808 9223372036854775807))
     (state-bit (range integer 0 1)))
  (:about pg::physical-recovery-decode-control)
  (:trials (:normal 200))
  (let* ((applied (+ 32 (mod position 18446744073709551584)))
         (next-xid (+ 3 (mod position 18446744073709551613)))
         (state (if (zerop state-bit) 2 5))
         (bytes (pg::physical-recovery-control-image
                 2 identifier 1 identifier 32 applied next-xid
                 :db-state state :state-time time))
         (decoded (pg::physical-recovery-decode-control bytes)))
    (and (= identifier (getf decoded :system-id) (getf decoded :manifest-digest))
         (= applied (getf decoded :applied))
         (= next-xid (getf decoded :next-xid))
         (= state (getf decoded :db-state))
         (= time (getf decoded :state-time)))))

(deftest generated-recovery-control-roundtrips
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property
                  'recovery-control-roundtrip-preserves-clean-and-active-state :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest recovery-control-state-transitions-never-lower-progress
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (state (list :phase 2 :system-id 123 :timeline 1 :manifest-digest 456
                          :checkpoint 32 :required-applied 256 :observed-next-xid 100))
             (pg::*physical-recovery-state* state))
        (pg::physical-recovery-write-control state 2 256 100 :db-state 2)
        (ok (= 2 (getf (pg::physical-recovery-read-control root) :db-state)))
        (pg::physical-recovery-save-progress 128 80)
        (let ((control (pg::physical-recovery-read-control root)))
          (ok (= 5 (getf control :db-state)))
          (ok (= 256 (getf control :applied)))
          (ok (= 100 (getf control :next-xid))))
        (ok (= 5 (getf pg::*physical-recovery-state* :db-state))))))

(deftest recovery-control-returned-phase-matches-durable-transition
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (before (list :phase 1 :system-id 123 :timeline 1 :manifest-digest 456
                           :checkpoint 32 :required-applied 32 :observed-next-xid 100))
             (after (pg::physical-recovery-write-control before 2 96 100)))
        (ok (= 1 (getf before :phase)))
        (ok (null (getf before :db-state)))
        (ok (= 2 (getf after :phase)))
        (ok (= 5 (getf after :db-state)))
        (ok (= 2 (getf (pg::physical-recovery-read-control root) :phase))))))

(deftest recovery-control-cannot-mark-incomplete-reconstruction-clean
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (state (list :phase 2 :system-id 123 :timeline 1 :manifest-digest 456
                          :checkpoint 32 :required-applied 256 :observed-next-xid 100)))
        (pg::physical-recovery-write-control state 2 96 50)
        (let ((before (pg::recovery-read-bytes (pg::physical-recovery-control-path root))))
          (ok (intake-fails-p
               (lambda () (pg::physical-recovery-write-control state 2 96 50 :db-state 2))))
          (ok (equalp before
                      (pg::recovery-read-bytes (pg::physical-recovery-control-path root)))))
        (ok (= 5 (getf (pg::physical-recovery-read-control root) :db-state))))))

(deftest recovery-control-time-matches-signed-c-pg-time-t
    (dolist (time '(-9223372036854775808 -1 0 1 9223372036854775807))
      (let* ((bytes (pg::physical-recovery-control-image
                     2 123 1 456 32 96 1003 :state-time time))
             (decoded (pg::physical-recovery-decode-control bytes)))
        (ok (= time (getf decoded :state-time)))
        (when (= time -1)
          (ok (every (lambda (byte) (= byte 255)) (subseq bytes 60 68)))))))

(deftest checksum-fork-scan-rejects-corrupted-page
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*catalog* (pg::make-catalog))
             (db (pg::make-database :name "postgres"))
             (node 123)
             (vm (pg::relation-file-path node :visibility))
             (page (pg::page-init (pg::make-page)))
             (path (pg::relation-file-path node)))
        (dolist (name '("base/" "global/" "pg_wal/"))
          (let ((directory (merge-pathnames name root)))
            (ensure-directories-exist (merge-pathnames "dummy" directory))
            (sb-posix:chmod (namestring directory) #o700)))
        (sb-posix:chmod (namestring root) #o700)
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) db
              (gethash "items" (pg::database-tables db))
              (pg::make-pg-class :name "items" :relfilenode node))
        (pg::wal-stamp-page page 100 node 0 :visibility)
        (pg::wal-atomic-write-bytes vm page)
        (sb-posix:chmod (namestring vm) #o600)
        (pg::wal-stamp-page page 99 node 0)
        (pg::wal-atomic-write-bytes path page)
        (sb-posix:chmod (namestring path) #o600)
        (let ((fd (pg::physical-backup-open-directory root)))
          (unwind-protect
               (pg::call-with-physical-backup-image-directory
                fd (lambda (selected)
                     (let ((pg::*pgdata* selected))
                       (ok (= 1 (pg::native-control-verified-checksum-fork node :main 100)))
                       (ok (= 2 (pg::physical-verify-catalog-checksums 100)))
                       ;; Only the visibility fork is beyond this end position.
                       (ok (signals (pg::physical-verify-catalog-checksums 99)))
                       (setf (aref page 100) (logxor (aref page 100) 1))
                       (pg::wal-atomic-write-bytes path page)
                       (sb-posix:chmod (namestring path) #o600)
                       (ok (signals (pg::native-control-verified-checksum-fork node :main 100))))))
            (sb-posix:close fd))))))
