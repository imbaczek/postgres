;;;; physical-reseed-retirement-alias-tests.lisp -- Retirement alias scope, layout, and handover.

(in-package #:pg-physical-tests)

(defun call-with-retirement-alias-test-states (function)
  (call-with-reseed-retirement-observation-fixture
   :same-timeline
   (lambda (owner root workspace root-fd snapshot check)
     (declare (ignore owner))
     (let* ((record (getf snapshot :record))
            (attempt (pg::physical-reseed-follow-retirement-attempt-at root-fd root-fd record 0))
            (reference (list :identity (getf attempt :identity) :digest (getf attempt :digest)))
            (saved (pg::physical-backup-open-directory (merge-pathnames "saved/" workspace))))
       (unwind-protect
            (dolist (kind '(:install :attempt))
              (setf record (pg::physical-reseed-follow-retirement-next-record record reference))
              (reseed-retirement-layout-write root record)
              (let* ((name (if (eq kind :install) "physical-reseed.install" "physical-reseed.attempt"))
                     (source (merge-pathnames name root))
                     (target (merge-pathnames name (pg::physical-image-fd-path saved))))
                (sb-posix:link (namestring source) (namestring target))
                (funcall function kind root workspace root-fd saved record name check)
                (unless (and (= 2 (sb-posix:stat-nlink (sb-posix:stat (namestring source))))
                             (= (sb-posix:stat-ino (sb-posix:stat (namestring source)))
                                (sb-posix:stat-ino (sb-posix:stat (namestring target)))))
                  (error "alias fixture callback changed its expected pair"))
                (delete-file source)))
         (sb-posix:close saved))))))

(defun check-retirement-alias-open-cuts (root saved record name check)
  (let ((original (symbol-function 'pg::physical-image-openat)))
    (dolist (mode '(:error :throw :interrupt))
      (let ((held nil) (injected nil) (entered nil))
        (unwind-protect
             (progn
               (setf (symbol-function 'pg::physical-image-openat)
                     (lambda (&rest arguments)
                       (let ((fd (apply original arguments)))
                         (when (and (= root (first arguments)) (equal name (second arguments))
                                    (not (minusp fd)))
                           (setf held fd))
                         fd)))
               (let ((pg::*physical-reseed-follow-test-hook*
                       (lambda (point path)
                         (declare (ignore path))
                         (when (eq point :after-retirement-alias-open)
                           (setf injected t)
                           (ecase mode
                             (:error (error "retirement alias open cut"))
                             (:throw (throw 'retirement-alias-open-cut :cut))
                             (:interrupt
                              (sb-thread:interrupt-thread
                               sb-thread:*current-thread*
                               (lambda () (throw 'retirement-alias-open-cut :cut)))))))))
                 (ok (eq :cut
                         (catch 'retirement-alias-open-cut
                           (handler-case
                               (pg::call-with-physical-reseed-follow-retirement-alias-file
                                root saved record
                                (lambda (&rest arguments)
                                  (declare (ignore arguments))
                                  (setf entered t))
                                check)
                             (error (condition)
                               (if (search "retirement alias open cut" (princ-to-string condition))
                                   :cut (error condition)))))))))
          (setf (symbol-function 'pg::physical-image-openat) original))
        (ok injected)
        (ok (not entered))
        (ok (and held (handler-case (progn (sb-posix:fstat held) nil)
                        (sb-posix:syscall-error () t))))
        (ok (funcall check))))))

(deftest reseed-retirement-alias-holder-binds-only-the-exact-pending-pair
    (call-with-retirement-alias-test-states
     (lambda (kind root workspace root-fd saved record name check)
       (let ((captured nil) (escaped nil)
                            (before (pg::physical-adoption-attempt-value-copy record))
                            (reference (if (eq kind :install) (getf record :install)
                                           (getf (getf record :retirement) :attempt-file))))
         (ok (handler-case
                 (progn
                   (if (eq kind :install)
                       (pg::physical-reseed-install-read-at root-fd name)
                       (pg::physical-reseed-attempt-read-state-at root-fd name))
                   nil)
               (error (condition) (search "single-link regular file" (princ-to-string condition)))))
         (pg::call-with-physical-reseed-follow-retirement-alias-file
          root-fd saved record
          (lambda (stream state verify)
            (setf captured (sb-sys:fd-stream-fd stream) escaped verify)
            (ok (eq :alias (getf state :location)))
            (ok (= 2 (nth (if (eq kind :install) 3 4) (getf state :identity))))
            (ok (= (getf reference :digest) (getf state :digest)))
            (ok (logbitp 0 (sb-posix:fcntl captured sb-posix:f-getfd)))
            (ok (funcall verify))
            (let ((thread (sb-thread:make-thread
                           (lambda ()
                             (handler-case (progn (funcall verify) nil)
                               (error (condition) (princ-to-string condition)))))))
              (ok (search "changed thread" (sb-thread:join-thread thread))))
            (incf (third (getf state :row)))
            (ok (funcall verify)))
          check)
         (ok (equal before record))
         (ok (handler-case (progn (funcall escaped) nil)
               (error (condition) (search "scope ended" (princ-to-string condition)))))
         (ok (handler-case (progn (sb-posix:fstat captured) nil)
               (sb-posix:syscall-error () t)))
         (ok (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:fstat root-fd))))
         (check-retirement-alias-open-cuts root-fd saved record name check)
         (let ((third (merge-pathnames "third-alias" workspace))
               (source (merge-pathnames name root)))
           (unwind-protect
                (progn
                  (sb-posix:link (namestring source) (namestring third))
                  (ok (= 3 (sb-posix:stat-nlink (sb-posix:stat (namestring source)))))
                  (ok (handler-case
                          (progn (pg::physical-reseed-follow-retirement-alias-at root-fd saved record check) nil)
                        (error (condition) (search "exactly two private names" (princ-to-string condition))))))
             (when (probe-file third) (delete-file third)))
           (ok (eq :alias (getf (pg::physical-reseed-follow-retirement-alias-at root-fd saved record check)
                                :location))))
         (let ((without-intent (pg::physical-reseed-follow-copy record)) (entered nil))
           (remf without-intent :retirement)
           (ok (handler-case
                   (progn
                     (pg::call-with-physical-reseed-follow-retirement-alias-file
                      root-fd saved without-intent
                      (lambda (&rest arguments) (declare (ignore arguments)) (setf entered t))
                      check)
                     nil)
                 (error (condition) (search "pending retirement journal" (princ-to-string condition)))))
           (ok (not entered)))))))

(deftest reseed-retirement-layout-observes-the-exact-pending-alias-without-effects
    (call-with-retirement-alias-test-states
     (lambda (kind root workspace root-fd saved record name check)
       (declare (ignore saved name))
       (let ((before (mapcar #'reseed-mapped-test-tree-facts (list root workspace)))
             (entered 0) (escaped nil))
         (ok (eq :observed
                 (handler-case
                     (pg::call-with-physical-reseed-follow-retirement-observation
                      root-fd (pg::physical-reseed-follow-snapshot-at root-fd) check
                      (lambda (descriptors state verify)
                        (declare (ignore descriptors))
                        (incf entered)
                        (setf escaped verify)
                        (ok (= (getf (getf record :retirement) :step) (getf state :prefix)))
                        (ok (eq :alias (getf state :location)))
                        (ok (eq :alias (getf (getf state kind) :location)))
                        (ok (= 2 (nth (if (eq kind :install) 3 4)
                                      (getf (getf state kind) :identity))))
                        (ok (equal record (getf (getf state :snapshot) :record)))
                        (ok (funcall verify))
                        :observed))
                   (error (condition)
                     (format t "~%RETIREMENT-ALIAS-LAYOUT-REFUSAL ~a~%" condition)
                     :refused))))
         (ok (= 1 entered))
         (when escaped
           (ok (handler-case (progn (funcall escaped) nil)
                 (error (condition) (search "scope" (princ-to-string condition))))))
         (ok (reseed-activation-layout-facts-equal-p
              before (mapcar #'reseed-mapped-test-tree-facts (list root workspace))))))))

(deftest reseed-retirement-alias-refuses-progress-temporaries-before-source-unlink
    (call-with-retirement-alias-test-states
     (lambda (kind root workspace root-fd saved record name check)
       (declare (ignore kind saved name))
       (let* ((candidate
                (pg::physical-reseed-follow-retirement-next-record
                 record (getf (getf record :retirement) :attempt-file)))
              (temporary (merge-pathnames "physical-reseed.follow.tmp" root))
              (entered nil))
         (reseed-follow-owner-test-write temporary (pg::physical-reseed-follow-image candidate))
         (unwind-protect
              (let ((before (mapcar #'reseed-mapped-test-tree-facts (list root workspace))))
                (ok (handler-case
                        (progn
                          (pg::call-with-physical-reseed-follow-retirement-temporary-observation
                           root-fd (pg::physical-reseed-follow-snapshot-at root-fd) check
                           (lambda (&rest arguments)
                             (declare (ignore arguments))
                             (setf entered t)))
                          nil)
                      (error (condition)
                        (search "retirement temporary requires its exact next observed archive prefix"
                                (princ-to-string condition)))))
                (ng entered)
                (ok (reseed-activation-layout-facts-equal-p
                     before (mapcar #'reseed-mapped-test-tree-facts (list root workspace)))))
           (delete-file temporary))))))

(deftest reseed-retirement-prefix-proof-binds-the-pending-alias-without-initial-authority
    (call-with-retirement-alias-test-states
     (lambda (kind root workspace root-fd saved record name check)
       (declare (ignore kind saved name))
       (let ((proof
               (check-retirement-prefix-test-proof
                root workspace root-fd record (pg::physical-reseed-follow-snapshot-at root-fd)
                (getf (getf record :retirement) :step) check t)))
         (ok (eq :alias (getf proof :location)))))))

(deftest reseed-retirement-alias-rejects-different-inodes-even-with-two-links-each
    (call-with-retirement-alias-test-states
     (lambda (kind root workspace root-fd saved record name check)
       (declare (ignore kind record))
       (let* ((source (merge-pathnames name root))
              (target (merge-pathnames name (pg::physical-image-fd-path saved)))
              (source-extra (merge-pathnames "alias-source-extra" workspace))
              (target-extra (merge-pathnames "alias-target-extra" workspace))
              (bytes (with-open-file (stream source :element-type '(unsigned-byte 8))
                       (let ((bytes (make-array (file-length stream) :element-type '(unsigned-byte 8))))
                         (read-sequence bytes stream)
                         bytes))))
         (delete-file target)
         (unwind-protect
              (progn
                (reseed-follow-owner-test-write target bytes)
                (sb-posix:link (namestring source) (namestring source-extra))
                (sb-posix:link (namestring target) (namestring target-extra))
                (ok (= 2 (sb-posix:stat-nlink (sb-posix:stat (namestring source)))))
                (ok (= 2 (sb-posix:stat-nlink (sb-posix:stat (namestring target)))))
                (ok (/= (sb-posix:stat-ino (sb-posix:stat (namestring source)))
                        (sb-posix:stat-ino (sb-posix:stat (namestring target)))))
                (let ((before (mapcar #'reseed-mapped-test-tree-facts (list root workspace))))
                  (ok (handler-case
                          (progn
                            (pg::physical-reseed-follow-retirement-alias-row-at
                             root-fd saved name pg::+physical-reseed-install-maximum-bytes+ check)
                            nil)
                        (error (condition)
                          (search "exactly two private names of one inode" (princ-to-string condition)))))
                  (ok (reseed-activation-layout-facts-equal-p
                       before (mapcar #'reseed-mapped-test-tree-facts (list root workspace))))))
           (when (probe-file source-extra) (delete-file source-extra))
           (when (probe-file target-extra) (delete-file target-extra))
           (when (probe-file target) (delete-file target))
           (sb-posix:link (namestring source) (namestring target)))))))

(deftest reseed-retirement-layout-refuses-an-alias-of-the-nonpending-journal
    (call-with-retirement-alias-test-states
     (lambda (kind root workspace root-fd saved record name check)
       (declare (ignore record name))
       (let* ((other (if (eq kind :install) "physical-reseed.attempt" "physical-reseed.install"))
              (source (merge-pathnames other (if (eq kind :install) root (pg::physical-image-fd-path saved))))
              (target (merge-pathnames other (if (eq kind :install) (pg::physical-image-fd-path saved) root)))
              (entered nil))
         (sb-posix:link (namestring source) (namestring target))
         (unwind-protect
              (let ((before (mapcar #'reseed-mapped-test-tree-facts (list root workspace))))
                (ok (handler-case
                        (progn
                          (pg::call-with-physical-reseed-follow-retirement-observation
                           root-fd (pg::physical-reseed-follow-snapshot-at root-fd) check
                           (lambda (&rest arguments)
                             (declare (ignore arguments))
                             (setf entered t)))
                          nil)
                      (error (condition)
                        (search (if (eq kind :install)
                                    "unique complete archive prefix"
                                    "install requires one root or saved location")
                                (princ-to-string condition)))))
                (ng entered)
                (ok (reseed-activation-layout-facts-equal-p
                     before (mapcar #'reseed-mapped-test-tree-facts (list root workspace)))))
           (delete-file target))))))

(deftest reseed-retirement-alias-holder-rechecks-callback-mutation-before-return
    (call-with-retirement-alias-test-states
     (lambda (kind root workspace root-fd saved record name check)
       (declare (ignore kind root workspace name))
       (let ((entered nil) (escaped nil) (held-fd nil))
         (ok (handler-case
                 (progn
                   (pg::call-with-physical-reseed-follow-retirement-alias-file
                    root-fd saved record
                    (lambda (stream state verify)
                      (declare (ignore state))
                      (setf entered t escaped verify held-fd (sb-sys:fd-stream-fd stream))
                      (let ((before (pg::physical-reseed-file-facts (sb-posix:fstat held-fd))))
                        (sleep 1.1)
                        (sb-posix:fchmod held-fd #o600)
                        (let ((after (pg::physical-reseed-file-facts (sb-posix:fstat held-fd))))
                          (ok (equal (butlast before) (butlast after)))
                          (ok (/= (car (last before)) (car (last after))))))
                      :changed)
                    check)
                   nil)
               (error (condition)
                 (search "retirement alias changed its held nanosecond facts"
                         (princ-to-string condition)))))
         (ok entered)
         (ok (handler-case (progn (sb-posix:fstat held-fd) nil)
               (sb-posix:syscall-error () t)))
         (ok (handler-case (progn (funcall escaped) nil)
               (error (condition) (search "scope ended" (princ-to-string condition)))))
         (ok (funcall check))))))

(deftest reseed-startup-projection-preserves-explicit-retirement-alias-location
    (multiple-value-bind (descriptors state) (reseed-startup-projection-fixture 30)
      (setf (getf state :location) :alias)
      (let ((projection (pg::physical-reseed-follow-startup-projection descriptors state)))
        (ok (eq :alias (getf projection :location)))
        (setf (getf state :location) :source)
        (ok (eq :alias (getf projection :location))))))

(deftest reseed-retirement-alias-survives-real-before-and-owned-pid-handover
    (dolist (step '(0 1))
      (call-with-retirement-intent-test-owner
       (lambda (owner root root-fd snapshot)
         (declare (ignore root root-fd))
         (let ((evidence (pg::retirement-startup-evidence owner)))
           (ok (pg::postmaster-pid-owned-p))
           (ok (eq :alias (getf evidence :location)))
           (ok (= step (getf evidence :prefix)))
           (ok (equal snapshot (getf evidence :snapshot)))
           (pg::call-with-physical-reseed-follow-retirement-startup-observation
            owner
            (lambda (descriptors state verify)
              (ok (equal evidence (pg::physical-reseed-follow-startup-projection descriptors state)))
              (ok (funcall verify))))))
       (lambda (root root-fd snapshot)
         (let* ((record (reseed-retirement-test-initial-candidate root-fd snapshot))
                (saved (merge-pathnames "saved/"
                                        (getf (getf (getf record :configuration) :workspace) :directory)))
                (reference (getf (getf record :retirement) :attempt-file)))
           (when (= step 1)
             (let ((fd (pg::physical-backup-open-directory saved)))
               (unwind-protect
                    (unless (zerop (pg::physical-adoption-renameat2
                                    root-fd "physical-reseed.install" fd "physical-reseed.install"
                                    pg::+physical-adoption-rename-noreplace+))
                      (error "alias startup fixture archive failed"))
                 (sb-posix:close fd)))
             (setf record (pg::physical-reseed-follow-retirement-next-record record reference)))
           (reseed-retirement-layout-write root record)
           (let ((name (if (zerop step) "physical-reseed.install" "physical-reseed.attempt")))
             (sb-posix:link (namestring (merge-pathnames name root))
                            (namestring (merge-pathnames name saved)))))))))

(deftest reseed-retirement-test-startup-scope-reopens-and-revokes-each-owner
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (offline root workspace fixture-fd original check)
       (declare (ignore workspace check))
       (close (pg::physical-adoption-owner-lock offline))
       (setf (pg::physical-adoption-owner-active-p offline) nil)
       (let ((owners nil))
         (dotimes (index 2)
           (declare (ignorable index))
           (let ((captured nil) (held nil))
             (call-with-retirement-intent-published-owner
              root
              (lambda (owner directory root-fd snapshot)
                (setf captured owner held root-fd)
                (push owner owners)
                (ok (equal root directory))
                (ok (equal original snapshot))
                (ok (equal snapshot (getf (pg::retirement-startup-evidence owner) :snapshot)))
                (ok (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:fstat root-fd))))
                (ok (pg::postmaster-pid-owned-p))))
             (ok (not (pg::retirement-startup-active-p captured)))
             (ok (handler-case (progn (sb-posix:fstat held) nil)
                   (sb-posix:syscall-error () t)))
             (ok (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:fstat fixture-fd))))))
         (ok (not (eq (first owners) (second owners))))))))
