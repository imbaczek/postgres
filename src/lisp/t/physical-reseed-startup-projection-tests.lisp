;;;; physical-reseed-startup-projection-tests.lisp -- Startup namespace and receipt projection checks.

(in-package #:pg-physical-tests)

(defun reseed-startup-projection-fixture (offset)
  (let* ((roles '(:root :incoming :quarantine :base :global :wal :workspace :staged :saved :receive))
         (descriptors (loop for role in roles for fd from offset collect (cons role fd)))
         (row (list (copy-seq "follow.active") 1 7 #o100600 1 1000 40 50 60))
         (directories (loop for role in roles for inode from 1
                            collect (cons role (list (copy-seq ".") 1 inode #o40700 2 1000 80 90 100))))
         (image (list (copy-seq "follow.active") (+ offset 7) (copy-seq "follow.active") row)))
    (values descriptors
            (list :prefix 0 :snapshot (list :record (list :generation 1))
                  :install (list :identity (list 1 2 3) :digest 12)
                  :attempt (list :identity (list 4 5 6) :digest 13)
                  :temporary nil :temporary-file nil
                  :pid-file (list :bytes (make-array 2 :element-type '(unsigned-byte 8) :initial-element 1))
                  :layout (list :new (list (copy-list row)) :old nil
                                :images (list image) :active (copy-tree image)
                                :directories directories
                                :names (list :root (list (copy-seq "physical-reseed.follow"))
                                             :saved (list (copy-seq "follow.active"))))))))

(cl-spec:defproperty reseed-retired-projection-keeps-journal-facts
    ((offset (range integer 10 1000)) (mode (range integer 0 2))
                                      (inode (range integer 1 1000000)))
  (:about pg::physical-reseed-follow-retired-startup-projection)
  (:trials (:normal 100))
  (multiple-value-bind (descriptors state) (reseed-startup-projection-fixture offset)
    (multiple-value-bind (follow receipt) (retired-receipt-test-rows mode inode 80)
      (let ((journal (list :geometry (nth mode '(:follow :alias :receipt))
                           :follow follow :receipt receipt :mount 7)))
        (setf (getf state :journal) journal)
        (let ((projection (pg::physical-reseed-follow-retired-startup-projection descriptors state)))
          (and (equal journal (getf projection :journal))
               (progn
                 (incf (getf journal :mount))
                 (not (equal projection
                             (pg::physical-reseed-follow-retired-startup-projection descriptors state))))
               (progn
                 (setf (getf (getf projection :journal) :geometry) :forged)
                 (eq (nth mode '(:follow :alias :receipt)) (getf journal :geometry)))))))))

(deftest generated-reseed-retired-projection-contract
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'reseed-retired-projection-keeps-journal-facts
                                       :seed 174 :profile :normal))))
      (ok (eq :passed (getf data :status)))))

(cl-spec:defproperty reseed-startup-projection-ignores-only-pid-boundary-changes
    ((offset (range integer 10 1000)) (delta (range integer 1 1000)))
  (:about pg::physical-reseed-follow-startup-projection)
  (:trials (:normal 100))
  (multiple-value-bind (before-fds before) (reseed-startup-projection-fixture offset)
    (multiple-value-bind (after-fds after) (reseed-startup-projection-fixture (+ offset delta))
      (let* ((layout (getf after :layout))
             (root (cdr (assoc :root (getf layout :directories)))))
        (setf (seventh root) delta (eighth root) (+ delta 1) (ninth root) (+ delta 2)
              (getf (getf layout :names) :root)
              (append (getf (getf layout :names) :root) (list "postmaster.pid"))
              (getf after :pid-file) nil)
        (let ((left (funcall (symbol-function 'pg::physical-reseed-follow-startup-projection) before-fds before))
              (right (funcall (symbol-function 'pg::physical-reseed-follow-startup-projection) after-fds after)))
          (and (equal left right)
               (progn
                 (incf (getf (getf after :install) :digest))
                 (not (equal left
                             (funcall (symbol-function 'pg::physical-reseed-follow-startup-projection)
                                      after-fds after))))))))))

(deftest generated-reseed-startup-projection-contract
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'reseed-startup-projection-ignores-only-pid-boundary-changes
                                       :seed 148 :profile :normal))))
      (ok (eq :passed (getf data :status)))))

(deftest reseed-startup-projection-preserves-every-stable-evidence-group
    (multiple-value-bind (descriptors state) (reseed-startup-projection-fixture 20)
      (let ((baseline (pg::physical-reseed-follow-startup-projection descriptors state)))
        (dolist (change
                 (list
                  (lambda (copy) (incf (getf copy :prefix)))
                  (lambda (copy) (incf (getf (getf (getf copy :snapshot) :record) :generation)))
                  (lambda (copy) (incf (getf (getf copy :install) :digest)))
                  (lambda (copy) (incf (getf (getf copy :attempt) :digest)))
                  (lambda (copy) (setf (getf copy :temporary) (list :phase :retiring)))
                  (lambda (copy) (setf (getf copy :temporary-file) (list :identity (list 1 2))))
                  (lambda (copy) (incf (second (first (getf (getf copy :layout) :new)))))
                  (lambda (copy) (setf (getf (getf copy :layout) :old) (list "saved")))
                  (lambda (copy) (setf (third (first (getf (getf copy :layout) :images))) "Follow.active"))
                  (lambda (copy) (incf (ninth (fourth (getf (getf copy :layout) :active)))))
                  (lambda (copy) (incf (third (cdr (assoc :root (getf (getf copy :layout) :directories))))))
                  (lambda (copy) (incf (eighth (cdr (assoc :saved (getf (getf copy :layout) :directories))))))
                  (lambda (copy) (push "Postmaster.pid" (getf (getf (getf copy :layout) :names) :root)))
                  (lambda (copy) (push "postmaster.pid" (getf (getf (getf copy :layout) :names) :saved)))))
          (let ((copy (pg::physical-adoption-attempt-value-copy state)))
            (funcall change copy)
            (ok (not (equal baseline (pg::physical-reseed-follow-startup-projection descriptors copy))))))
        (let ((copy (pg::physical-reseed-follow-startup-projection descriptors state)))
          (setf (char (first (getf (getf (getf copy :layout) :names) :root)) 0) #\X
                (getf (getf (getf copy :snapshot) :record) :generation) 99)
          (ok (equal baseline (pg::physical-reseed-follow-startup-projection descriptors state)))))))

(deftest reseed-startup-projection-refuses-unknown-or-ambiguous-parent-fds
    (multiple-value-bind (descriptors state) (reseed-startup-projection-fixture 20)
      (ok (handler-case
              (progn (pg::physical-reseed-follow-startup-projection
                      (remove :staged descriptors :key #'car) state) nil)
            (error () t)))
      (ok (handler-case
              (progn (pg::physical-reseed-follow-startup-projection
                      (acons :other (+ 20 7) descriptors) state) nil)
            (error () t)))))

(deftest reseed-startup-root-borrows-the-local-lock-at-both-boundaries
    (call-with-pid-owner
     (lambda (root)
       (pg::postmaster-remove-pid-file)
       (close pg::*postmaster-data-lock*)
       (setf pg::*postmaster-data-lock* nil pg::*postmaster-start-timestamp* nil)
       (let ((phases nil) (escaped nil) (held-root nil))
         (pg::postmaster-own-data-directory
          "127.0.0.1" 5439
          :startup-observer
          (lambda (lock phase)
            (push phase phases)
            (let ((position (file-position lock)))
              (pg::call-with-physical-reseed-follow-startup-root
               lock
               (lambda (fd verify)
                 (setf held-root fd escaped verify)
                 (ok (funcall verify))
                 (ok (= (sb-posix:stat-ino (sb-posix:fstat fd))
                        (sb-posix:stat-ino (sb-posix:stat root))))
                 (ok (open-stream-p lock))
                 (ok (null pg::*postmaster-data-lock*))))
              (ok (eql position (file-position lock)))
              (ok (handler-case (progn (sb-posix:fstat held-root) nil)
                    (sb-posix:syscall-error () t)))
              (ok (handler-case (progn (funcall escaped) nil)
                    (error () t)))))
          :startup-reconcile (lambda () (ok (open-stream-p pg::*postmaster-data-lock*))))
         (ok (equal (reverse phases) '(:before-pid :owned-pid)))))))

(deftest reseed-startup-root-rechecks-published-state-thread-and-held-lock-fd
    (call-with-pid-owner
     (lambda (root)
       (declare (ignore root))
       (flet ((restart-startup (observer)
                (pg::postmaster-remove-pid-file)
                (when pg::*postmaster-data-lock*
                  (close pg::*postmaster-data-lock*))
                (setf pg::*postmaster-data-lock* nil pg::*postmaster-start-timestamp* nil)
                (pg::postmaster-own-data-directory
                 "127.0.0.1" 5439 :startup-observer observer)))
         (restart-startup
          (lambda (lock phase)
            (declare (ignore phase))
            (pg::call-with-physical-reseed-follow-startup-root
             lock
             (lambda (fd verify)
               (declare (ignore fd))
               (let ((pg::*postmaster-data-lock* lock))
                 (ok (handler-case (progn (funcall verify) nil)
                       (error () t))))
               (let ((pg::*postmaster-pid-directory* nil))
                 (ok (handler-case (progn (funcall verify) nil)
                       (error () t))))
               (ok (sb-thread:join-thread
                    (sb-thread:make-thread
                     (lambda ()
                       (handler-case (progn (funcall verify) nil)
                         (error () t))))))
               (ok (funcall verify))))))
         (let ((first-message nil) (restored-message nil)
                                   (failure-message nil) (revoked-lock nil))
           (handler-case
               (restart-startup
                (lambda (lock phase)
                  (declare (ignore phase))
                  (setf revoked-lock lock)
                  (pg::call-with-physical-reseed-follow-startup-root
                   lock
                   (lambda (fd verify)
                     (declare (ignore fd))
                     (let* ((lock-fd (sb-sys:fd-stream-fd lock))
                            (flags (sb-posix:fcntl lock-fd sb-posix:f-getfd))
                            (backup (sb-posix:dup lock-fd)))
                       (unwind-protect
                            (progn
                              (sb-posix:close lock-fd)
                              (setf first-message
                                    (handler-case (progn (funcall verify) nil)
                                      (error (condition) (princ-to-string condition)))))
                         (sb-posix:dup2 backup lock-fd)
                         (sb-posix:fcntl lock-fd sb-posix:f-setfd flags)
                         (sb-posix:close backup)))
                     (setf restored-message
                           (handler-case (progn (funcall verify) nil)
                             (error (condition) (princ-to-string condition))))))))
             (error (condition) (setf failure-message (princ-to-string condition))))
           (ok (and first-message
                    (search "lost its exclusive directory lock" first-message)))
           (dolist (message (list restored-message failure-message))
             (ok (and message (search "no longer owns its data directory" message))))
           (ok (and revoked-lock (not (open-stream-p revoked-lock))))
           (ok (null pg::*postmaster-data-lock*))
           (let ((phases nil))
             (restart-startup
              (lambda (lock phase)
                (push phase phases)
                (ok (not (eq lock revoked-lock)))
                (pg::call-with-physical-reseed-follow-startup-root
                 lock
                 (lambda (fd verify)
                   (declare (ignore fd))
                   (ok (funcall verify))))))
             (ok (equal (reverse phases) '(:before-pid :owned-pid)))))))))

(deftest reseed-startup-root-closes-only-its-own-fd-on-every-exit
    (call-with-pid-owner
     (lambda (root)
       (declare (ignore root))
       (pg::postmaster-remove-pid-file)
       (close pg::*postmaster-data-lock*)
       (setf pg::*postmaster-data-lock* nil pg::*postmaster-start-timestamp* nil)
       (pg::postmaster-own-data-directory
        "127.0.0.1" 5439
        :startup-observer
        (lambda (lock phase)
          (declare (ignore phase))
          (dolist (mode '(:error :throw :interrupt))
            (let ((root-fd nil) (escaped nil))
              (ok
               (eq :cut
                   (catch 'startup-root-cut
                     (handler-case
                         (pg::call-with-physical-reseed-follow-startup-root
                          lock
                          (lambda (fd verify)
                            (setf root-fd fd escaped verify)
                            (ecase mode
                              (:error (error "startup root cut"))
                              (:throw (throw 'startup-root-cut :cut))
                              (:interrupt
                               (sb-thread:interrupt-thread
                                sb-thread:*current-thread*
                                (lambda () (throw 'startup-root-cut :cut)))))))
                       (error (condition)
                         (if (search "startup root cut" (princ-to-string condition))
                             :cut
                             (error condition)))))))
              (ok (handler-case (progn (sb-posix:fstat root-fd) nil)
                    (sb-posix:syscall-error () t)))
              (ok (handler-case (progn (funcall escaped) nil)
                    (error () t)))
              (ok (open-stream-p lock))
              (ok (sb-posix:fstat (sb-sys:fd-stream-fd lock)))
              (pg::call-with-physical-reseed-follow-startup-root
               lock (lambda (fd verify) (declare (ignore fd)) (ok (funcall verify)))))))))))

(deftest reseed-startup-observation-keeps-the-ordinary-branch-across-pid-creation
    (call-with-pid-owner
     (lambda (root)
       (declare (ignore root))
       (pg::postmaster-remove-pid-file)
       (close pg::*postmaster-data-lock*)
       (setf pg::*postmaster-data-lock* nil pg::*postmaster-start-timestamp* nil)
       (let ((before nil) (after nil))
         (pg::postmaster-own-data-directory
          "127.0.0.1" 5439
          :startup-observer
          (lambda (lock phase)
            (if (eq phase :before-pid)
                (setf before (pg::physical-reseed-follow-startup-observation lock phase))
                (setf after (pg::physical-reseed-follow-startup-observation lock phase before)))))
         (ok (equal before '(:branch :ordinary)))
         (ok (equal before after))
         (ok (pg::postmaster-pid-owned-p))))))

(deftest reseed-retired-receipt-fences-real-startup-before-pid-inspection
    (dolist (kind '(:file :symlink :directory :fifo))
      (with-physical-store-directory (root)
        (call-with-adoption-postmaster-fixture
         root
         (lambda ()
           (let ((pid (merge-pathnames "postmaster.pid" root))
                 (receipt (merge-pathnames "physical-reseed.retired" root))
                 (boundaries nil))
             (with-open-file (stream pid :direction :output :if-exists :error)
               (write-string "opaque old PID bytes" stream))
             (ecase kind
               (:file
                (with-open-file (stream receipt :direction :output :if-exists :error)
                  (write-string "retired receipt" stream))
                (sb-posix:chmod (namestring receipt) #o600))
               (:symlink (sb-posix:symlink "missing" (namestring receipt)))
               (:directory (sb-posix:mkdir (namestring receipt) #o700))
               (:fifo (sb-posix:mkfifo (namestring receipt) #o600)))
             (let ((bytes (lineage-test-bytes pid))
                   (inode (sb-posix:stat-ino (sb-posix:lstat (namestring pid))))
                   (facts (pg::physical-reseed-file-facts (sb-posix:lstat (namestring receipt)))))
               (ok (handler-case
                       (progn
                         (pg::postmaster-own-data-directory
                          "127.0.0.1" 5439
                          :startup-observer
                          (lambda (lock phase)
                            (push phase boundaries)
                            (pg::physical-reseed-follow-startup-observation lock phase)))
                         nil)
                     (error (condition)
                       (search (if (eq kind :file)
                                   "invalid physical backup lease envelope"
                                   "bounded private regular file")
                               (princ-to-string condition)))))
               (ok (equal '(:before-pid) boundaries))
               (ok (equalp bytes (lineage-test-bytes pid)))
               (ok (= inode (sb-posix:stat-ino (sb-posix:lstat (namestring pid)))))
               (ok (equal facts (pg::physical-reseed-file-facts (sb-posix:lstat (namestring receipt)))))
               (ng pg::*postmaster-pid-stream*)
               (ng pg::*postmaster-data-lock*))))))))

(deftest reseed-namespace-guards-preserve-public-name-and-install-only-policy
    (with-physical-store-directory (root)
      (flet ((message-for (function)
               (handler-case (progn (funcall function) nil)
                 (error (condition) (princ-to-string condition)))))
        (ok (null (pg::physical-directory-check-reseed-intent root)))
        (ok (null (pg::physical-directory-check-reseed-follow-intent root)))
        (dolist (name '("physical-reseed.follow" "physical-reseed.follow.tmp" "physical-reseed.retired"
                        "physical-reseed.attempt" "physical-reseed.attempt.tmp"
                        "physical-reseed.install" "physical-reseed.install.tmp"))
          (let ((path (merge-pathnames name root)))
            (unwind-protect
                 (progn
                   (with-open-file (stream path :direction :output :if-exists :error)
                     (write-string "guard fixture" stream))
                   (let ((message (message-for
                                   (lambda () (pg::physical-directory-check-reseed-follow-intent root)))))
                     (ok (if (member name '("physical-reseed.follow" "physical-reseed.follow.tmp"
                                            "physical-reseed.retired") :test #'equal)
                             (and message (search "pending offline reseed follow requires journal reconciliation"
                                                  message))
                             (null message))))
                   (dolist (install-only '(nil t))
                     (let* ((installation (uiop:string-prefix-p "physical-reseed.install" name))
                            (attempt (uiop:string-prefix-p "physical-reseed.attempt" name))
                            (expected (cond
                                        ((and attempt install-only) nil)
                                        (installation "pending offline reseed installation requires journal reconciliation")
                                        (attempt "pending offline reseed requires reconciliation before PID changes")
                                        (t "pending offline reseed follow requires journal reconciliation")))
                            (message (message-for
                                      (lambda ()
                                        (pg::physical-directory-check-reseed-intent root :install-only install-only)))))
                       (ok (if expected (and message (search expected message)) (null message)))
                       (ok (probe-file path)))))
              (when (probe-file path) (delete-file path))))))))

(deftest reseed-namespace-parts-keep-receipt-fenced-while-checking-other-intents
    (with-physical-store-directory (root)
      (let ((receipt (merge-pathnames "physical-reseed.retired" root)))
        (with-open-file (stream receipt :direction :output :if-exists :error)
          (write-string "receipt guard fixture" stream))
        (let ((bytes (lineage-test-bytes receipt))
              (inode (sb-posix:stat-ino (sb-posix:lstat (namestring receipt)))))
          (ok (null (pg::physical-directory-check-reseed-follow-journals root)))
          (ok (null (pg::physical-directory-check-reseed-install-attempt-intent root)))
          (ok (handler-case
                  (progn (pg::physical-directory-check-reseed-intent root) nil)
                (error (condition)
                  (search "pending offline reseed follow requires journal reconciliation"
                          (princ-to-string condition)))))
          (dolist (name '("physical-reseed.attempt" "physical-reseed.attempt.tmp"
                          "physical-reseed.install" "physical-reseed.install.tmp"
                          "physical-reseed.follow" "physical-reseed.follow.tmp"))
            (let ((path (merge-pathnames name root)))
              (unwind-protect
                   (progn
                     (with-open-file (stream path :direction :output :if-exists :error)
                       (write-string "pending intent" stream))
                     (ok (handler-case
                             (progn
                               (pg::physical-directory-check-reseed-follow-journals root)
                               (pg::physical-directory-check-reseed-install-attempt-intent root)
                               nil)
                           (error (condition)
                             (search "pending offline reseed" (princ-to-string condition)))))
                     (ok (equalp bytes (lineage-test-bytes receipt)))
                     (ok (= inode (sb-posix:stat-ino (sb-posix:lstat (namestring receipt))))))
                (when (probe-file path) (delete-file path)))))))))

(deftest reseed-receipt-local-preflight-uses-held-store-without-installing-recovery
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (reset-retired-reader-test-files root record :receipt)
       (call-with-retired-startup-test-context
        root
        (lambda (before after)
          (declare (ignore before))
          (pg::call-with-physical-reseed-follow-retirement-startup-owner
           after
           (lambda (owner)
             (let ((original (symbol-function 'pg::physical-reseed-follow-retirement-check-receive))
                   (captured-store nil) (captured-check nil)
                   (recovery-state pg::*physical-recovery-state*)
                   (receive-store pg::*physical-receive-store*)
                   (wal-ready pg::*wal-ready*))
               (unwind-protect
                    (progn
                      (setf (symbol-function 'pg::physical-reseed-follow-retirement-check-receive)
                            (lambda (descriptors store current base binding check)
                              (setf captured-store store captured-check check)
                              (funcall original descriptors store current base binding check)))
                      (pg::call-with-physical-reseed-follow-retirement-startup-observation
                       owner
                       (lambda (descriptors state verify)
                         (declare (ignore state))
                         (let ((baseline (list (reseed-mapped-test-tree-facts root)
                                               (reseed-mapped-test-tree-facts workspace))))
                           (ok captured-store)
                           (ok captured-check)
                           (ok (pg::physical-reseed-follow-startup-local-state-at
                                descriptors captured-store captured-check))
                           (ok (eq recovery-state pg::*physical-recovery-state*))
                           (ok (eq receive-store pg::*physical-receive-store*))
                           (ok (eq wal-ready pg::*wal-ready*))
                           (ok (reseed-activation-layout-facts-equal-p
                                baseline
                                (list (reseed-mapped-test-tree-facts root)
                                      (reseed-mapped-test-tree-facts workspace))))
                           (ok (funcall verify)))))
                      (ok (handler-case (progn (pg::physical-store-check-live captured-store) nil)
                            (error () t))))
                 (setf (symbol-function 'pg::physical-reseed-follow-retirement-check-receive) original)))))))
       (ok (sb-posix:fstat root-fd)))))
