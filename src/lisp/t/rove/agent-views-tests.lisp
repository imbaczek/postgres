;;;; agent-views-tests.lisp -- Scope, redaction and contention at capture time.

(in-package #:pg)

(defun call-with-agent-recorder (capacity function)
  (let* ((*backend-registry-lock* (sb-thread:make-mutex))
         (*reload-definition-lock* (sb-thread:make-mutex))
         (*backend-registry* (make-hash-table))
         (*backend-admission-classes* (make-hash-table))
         (*backend* (make-backend :pid 101 :thread sb-thread:*current-thread*))
         (*flight-recorder* (new-flight-recorder *backend* 77 capacity nil t :index-only)))
    (setf (gethash 101 *backend-registry*) *backend*
          (gethash *backend* *backend-admission-classes*) :sql)
    (funcall function *flight-recorder*)))

(defun agent-test-frame (number)
  ;; Make publication distinguishable without wall clock sleeps.
  (make-recorded-frame :type #\Q :started most-positive-fixnum
                       :calls (list (cons 'index-only-page-visible-p number)
                                    (cons 'index-scan-heap-page 0)
                                    (cons 'btree-scan-current-values number))))

(cl-spec:defproperty agent-window-preserves-exact-range
    ((capacity (range integer 1 24))
     (before (range integer 0 42))
     (count (range integer 1 18))
     (after (range integer 0 36)))
  (:about agent-flight-view)
  (:trials (:normal 240))
  (call-with-agent-recorder
   capacity
   (lambda (recorder)
     (loop for i from 1 to before
           do (publish-recorded-frame recorder (agent-test-frame i)))
     (let ((window (mark-agent-window 77 101 count)))
       (loop for i from (1+ before) repeat after
             do (publish-recorded-frame recorder (agent-test-frame i)))
       (if (> count (min 16 capacity))
           (null window)
           (and window
                (equal (agent-flight-view window :tuner)
                       (when (<= count after capacity)
                         (format nil "[\"tuner\", [~{~a~^, ~}]]"
                                 (loop for i from (1+ before) repeat count
                                       collect (format nil "[null, ~d, 0, ~d]" i i)))))))))))

(rove:deftest agent-window-limits-and-wrap
    (unit-check-property 'agent-window-preserves-exact-range :seed 3017 :profile :normal))

(rove:deftest agent-window-requires-the-original-target
    (call-with-agent-recorder
     2
     (lambda (recorder)
       (dolist (args '((nil 101 1) (78 101 1) (77 102 1) (77 101 0) (77 101 3)))
         (rove:ok (null (apply #'mark-agent-window args))))
       (let ((window (mark-agent-window 77 101 1)))
         (rove:ok window)
         (rove:ok (null (agent-flight-view window :tuner)))
         (let ((frame (agent-test-frame 9)))
           (setf (recorded-frame-last-signal frame) "23505"
                 (recorded-frame-reported frame) "23505")
           (publish-recorded-frame recorder frame))
         (rove:ok (equal (agent-flight-view window :tuner) "[\"tuner\", [[null, 9, 0, 9]]]"))
         (rove:ok (equal (agent-flight-view window :diagnostician)
                         "[\"diagnostician\", [[\"unique\", \"unique\", false, 0, 0]]]"))
         ;; A recorder ID alone does not grant access to a marked window.
         (rove:ok (null (agent-flight-view 77 :tuner)))
         (rove:ok (null (agent-flight-view window :admin)))
         (let ((*flight-recorder* (new-flight-recorder *backend* 77 2 nil nil)))
           (rove:ok (null (agent-flight-view window :tuner))))
         (setf (gethash 101 *backend-registry*)
               (make-backend :pid 101 :thread sb-thread:*current-thread*))
         (rove:ok (null (mark-agent-window 77 101 1)))
         (rove:ok (null (agent-flight-view window :tuner)))
         (setf (gethash 101 *backend-registry*) *backend*
               (gethash *backend* *backend-admission-classes*) :walsender)
         (rove:ok (null (agent-flight-view window :tuner)))
         (setf (gethash *backend* *backend-admission-classes*) :sql)
         (close-flight-recorder recorder)
         (rove:ok (null (agent-flight-view window :diagnostician)))
         (rove:ok (null (mark-agent-window 77 101 1)))))))

(rove:deftest agent-views-only-export-approved-fields
    (call-with-agent-recorder
     3
     (lambda (recorder)
       (let* ((window (mark-agent-window 77 101 2))
              (usage (make-recorded-resources :cpu 0 :bytes 890123 :commit-wal-bytes 765432))
              (private (agent-test-frame 9)))
         (setf (recorded-frame-last-signal private) "ZA123"
               (recorded-frame-reported private) "57014"
               (recorded-frame-resources private) usage
               (recorded-frame-xid-wait private) internal-time-units-per-second)
         (publish-recorded-frame recorder private)
         (publish-recorded-frame recorder (make-recorded-frame :started most-positive-fixnum
                                                               :resources :busy :unwound t
                                                               :last-signal "22012"))
         (let ((first (agent-flight-view window :diagnostician)))
           (rove:ok (equal first
                           "[\"diagnostician\", [[\"other\", \"cancel\", false, 0, 1000000], [\"division\", \"none\", true, 0, 0]]]"))
           (when first
             (setf (char first 0) #\~)
             (rove:ok (char= #\[ (char (agent-flight-view window :diagnostician) 0)))))
         (rove:ok (equal (agent-flight-view window :tuner)
                         "[\"tuner\", [[0, 9, 0, 9], [null, null, null, null]]]"))
         (rove:ok (not (search "ZA123" (write-to-string window))))
         (rove:ok (equal (recorded-frame-last-signal private) "ZA123"))
         (rove:ok (= (flight-recorder-captured recorder) 2))))))

(rove:deftest agent-window-rejects-dispatch-already-started
    (call-with-agent-recorder
     3
     (lambda (recorder)
       (let ((window (mark-agent-window 77 101 1)))
         (publish-recorded-frame recorder (make-recorded-frame :started 0))
         (publish-recorded-frame recorder (agent-test-frame 2))
         (rove:ok window)
         (rove:ok (null (agent-flight-view window :diagnostician)))))))

(rove:deftest agent-window-declines-contention
    (call-with-agent-recorder
     2
     (lambda (recorder)
       (let ((window (mark-agent-window 77 101 1)))
         (publish-recorded-frame recorder (agent-test-frame 3))
         (dolist (lock (list *reload-definition-lock* *backend-registry-lock*
                             (flight-recorder-lock recorder)))
           (flet ((declines-p ()
                    (and (null (mark-agent-window 77 101 1))
                         (null (agent-flight-view window :tuner)))))
             (rove:ok (sb-thread:with-mutex (lock) (declines-p)))
             (let* ((ready (sb-thread:make-semaphore))
                    (release (sb-thread:make-semaphore))
                    (owner (sb-thread:make-thread
                            (lambda ()
                              (sb-thread:with-mutex (lock)
                                (sb-thread:signal-semaphore ready)
                                (sb-thread:wait-on-semaphore release :timeout 5))))))
               (unwind-protect
                    (progn
                      (rove:ok (sb-thread:wait-on-semaphore ready :timeout 5))
                      (rove:ok (declines-p)))
                 (sb-thread:signal-semaphore release)
                 (rove:ok (sb-thread:join-thread owner)))))
           (rove:ok (agent-flight-view window :tuner))))
       (setf (flight-recorder-triggered recorder) t)
       (rove:ok (null (mark-agent-window 77 101 1))))))

(rove:deftest agent-replay-distinguishes-missing-and-equal-positions
    (let ((*physical-recovery-state* nil) (*last-replay-lsn* nil) (*physical-receive-store* nil)
                                          (*physical-recovery-failed-p* nil))
      (rove:ok (equal (agent-replay-view) "[\"watcher\", [[\"primary\", \"n/a\"]]]"))
      (setf *physical-recovery-state* (list :timeline 1 :receive-lsn 180123 :private "omit me"))
      (dolist (pair '((nil "unknown") (180123 "level") (175222 "pending") (181000 "unknown")))
        (setf *last-replay-lsn* (first pair))
        (rove:ok (equal (agent-replay-view)
                        (format nil "[\"watcher\", [[\"recovery\", \"~a\"]]]" (second pair)))))
      (let ((*physical-recovery-failed-p* t))
        (rove:ok (null (agent-replay-view))))
      (setf (getf *physical-recovery-state* :phase) 3)
      (rove:ok (null (agent-replay-view)))))

(rove:deftest agent-replay-rejects-mixed-samples
    (let* ((*physical-receive-store* nil)
           (*physical-recovery-state* (list :timeline 1 :phase 2 :receive-lsn 100))
           (*last-replay-lsn* 99)
           (*physical-recovery-failed-p* nil)
           (state *physical-recovery-state*)
           (positions (agent-replay-positions state nil)))
      ;; Move the receiver in the existing plist between the two observations.
      (setf (getf state :receive-lsn) 200)
      (rove:ok (null (stable-agent-replay-row state nil positions)))
      (let ((new (agent-replay-positions state nil)))
        (setf *last-replay-lsn* 100)
        (rove:ok (null (stable-agent-replay-row state nil new))))
      (let ((new (agent-replay-positions state nil))
            (*physical-recovery-state* (copy-list state)))
        (rove:ok (null (stable-agent-replay-row state nil new))))
      (let ((*physical-receive-store* :replacement))
        (rove:ok (null (stable-agent-replay-row state nil (agent-replay-positions state nil)))))
      (let ((*physical-recovery-state* (list :timeline 1 :receive-lsn 200 :required-applied 200)))
        (rove:ok (null (agent-replay-view))))
      (setf (getf *physical-recovery-state* :history-target) 2
            *last-replay-lsn* 200)
      (rove:ok (equal (agent-replay-view) "[\"watcher\", [[\"recovery\", \"unknown\"]]]"))))

(rove:deftest agent-replay-compares-positions-on-the-selected-timeline
    (let* ((*physical-recovery-state* (list :timeline 1 :phase 2 :receive-lsn 50))
           (*physical-receive-store* (%make-physical-store :timeline 1))
           (*last-replay-lsn* 50)
           (*physical-recovery-failed-p* nil)
           (positions (agent-replay-positions *physical-recovery-state* *physical-receive-store*))
           (level "[\"watcher\", [[\"recovery\", \"level\"]]]"))
      (rove:ok (equal (agent-replay-view) level))
      ;; Selecting a child changes neither the store's base nor the numeric LSN.
      (setf (physical-store-selection *physical-receive-store*) (list :target 2))
      (rove:ok (null (stable-agent-replay-row *physical-recovery-state* *physical-receive-store*
                                              positions)))
      (rove:ok (equal (agent-replay-view) "[\"watcher\", [[\"recovery\", \"unknown\"]]]"))
      (setf (getf *physical-recovery-state* :replay-timeline) 2)
      (rove:ok (equal (agent-replay-view) level))))
