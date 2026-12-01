;;;; physical-reseed-retired-startup-fence-tests.lisp -- Retirement fences for ordinary startup and owned observation.

(in-package #:pg-physical-tests)

(deftest reseed-retired-receipt-fences-legacy-ordinary-entrypoints
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (receipt (merge-pathnames "physical-reseed.retired" root))
             (bytes (sb-ext:string-to-octets "retired receipt" :external-format :utf-8)))
        (reseed-follow-owner-test-write receipt bytes)
        (let ((facts (pg::physical-reseed-file-facts (sb-posix:lstat (namestring receipt)))))
          (dolist (function (list #'pg::physical-reseed-check-before-pid
                                  #'pg::physical-adoption-startup-preflight
                                  #'pg::physical-adoption-reconcile-startup
                                  (lambda () (pg::physical-directory-check-reseed-intent root :install-only t))))
            (ok (handler-case
                    (progn (funcall function) nil)
                  (error (condition)
                    (search "pending offline reseed follow requires journal reconciliation"
                            (princ-to-string condition))))))
          (ok (equalp bytes (lineage-test-bytes receipt)))
          (ok (equal facts (pg::physical-reseed-file-facts (sb-posix:lstat (namestring receipt)))))))))

(deftest reseed-retired-receipt-fences-the-ordinary-owned-pid-boundary
    (call-with-pid-owner
     (lambda (root)
       (pg::postmaster-remove-pid-file)
       (close pg::*postmaster-data-lock*)
       (setf pg::*postmaster-data-lock* nil pg::*postmaster-start-timestamp* nil)
       (let ((before nil) (facts nil) (boundaries nil)
                          (receipt (merge-pathnames "physical-reseed.retired" root))
                          (bytes (sb-ext:string-to-octets "retired receipt" :external-format :utf-8)))
         (ok (handler-case
                 (progn
                   (pg::postmaster-own-data-directory
                    "127.0.0.1" 5439
                    :startup-observer
                    (lambda (lock phase)
                      (push phase boundaries)
                      (if (eq phase :before-pid)
                          (progn
                            (setf before (pg::physical-reseed-follow-startup-observation lock phase))
                            (reseed-follow-owner-test-write receipt bytes)
                            (setf facts (pg::physical-reseed-file-facts
                                         (sb-posix:lstat (namestring receipt)))))
                          (pg::physical-reseed-follow-startup-observation lock phase before))))
                   nil)
               (error (condition)
                 (search "startup branch changed across PID creation"
                         (princ-to-string condition)))))
         (ok (equal before '(:branch :ordinary)))
         (ok (equal boundaries '(:owned-pid :before-pid)))
         (ok (equalp bytes (lineage-test-bytes receipt)))
         (ok (equal facts (pg::physical-reseed-file-facts (sb-posix:lstat (namestring receipt)))))
         (ng pg::*postmaster-data-lock*)
         (ng pg::*postmaster-pid-stream*)
         (ng pg::*postmaster-start-timestamp*)
         (ng (probe-file (merge-pathnames "postmaster.pid" root)))))))

(deftest reseed-startup-observation-rejects-a-new-retirement-branch-after-pid-creation
    (call-with-pid-owner
     (lambda (root)
       (pg::postmaster-remove-pid-file)
       (close pg::*postmaster-data-lock*)
       (setf pg::*postmaster-data-lock* nil pg::*postmaster-start-timestamp* nil)
       (let ((before nil) (path (merge-pathnames "physical-reseed.follow" root))
                          (bytes (sb-ext:string-to-octets "foreign retirement" :external-format :utf-8)))
         (ok
          (handler-case
              (progn
                (pg::postmaster-own-data-directory
                 "127.0.0.1" 5439
                 :startup-observer
                 (lambda (lock phase)
                   (if (eq phase :before-pid)
                       (progn
                         (setf before (pg::physical-reseed-follow-startup-observation lock phase))
                         (reseed-follow-owner-test-write path bytes))
                       (pg::physical-reseed-follow-startup-observation lock phase before))))
                nil)
            (error (condition)
              (search "startup branch changed" (princ-to-string condition)))))
         (ok (equalp bytes (lineage-test-bytes path)))
         (ok (null pg::*postmaster-data-lock*))
         (ok (null pg::*postmaster-pid-stream*))
         (ok (null pg::*postmaster-start-timestamp*))
         (ok (not (probe-file (merge-pathnames "postmaster.pid" root))))))))

(deftest reseed-startup-observation-proves-retirement-under-real-postmaster-lock
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (owner root workspace root-fd snapshot check)
       (declare (ignore workspace check))
       (reseed-follow-owner-test-write
        (merge-pathnames "physical-reseed.follow.tmp" root)
        (pg::physical-reseed-follow-image (reseed-retirement-test-initial-candidate root-fd snapshot)))
       (close (pg::physical-adoption-owner-lock owner))
       (setf (pg::physical-adoption-owner-active-p owner) nil)
       (let ((pg::*pgdata* root) (pg::*postmaster-data-lock* nil)
                                 (pg::*postmaster-pid-stream* nil) (pg::*postmaster-pid-directory* nil)
                                 (pg::*postmaster-pid-inode* nil) (pg::*postmaster-start-time* nil)
                                 (pg::*postmaster-start-timestamp* nil) (pg::*postmaster-pid-host* nil)
                                 (pg::*postmaster-pid-port* nil) (hooks sb-ext:*exit-hooks*)
                                 (before nil) (after nil) (reconciled nil))
         (unwind-protect
              (progn
                (pg::postmaster-own-data-directory
                 "127.0.0.1" 5439
                 :startup-observer
                 (lambda (lock phase)
                   (if (eq phase :before-pid)
                       (setf before (pg::physical-reseed-follow-startup-observation lock phase))
                       (setf after (pg::physical-reseed-follow-startup-observation lock phase before))))
                 :startup-reconcile
                 (lambda ()
                   (setf reconciled t)
                   (ok (open-stream-p pg::*postmaster-data-lock*))
                   (ok (pg::postmaster-pid-owned-p))))
                (ok (eq :retirement (getf before :branch)))
                (ok (equal before after))
                (ok reconciled)
                (ok (equal snapshot (pg::physical-reseed-follow-snapshot-at root-fd))))
           (unwind-protect
                (when pg::*postmaster-pid-stream* (pg::postmaster-remove-pid-file))
             (when pg::*postmaster-data-lock* (close pg::*postmaster-data-lock*))
             (setf sb-ext:*exit-hooks* hooks)))))))

(defun check-retirement-startup-owner-context (owner)
  (flet ((refused ()
           (handler-case
               (progn (pg::physical-reseed-follow-retirement-check-startup-owner owner) nil)
             (error () t))))
    (let ((pg::*postmaster-data-lock* nil)) (ok (refused)))
    (let ((pg::*postmaster-pid-stream* nil)) (ok (refused)))
    (let ((pg::*postmaster-pid-inode* nil)) (ok (refused)))
    (let ((pg::*postmaster-pid-directory* nil)) (ok (refused)))
    (let ((pg::*wal-ready* t)) (ok (refused)))
    (ok (sb-thread:join-thread (sb-thread:make-thread #'refused)))
    (let* ((fd (sb-sys:fd-stream-fd pg::*postmaster-data-lock*))
           (flags (sb-posix:fcntl fd sb-posix:f-getfd))
           (backup (sb-posix:dup fd)))
      (unwind-protect
           (progn (sb-posix:close fd) (ok (refused)))
        (sb-posix:dup2 backup fd)
        (sb-posix:fcntl fd sb-posix:f-setfd flags)
        (sb-posix:close backup)))
    (dolist (target '(:held :named))
      (let ((original (symbol-function 'pg::physical-adoption-install-mount-id))
            (pid-fd (sb-sys:fd-stream-fd pg::*postmaster-pid-stream*))
            (pid-path (namestring (pg::postmaster-data-path "postmaster.pid")))
            (visited nil))
        (unwind-protect
             (progn
               (setf (symbol-function 'pg::physical-adoption-install-mount-id)
                     (lambda (path &key directory-fd)
                       (let ((mount (funcall original path :directory-fd directory-fd)))
                         (if (ecase target
                               (:held (eql directory-fd pid-fd))
                               (:named (and path (equal pid-path (namestring path)))))
                             (progn (setf visited t) (1+ mount))
                             mount))))
               (ok (refused))
               (ok visited))
          (setf (symbol-function 'pg::physical-adoption-install-mount-id) original))))
    (ok (pg::physical-reseed-follow-retirement-check-startup-owner owner))))

(defun check-retirement-startup-root-lifetimes (owner)
  (dolist (mode '(:normal :error :throw :interrupt))
    (let ((held nil) (escaped nil))
      (ok
       (eq :finished
           (catch 'retirement-root-cut
             (handler-case
                 (pg::call-with-physical-reseed-follow-retirement-startup-root
                  owner
                  (lambda (fd verify)
                    (setf held fd escaped verify)
                    (ok (funcall verify))
                    (ecase mode
                      (:normal :finished)
                      (:error (error "retirement root cut"))
                      (:throw (throw 'retirement-root-cut :finished))
                      (:interrupt
                       (sb-thread:interrupt-thread
                        sb-thread:*current-thread*
                        (lambda () (throw 'retirement-root-cut :finished)))))))
               (error (condition)
                 (if (search "retirement root cut" (princ-to-string condition))
                     :finished
                     (error condition)))))))
      (ok (handler-case (progn (sb-posix:fstat held) nil)
            (sb-posix:syscall-error () t)))
      (ok (handler-case (progn (funcall escaped) nil)
            (error () t)))
      (ok (open-stream-p pg::*postmaster-data-lock*))
      (ok (open-stream-p pg::*postmaster-pid-stream*))
      (ok (pg::physical-reseed-follow-retirement-check-startup-owner owner)))))

(defun check-retirement-startup-owner-exits (expected)
  (dolist (mode '(:error :throw :interrupt))
    (let ((escaped nil)
          (lock pg::*postmaster-data-lock*)
          (pid-stream pg::*postmaster-pid-stream*)
          (position (file-position pg::*postmaster-pid-stream*)))
      (ok
       (eq :finished
           (catch 'retirement-owner-cut
             (handler-case
                 (pg::call-with-physical-reseed-follow-retirement-startup-owner
                  expected
                  (lambda (owner)
                    (setf escaped owner)
                    (ecase mode
                      (:error (error "retirement owner cut"))
                      (:throw (throw 'retirement-owner-cut :finished))
                      (:interrupt
                       (sb-thread:interrupt-thread
                        sb-thread:*current-thread*
                        (lambda () (throw 'retirement-owner-cut :finished)))))))
               (error (condition)
                 (if (search "retirement owner cut" (princ-to-string condition))
                     :finished
                     (error condition)))))))
      (ok escaped)
      (ok (handler-case
              (progn (pg::physical-reseed-follow-retirement-check-startup-owner escaped) nil)
            (error () t)))
      (ok (and (eq lock pg::*postmaster-data-lock*) (open-stream-p lock)))
      (ok (and (eq pid-stream pg::*postmaster-pid-stream*) (open-stream-p pid-stream)))
      (ok (eql position (file-position pid-stream))))))

(deftest reseed-retirement-startup-owner-borrows-published-postmaster-ownership
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (owner root workspace root-fd snapshot check)
       (declare (ignore workspace check))
       (reseed-follow-owner-test-write
        (merge-pathnames "physical-reseed.follow.tmp" root)
        (pg::physical-reseed-follow-image (reseed-retirement-test-initial-candidate root-fd snapshot)))
       (close (pg::physical-adoption-owner-lock owner))
       (setf (pg::physical-adoption-owner-active-p owner) nil)
       (let ((pg::*pgdata* root) (pg::*postmaster-data-lock* nil)
                                 (pg::*postmaster-pid-stream* nil) (pg::*postmaster-pid-directory* nil)
                                 (pg::*postmaster-pid-inode* nil) (pg::*postmaster-start-time* nil)
                                 (pg::*postmaster-start-timestamp* nil) (pg::*postmaster-pid-host* nil)
                                 (pg::*postmaster-pid-port* nil) (hooks sb-ext:*exit-hooks*)
                                 (before nil) (after nil) (reconciled nil) (escaped nil))
         (unwind-protect
              (progn
                (pg::postmaster-own-data-directory
                 "127.0.0.1" 5439
                 :startup-observer
                 (lambda (lock phase)
                   (if (eq phase :before-pid)
                       (setf before (pg::physical-reseed-follow-startup-observation lock phase))
                       (setf after (pg::physical-reseed-follow-startup-observation lock phase before))))
                 :startup-reconcile
                 (lambda ()
                   (setf reconciled t)
                   (ok (open-stream-p pg::*postmaster-data-lock*))
                   (ok (pg::postmaster-pid-owned-p))
                   (pg::call-with-physical-reseed-follow-retirement-startup-owner
                    after
                    (lambda (retirement-owner)
                      (setf escaped retirement-owner)
                      (ok (pg::physical-reseed-follow-retirement-check-startup-owner retirement-owner))
                      (ok (not (pg::physical-adoption-owner-p retirement-owner)))
                      (ok (handler-case
                              (progn (pg::physical-reseed-check-attempt-authority retirement-owner) nil)
                            (error () t)))
                      (check-retirement-startup-owner-context retirement-owner)
                      (check-retirement-startup-root-lifetimes retirement-owner)
                      (ok (handler-case (progn (pg::physical-adoption-check-owner retirement-owner) nil)
                            (error () t)))))
                   (check-retirement-startup-owner-exits after)))
                (ok (eq :retirement (getf before :branch)))
                (ok (equal before after))
                (ok reconciled)
                (ok (handler-case
                        (progn (pg::physical-reseed-follow-retirement-check-startup-owner escaped) nil)
                      (error () t)))
                (ok (equal snapshot (pg::physical-reseed-follow-snapshot-at root-fd))))
           (unwind-protect
                (when pg::*postmaster-pid-stream* (pg::postmaster-remove-pid-file))
             (when pg::*postmaster-data-lock* (close pg::*postmaster-data-lock*))
             (setf sb-ext:*exit-hooks* hooks)))))))

(deftest reseed-retirement-startup-owner-refuses-replaced-handover-evidence
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (owner root workspace root-fd snapshot check)
       (declare (ignore workspace check))
       (close (pg::physical-adoption-owner-lock owner))
       (setf (pg::physical-adoption-owner-active-p owner) nil)
       (let ((pg::*pgdata* root) (pg::*postmaster-data-lock* nil)
                                 (pg::*postmaster-pid-stream* nil) (pg::*postmaster-pid-directory* nil)
                                 (pg::*postmaster-pid-inode* nil) (pg::*postmaster-start-time* nil)
                                 (pg::*postmaster-start-timestamp* nil) (pg::*postmaster-pid-host* nil)
                                 (pg::*postmaster-pid-port* nil) (hooks sb-ext:*exit-hooks*)
                                 (before nil) (after nil) (entered nil) (replacement-inode nil) (observed nil)
                                 (path (merge-pathnames "physical-reseed.follow" root))
                                 (replacement (merge-pathnames "replacement" root))
                                 (bytes (pg::physical-reseed-follow-image (getf snapshot :record))))
         (unwind-protect
              (progn
                (pg::postmaster-own-data-directory
                 "127.0.0.1" 5439
                 :startup-observer
                 (lambda (lock phase)
                   (if (eq phase :before-pid)
                       (setf before (pg::physical-reseed-follow-startup-observation lock phase))
                       (setf after (pg::physical-reseed-follow-startup-observation lock phase before))))
                 :startup-reconcile
                 (lambda ()
                   (pg::call-with-physical-reseed-follow-retirement-startup-owner
                    after
                    (lambda (retirement-owner)
                      (reseed-follow-owner-test-write replacement bytes)
                      (setf replacement-inode (sb-posix:stat-ino (sb-posix:lstat replacement)))
                      (sb-posix:rename replacement path)
                      (ok (handler-case
                              (progn
                                (pg::call-with-physical-reseed-follow-retirement-startup-observation
                                 retirement-owner
                                 (lambda (descriptors state verify)
                                   (declare (ignore descriptors state verify))
                                   (setf observed t)))
                                nil)
                            (error (condition)
                              (search "target follow final generation changed" (princ-to-string condition)))))
                      (ok (not observed))))
                   (let ((lock pg::*postmaster-data-lock*)
                         (pid-stream pg::*postmaster-pid-stream*)
                         (position (file-position pg::*postmaster-pid-stream*)))
                     (ok (handler-case
                             (progn
                               (pg::call-with-physical-reseed-follow-retirement-startup-owner
                                after (lambda (retirement-owner)
                                        (declare (ignore retirement-owner))
                                        (setf entered t)))
                               nil)
                           (error (condition)
                             (search "target follow final generation changed" (princ-to-string condition)))))
                     (ok (not entered))
                     (ok (and (eq lock pg::*postmaster-data-lock*) (open-stream-p lock)))
                     (ok (and (eq pid-stream pg::*postmaster-pid-stream*) (open-stream-p pid-stream)))
                     (ok (eql position (file-position pid-stream))))))
                (ok (equalp bytes (lineage-test-bytes path)))
                (ok (= replacement-inode (sb-posix:stat-ino (sb-posix:lstat path))))
                (ok (equal (getf snapshot :record)
                           (getf (pg::physical-reseed-follow-snapshot-at root-fd) :record))))
           (unwind-protect
                (when pg::*postmaster-pid-stream* (pg::postmaster-remove-pid-file))
             (when pg::*postmaster-data-lock* (close pg::*postmaster-data-lock*))
             (setf sb-ext:*exit-hooks* hooks)))))))

(deftest reseed-startup-observation-rejects-byte-identical-final-replacement
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (owner root workspace root-fd snapshot check)
       (declare (ignore workspace check))
       (close (pg::physical-adoption-owner-lock owner))
       (setf (pg::physical-adoption-owner-active-p owner) nil)
       (let ((pg::*pgdata* root) (pg::*postmaster-data-lock* nil)
                                 (pg::*postmaster-pid-stream* nil) (pg::*postmaster-pid-directory* nil)
                                 (pg::*postmaster-pid-inode* nil) (pg::*postmaster-start-time* nil)
                                 (pg::*postmaster-start-timestamp* nil) (pg::*postmaster-pid-host* nil)
                                 (pg::*postmaster-pid-port* nil) (hooks sb-ext:*exit-hooks*)
                                 (before nil) (replacement-inode nil) (reconciled nil)
                                 (path (merge-pathnames "physical-reseed.follow" root))
                                 (replacement (merge-pathnames "replacement" root))
                                 (bytes (pg::physical-reseed-follow-image (getf snapshot :record))))
         (unwind-protect
              (progn
                (ok
                 (handler-case
                     (progn
                       (pg::postmaster-own-data-directory
                        "127.0.0.1" 5439
                        :startup-observer
                        (lambda (lock phase)
                          (if (eq phase :before-pid)
                              (progn
                                (setf before (pg::physical-reseed-follow-startup-observation lock phase))
                                (reseed-follow-owner-test-write replacement bytes)
                                (setf replacement-inode (sb-posix:stat-ino (sb-posix:lstat replacement)))
                                (sb-posix:rename replacement path))
                              (pg::physical-reseed-follow-startup-observation lock phase before)))
                        :startup-reconcile (lambda () (setf reconciled t)))
                       nil)
                   (error (condition)
                     (search "retirement evidence changed" (princ-to-string condition)))))
                (ok (eq :retirement (getf before :branch)))
                (ok (not reconciled))
                (ok (equalp bytes (lineage-test-bytes path)))
                (ok (= replacement-inode (sb-posix:stat-ino (sb-posix:lstat path))))
                (ok (equal (getf snapshot :record)
                           (getf (pg::physical-reseed-follow-snapshot-at root-fd) :record)))
                (ok (null pg::*postmaster-pid-stream*))
                (ok (null pg::*postmaster-data-lock*))
                (ok (null pg::*postmaster-start-timestamp*))
                (ok (not (probe-file (merge-pathnames "postmaster.pid" root)))))
           (unwind-protect
                (when pg::*postmaster-pid-stream* (pg::postmaster-remove-pid-file))
             (when pg::*postmaster-data-lock* (close pg::*postmaster-data-lock*))
             (setf sb-ext:*exit-hooks* hooks)))))))

(deftest reseed-startup-observation-refuses-incomplete-intent-before-stale-pid-changes
    (dolist (name '("physical-reseed.follow.tmp" "physical-reseed.follow"))
      (call-with-pid-owner
       (lambda (root)
         (let* ((pid-path (merge-pathnames "postmaster.pid" root))
                (pid-text (uiop:read-file-string pid-path))
                (pid-inode (sb-posix:stat-ino (sb-posix:lstat pid-path)))
                (path (merge-pathnames name root))
                (bytes (sb-ext:string-to-octets "incomplete" :external-format :utf-8))
                (entered nil))
           (close pg::*postmaster-pid-stream*)
           (close pg::*postmaster-data-lock*)
           (setf pg::*postmaster-pid-stream* nil pg::*postmaster-data-lock* nil
                 pg::*postmaster-pid-inode* nil pg::*postmaster-start-timestamp* nil)
           (reseed-follow-owner-test-write path bytes)
           (ok
            (handler-case
                (progn
                  (pg::postmaster-own-data-directory
                   "127.0.0.1" 5439
                   :startup-observer
                   (lambda (lock phase)
                     (setf entered phase)
                     (pg::physical-reseed-follow-startup-observation lock phase)))
                  nil)
              (error () t)))
           (ok (eq entered :before-pid))
           (ok (string= pid-text (uiop:read-file-string pid-path)))
           (ok (= pid-inode (sb-posix:stat-ino (sb-posix:lstat pid-path))))
           (ok (equalp bytes (lineage-test-bytes path)))
           (ok (null pg::*postmaster-pid-stream*))
           (ok (null pg::*postmaster-data-lock*))
           (ok (null pg::*postmaster-start-timestamp*)))))))

(deftest reseed-startup-observation-requires-the-correct-boundary-evidence
    (ok (handler-case
            (progn (pg::physical-reseed-follow-startup-observation nil :before-pid '(:branch :ordinary)) nil)
          (error (condition) (search "initial startup observation" (princ-to-string condition)))))
  (ok (handler-case
          (progn (pg::physical-reseed-follow-startup-observation nil :owned-pid) nil)
        (error (condition) (search "requires pre-PID evidence" (princ-to-string condition)))))
  (ok (handler-case
          (progn (pg::physical-reseed-follow-startup-observation nil :unknown) nil)
        (error () t))))

(deftest reseed-startup-projection-matches-real-pre-and-post-pid-observations
    (dolist (kind '(:same-timeline :retained-timeline :before-fork :at-fork :later-writer))
      (call-with-reseed-retirement-observation-fixture
       kind
       (lambda (owner root workspace root-fd snapshot check)
         (declare (ignore owner workspace))
         (let ((candidate (reseed-retirement-test-initial-candidate root-fd snapshot))
               (temporary (merge-pathnames "physical-reseed.follow.tmp" root))
               (pid-path (merge-pathnames "postmaster.pid" root)))
           (dolist (with-temporary '(nil t))
             (when with-temporary
               (reseed-follow-owner-test-write temporary (pg::physical-reseed-follow-image candidate)))
             (let ((before nil))
               (pg::call-with-physical-reseed-follow-retirement-before-pid-observation
                root-fd snapshot check
                (lambda (descriptors state verify)
                  (setf before (pg::physical-reseed-follow-startup-projection descriptors state))
                  (ok (funcall verify))))
               (reseed-follow-owner-test-write
                pid-path (sb-ext:string-to-octets (format nil "~d~%" (sb-posix:getpid))
                                                  :external-format :utf-8))
               (pg::call-with-physical-reseed-follow-retirement-before-pid-observation
                root-fd snapshot check
                (lambda (descriptors state verify)
                  (ok (equal before (pg::physical-reseed-follow-startup-projection descriptors state)))
                  (ok (funcall verify))))
               (let ((padding nil))
                 (unwind-protect
                      (progn
                        (dotimes (index 3)
                          (declare (ignorable index))
                          (push (sb-posix:open "/dev/null" sb-posix:o-rdonly) padding))
                        (call-with-reseed-retirement-test-owned-pid
                         root
                         (lambda (stream)
                           (let ((position (file-position stream)))
                             (pg::call-with-physical-reseed-follow-retirement-owned-pid-observation
                              root-fd snapshot check
                              (lambda (descriptors state verify)
                                (ok (equal before (pg::physical-reseed-follow-startup-projection descriptors state)))
                                (ok (funcall verify))))
                             (ok (eql position (file-position stream)))
                             (ok (open-stream-p stream))))))
                   (dolist (fd padding) (sb-posix:close fd)))))))))))
