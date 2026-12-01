;;;; physical-reseed-retirement-journal-tests.lisp -- Retirement intent crash harness and journal ownership.

(in-package #:pg-physical-tests)

(defun retirement-intent-test-nonjournal-facts (root &optional extra-excluded)
  (let* ((excluded (append '("physical-reseed.follow" "physical-reseed.follow.tmp" "postmaster.pid")
                           extra-excluded))
         (facts (reseed-mapped-test-tree-facts root))
         (directory (first facts)))
    (setf (second directory) (subseq (second directory) 0 7)
          (third directory) (sort (set-difference (third directory) excluded :test #'equal) #'string<))
    (dolist (entry (rest facts))
      (when (and (eq :file (first entry)) (equal ".pg_lisp.lock" (first (second entry))))
        (setf (second entry) (butlast (second entry)))))
    (remove-if (lambda (entry)
                 (and (eq :file (first entry))
                      (member (first (second entry)) excluded :test #'equal)))
               facts)))

(defun retirement-intent-test-reset (root record)
  (let ((temporary (merge-pathnames "physical-reseed.follow.tmp" root))
        (final (merge-pathnames "physical-reseed.follow" root)))
    (when (pg::physical-adoption-path-present-p temporary) (delete-file temporary))
    (unless (equalp (pg::physical-reseed-follow-image record) (pg::recovery-read-bytes final))
      (reseed-test-replace-follow-record root record))
    (pg::fsync-directory root)))

(deftest reseed-retirement-crash-child-cache-retains-source-directory-hierarchy
    (with-physical-store-directory (driver)
      (let* ((cache (merge-pathnames "cache/" driver))
             (arguments (retirement-intent-test-child-arguments
                         driver :after-retirement-rename cache (merge-pathnames "marker" driver)))
             (*package* (find-package :cl-user))
             (*read-eval* nil)
             (forms (loop for (flag value) on (nthcdr 4 arguments) by #'cddr
                          when (string= flag "--eval") collect (read-from-string value)))
             (form (find 'asdf:initialize-output-translations forms :key #'first))
             (configuration (second (second form)))
             (destination (second (second configuration))))
        (ok (stringp destination))
        (ok (equal (namestring cache) destination)))))

(deftest reseed-retirement-crash-baseline-allows-only-the-lock-ctime-change
    (with-physical-store-directory (root)
      (let ((path (merge-pathnames ".pg_lisp.lock" root)))
        (reseed-follow-owner-test-write path #(1))
        (let ((before (retirement-intent-test-nonjournal-facts root))
              (ctime (sb-posix:stat-ctime (sb-posix:stat path))))
          (sleep 1.1)
          (let ((fd (sb-posix:open (namestring path) sb-posix:o-rdonly)))
            (unwind-protect (sb-posix:fchmod fd #o600) (sb-posix:close fd)))
          (ok (/= ctime (sb-posix:stat-ctime (sb-posix:stat path))))
          (ok (reseed-activation-layout-facts-equal-p before (retirement-intent-test-nonjournal-facts root)))
          (sb-posix:chmod (namestring path) #o640)
          (ok (not (reseed-activation-layout-facts-equal-p before (retirement-intent-test-nonjournal-facts root))))
          (sb-posix:chmod (namestring path) #o600)
          (with-open-file (out path :direction :output :if-exists :overwrite :element-type '(unsigned-byte 8))
            (write-byte 2 out))
          (ok (not (reseed-activation-layout-facts-equal-p before (retirement-intent-test-nonjournal-facts root))))))))

(defun retirement-intent-test-child-arguments (root point cache marker &optional (operation :initial))
  (let* ((directories
           (remove-duplicates
            (remove nil (mapcar #'asdf:system-source-directory (asdf:already-loaded-systems)))
            :test #'equal))
         (registry `(:source-registry
                     ,@(mapcar (lambda (directory) `(:directory ,directory)) directories)
                     :ignore-inherited-configuration))
         (forms
           (list
            '(require :asdf)
            `(asdf:initialize-source-registry ',registry)
            `(asdf:initialize-output-translations
              '(:output-translations (t ,(namestring cache)) :ignore-inherited-configuration))
            '(asdf:load-system "pg-physical-tests")
            `(let ((pg::*physical-reseed-follow-test-hook*
                     (lambda (event path)
                       (declare (ignore path))
                       (when (eq event ,point)
                         (with-open-file (out ,marker :direction :output :if-exists :error)
                           (write (list (sb-posix:getpid) ,point) :stream out :readably t))
                         (sb-posix:kill (sb-posix:getpid) sb-posix:sigkill)
                         (error "retirement child SIGKILL returned")))))
               (format t "~%RETIREMENT-CRASH-CHILD ~d ~s ~s~%" (sb-posix:getpid) ,root ,point)
               (finish-output)
               (call-with-retirement-intent-published-owner
                ,root
                (lambda (owner directory root-fd snapshot)
                  (declare (ignore directory))
                  (let* ((record (getf snapshot :record))
                         (candidate
                           (pg::physical-reseed-follow-retirement-next-record
                            record (pg::physical-reseed-follow-retirement-next-reference root-fd record)))
                         (pg::*physical-reseed-follow-write-limit*
                           (ceiling (length (pg::physical-reseed-follow-image candidate)) 2)))
                    ,(ecase operation
                       (:initial '(pg::physical-reseed-follow-retirement-publish-initial owner))
                       (:archive '(pg::physical-reseed-follow-retirement-archive-install owner))
                       (:attempt '(pg::physical-reseed-follow-retirement-archive-attempt owner))
                       (:terminal '(pg::physical-reseed-follow-retirement-publish-terminal owner))))))
               (error "retirement child did not reach its crash point")))))
    (let ((*package* (find-package :cl-user))
          (*print-length* nil) (*print-level* nil) (*print-readably* t))
      (append '("--noinform" "--no-sysinit" "--no-userinit" "--non-interactive")
              (loop for form in forms append (list "--eval" (write-to-string form)))))))

(defun run-retirement-intent-test-crash-child
    (root point cache marker &key (timeout 300) (operation :initial) argument-builder
                               (output (make-pathname :type "log" :defaults marker)))
  (let ((process nil) (pid nil))
    (unwind-protect
         (progn
           (sb-sys:without-interrupts
             (setf process
                   (sb-ext:run-program
                    (namestring sb-ext:*runtime-pathname*)
                    (if argument-builder
                        (funcall argument-builder root point cache marker)
                        (case operation
                          (:initial (retirement-intent-test-child-arguments root point cache marker))
                          (:receipt (receipt-test-crash-child-arguments root point cache marker))
                          (:receipt-consumption
                           (receipt-test-crash-child-arguments root point cache marker :receipt-consumption))
                          (otherwise (retirement-intent-test-child-arguments root point cache marker operation))))
                    :search t :wait nil :output output :error :output :if-output-exists :error)
                   pid (sb-ext:process-pid process)))
           (format t "~%RETIREMENT-CRASH-OWNED-CHILD ~d ~s ~s~%" pid root point)
           (finish-output)
           (loop with deadline = (+ (get-internal-real-time) (* timeout internal-time-units-per-second))
                 while (member (sb-ext:process-status process) '(:running :stopped))
                 do (when (>= (get-internal-real-time) deadline)
                      (error "retirement crash child did not exit within ~a seconds" timeout))
                    (sleep 0.05))
           (sb-ext:process-wait process)
           (unless (and (eq :signaled (sb-ext:process-status process))
                        (= sb-posix:sigkill (sb-ext:process-exit-code process)))
             (error "Retirement crash child exited with status ~s, code ~s. Output: ~s"
                    (sb-ext:process-status process) (sb-ext:process-exit-code process) output))
           (with-open-file (input marker)
             (let ((*read-eval* nil) (*package* (find-package :cl-user)))
               (assert (equal (list pid point) (read input)))
               (assert (eq :eof (read input nil :eof)))))
           (format t "~%RETIREMENT-CRASH-VERIFIED-CHILD ~d ~s ~d ~s ~s~%"
                   pid (sb-ext:process-status process) (sb-ext:process-exit-code process) root point)
           (finish-output)
           pid)
      (when process
        (when (member (sb-ext:process-status process) '(:running :stopped))
          (sb-ext:process-kill process sb-posix:sigkill))
        (sb-ext:process-wait process)
        (sb-ext:process-close process)))))

(deftest reseed-retirement-crash-child-timeout-kills-reaps-and-closes-the-owned-process
    (with-physical-store-directory (driver)
      (let ((original-arguments (symbol-function 'retirement-intent-test-child-arguments))
            (original-run (symbol-function 'sb-ext:run-program))
            (original-close (symbol-function 'sb-ext:process-close))
            (captured nil) (closed 0) (started 0))
        (sb-ext:with-unlocked-packages (:sb-ext)
          (unwind-protect
               (progn
                 (setf (symbol-function 'retirement-intent-test-child-arguments)
                       (lambda (&rest values)
                         (declare (ignore values))
                         '("--noinform" "--no-sysinit" "--no-userinit" "--non-interactive" "--eval" "(sleep 60)"))
                       (symbol-function 'sb-ext:run-program)
                       (lambda (&rest values)
                         (incf started)
                         (setf captured (apply original-run values)))
                       (symbol-function 'sb-ext:process-close)
                       (lambda (process)
                         (when (eq process captured) (incf closed))
                         (funcall original-close process)))
                 (ok (handler-case
                         (progn
                           (run-retirement-intent-test-crash-child
                            driver :after-retirement-rename (merge-pathnames "cache/" driver)
                            (merge-pathnames "marker" driver) :timeout 0.05)
                           nil)
                       (error (condition) (search "did not exit within" (princ-to-string condition))))))
            (setf (symbol-function 'retirement-intent-test-child-arguments) original-arguments
                  (symbol-function 'sb-ext:run-program) original-run
                  (symbol-function 'sb-ext:process-close) original-close)))
        (ok (= 1 started))
        (ok (= 1 closed))
        (ok (eq :signaled (sb-ext:process-status captured)))
        (ok (= sb-posix:sigkill (sb-ext:process-exit-code captured))))))

(defparameter *retirement-archive-test-effect-points*
  '(:after-retirement-archive-alias-fsync
    :after-retirement-archive-baseline-root-fsync
    :after-retirement-archive-inode-fsync
    :after-retirement-archive-link
    :after-retirement-archive-old-final-fsync
    :after-retirement-archive-root-fsync
    :after-retirement-archive-saved-fsync
    :after-retirement-archive-source-fsync
    :after-retirement-archive-unlink
    :after-retirement-candidate-fsync
    :after-retirement-directory-fsync
    :after-retirement-old-final-fsync
    :after-retirement-predecessor-directory-fsync
    :after-retirement-rename
    :after-retirement-temporary-create
    :after-retirement-temporary-fsync
    :after-retirement-write-chunk
    :before-retirement-archive-alias-fsync
    :before-retirement-archive-baseline-root-fsync
    :before-retirement-archive-inode-fsync
    :before-retirement-archive-link
    :before-retirement-archive-old-final-fsync
    :before-retirement-archive-root-fsync
    :before-retirement-archive-saved-fsync
    :before-retirement-archive-source-fsync
    :before-retirement-archive-unlink
    :before-retirement-candidate-fsync
    :before-retirement-directory-fsync
    :before-retirement-old-final-fsync
    :before-retirement-predecessor-directory-fsync
    :before-retirement-rename
    :before-retirement-temporary-create
    :before-retirement-temporary-fsync))

(defun call-with-retirement-intent-published-owner (root function &optional observer)
  (let ((pg::*pgdata* root) (pg::*postmaster-data-lock* nil)
                            (pg::*postmaster-pid-stream* nil) (pg::*postmaster-pid-directory* nil)
                            (pg::*postmaster-pid-inode* nil) (pg::*postmaster-start-time* nil)
                            (pg::*postmaster-start-timestamp* nil) (pg::*postmaster-pid-host* nil)
                            (pg::*postmaster-pid-port* nil) (hooks sb-ext:*exit-hooks*)
                            (before nil) (after nil))
    (unwind-protect
         (pg::postmaster-own-data-directory
          "127.0.0.1" 5439
          :startup-observer
          (lambda (lock phase)
            (when observer (funcall observer :enter phase))
            (multiple-value-prog1
                (if (eq phase :before-pid)
                    (setf before (pg::physical-reseed-follow-startup-observation lock phase))
                    (setf after (pg::physical-reseed-follow-startup-observation lock phase before)))
              (when observer (funcall observer :leave phase))))
          :startup-reconcile
          (lambda ()
            (pg::call-with-physical-reseed-follow-retirement-startup-owner
             after
             (lambda (owner)
               (pg::call-with-physical-reseed-follow-retirement-startup-root
                owner
                (lambda (root-fd check)
                  (funcall check)
                  (let ((snapshot (pg::physical-reseed-follow-snapshot-at root-fd)))
                    (pg::physical-reseed-follow-check-snapshot
                     root-fd (getf (pg::retirement-startup-evidence owner) :snapshot))
                    (funcall function owner root root-fd snapshot))))))))
      (unwind-protect
           (when pg::*postmaster-pid-stream* (pg::postmaster-remove-pid-file))
        (when pg::*postmaster-data-lock* (close pg::*postmaster-data-lock*))
        (setf sb-ext:*exit-hooks* hooks)))))

(defun call-with-retirement-intent-test-owner (function &optional before-startup (kind :same-timeline))
  (call-with-reseed-retirement-observation-fixture
   kind
   (lambda (offline root workspace root-fd snapshot check)
     (declare (ignore workspace check))
     (close (pg::physical-adoption-owner-lock offline))
     (setf (pg::physical-adoption-owner-active-p offline) nil)
     (when before-startup (funcall before-startup root root-fd snapshot))
     (call-with-retirement-intent-published-owner root function))))

(defun check-retirement-operation-busy-cuts (owner)
  (dolist (mode '(:error :throw :interrupt))
    (let ((entered nil) (fired nil))
      (unwind-protect
           (let ((pg::*physical-reseed-follow-test-hook*
                   (lambda (event path)
                     (declare (ignore path))
                     (when (eq event :after-retirement-operation-busy)
                       (setf fired t)
                       (ecase mode
                         (:error (error "retirement busy cut"))
                         (:throw (throw 'retirement-busy-cut :cut))
                         (:interrupt
                          (sb-thread:interrupt-thread
                           sb-thread:*current-thread*
                           (lambda () (throw 'retirement-busy-cut :cut)))))))))
             (ok (eq :cut
                     (catch 'retirement-busy-cut
                       (handler-case
                           (pg::call-with-physical-reseed-follow-retirement-operation
                            owner (lambda () (setf entered t)))
                         (error (condition)
                           (if (search "retirement busy cut" (princ-to-string condition))
                               :cut (error condition)))))))
             (ok fired)
             (ok (not entered))
             (let ((busy (pg::retirement-startup-busy-p owner)))
               (ok (null busy))))
        (setf (pg::retirement-startup-busy-p owner) nil)))))

(deftest reseed-retirement-operation-blocks-reentry-and-retains-uncertainty
    (call-with-retirement-intent-test-owner
     (lambda (owner root root-fd snapshot)
       (declare (ignore root root-fd snapshot))
       (check-retirement-operation-busy-cuts owner)
       (let ((entered nil))
         (ok (eq :finished
                 (pg::call-with-physical-reseed-follow-retirement-operation
                  owner
                  (lambda ()
                    (ok (funcall (symbol-function 'pg::retirement-startup-busy-p) owner))
                    (ok (handler-case
                            (progn
                              (pg::call-with-physical-reseed-follow-retirement-operation
                               owner (lambda () (setf entered t)))
                              nil)
                          (error (condition) (search "busy or uncertain" (princ-to-string condition)))))
                    :finished))))
         (ok (not entered))
         (ok (not (funcall (symbol-function 'pg::retirement-startup-busy-p) owner))))
       (dolist (mode '(:error :throw :interrupt))
         (ok
          (eq :cut
              (catch 'retirement-operation-cut
                (handler-case
                    (pg::call-with-physical-reseed-follow-retirement-operation
                     owner
                     (lambda ()
                       (ecase mode
                         (:error (error "retirement operation cut"))
                         (:throw (throw 'retirement-operation-cut :cut))
                         (:interrupt
                          (sb-thread:interrupt-thread
                           sb-thread:*current-thread*
                           (lambda () (throw 'retirement-operation-cut :cut)))))))
                  (error (condition)
                    (if (search "retirement operation cut" (princ-to-string condition))
                        :cut (error condition)))))))
         (ok (not (funcall (symbol-function 'pg::retirement-startup-busy-p) owner)))
         (ok (not (funcall (symbol-function 'pg::retirement-startup-uncertain-p) owner))))
       (let ((escaped nil))
         (ok (handler-case
                 (progn
                   (pg::call-with-physical-reseed-follow-retirement-startup-owner
                    (list :branch :retirement :evidence (pg::retirement-startup-evidence owner))
                    (lambda (inner)
                      (setf escaped inner)
                      (funcall (fdefinition '(setf pg::retirement-startup-uncertain-p)) t inner)
                      :unfinished))
                   nil)
               (error (condition) (search "busy or uncertain" (princ-to-string condition)))))
         (ok escaped)
         (ok (not (pg::retirement-startup-active-p escaped)))
         (ok (pg::physical-reseed-follow-retirement-check-startup-owner owner)))
       (unwind-protect
            (progn
              (ok (handler-case
                      (progn
                        (pg::call-with-physical-reseed-follow-retirement-operation
                         owner
                         (lambda ()
                           (funcall (fdefinition '(setf pg::retirement-startup-uncertain-p)) t owner)
                           :unfinished))
                        nil)
                    (error (condition) (search "durable reconciliation" (princ-to-string condition)))))
              (ok (funcall (symbol-function 'pg::retirement-startup-uncertain-p) owner))
              (ok (not (funcall (symbol-function 'pg::retirement-startup-busy-p) owner))))
         (funcall (fdefinition '(setf pg::retirement-startup-uncertain-p)) nil owner))
       (unwind-protect
            (progn
              (ok (handler-case
                      (progn
                        (pg::call-with-physical-reseed-follow-retirement-operation
                         owner
                         (lambda ()
                           (funcall (fdefinition '(setf pg::retirement-startup-uncertain-p)) t owner)
                           (error "uncertain operation cut")))
                        nil)
                    (error (condition) (search "uncertain operation cut" (princ-to-string condition)))))
              (ok (not (funcall (symbol-function 'pg::retirement-startup-busy-p) owner)))
              (ok (funcall (symbol-function 'pg::retirement-startup-uncertain-p) owner))
              (let ((entered nil))
                (ok (handler-case
                        (progn
                          (pg::call-with-physical-reseed-follow-retirement-operation
                           owner (lambda () (setf entered t)))
                          nil)
                      (error (condition) (search "busy or uncertain" (princ-to-string condition)))))
                (ok (not entered))))
         (funcall (fdefinition '(setf pg::retirement-startup-uncertain-p)) nil owner)))))

(deftest reseed-retirement-startup-owner-printing-keeps-handover-evidence-private
    (let* ((secret "retirement-owner-print-test-secret")
           (owner (pg::make-physical-reseed-follow-retirement-startup-owner
                   :evidence (list :snapshot (list :record (list :private-test-value secret)))))
           (*print-level* nil) (*print-length* nil) (*print-readably* nil)
           (text (write-to-string owner)))
      (ok (search "physical-reseed-follow-retirement-startup-owner" (string-downcase text)))
      (ok (not (search secret text)))))

(deftest reseed-retirement-held-file-facts-survive-unlink-and-require-the-mount
    (with-physical-store-directory (root)
      (let* ((path (merge-pathnames "retirement-held-test" root))
             (root-fd (pg::physical-backup-open-directory root)))
        (unwind-protect
             (with-open-file (stream path :direction :io :if-exists :error
                                          :element-type '(unsigned-byte 8))
               (write-sequence #(1 2 3) stream)
               (finish-output stream)
               (let* ((fd (sb-sys:fd-stream-fd stream))
                      (mount (pg::physical-adoption-install-mount-id nil :directory-fd root-fd))
                      (named (pg::physical-reseed-install-old-observe root-fd "retirement-held-test" mount))
                      (before (pg::physical-reseed-follow-retirement-held-file-facts fd mount)))
                 (ok (equal (rest named) before))
                 (ok (= 1 (fourth before)))
                 (ok
                  (handler-case
                      (progn (pg::physical-reseed-follow-retirement-held-file-facts fd (1+ mount)) nil)
                    (error (condition) (search "target mount" (princ-to-string condition)))))
                 (delete-file path)
                 (let ((after (pg::physical-reseed-follow-retirement-held-file-facts fd mount)))
                   (ok (zerop (fourth after)))
                   (ok (equal (subseq before 0 3) (subseq after 0 3)))
                   (ok (equal (subseq before 4 7) (subseq after 4 7)))
                   (ok (not (probe-file path))))))
          (sb-posix:close root-fd)))))

(deftest reseed-retirement-journal-checks-parent-before-descriptor-use
    (let ((entered nil))
      (ok
       (eq :parent
           (catch 'retirement-journal-parent
             (pg::call-with-physical-reseed-follow-retirement-journal
              nil "physical-reseed.follow" nil
              (lambda (stream state)
                (declare (ignore stream state))
                (setf entered t))
              (lambda () (throw 'retirement-journal-parent :parent))))))
      (ok (not entered))))

(defun check-retirement-journal-open-cuts (root-fd snapshot check)
  (let ((original (symbol-function 'pg::physical-image-openat)))
    (dolist (mode '(:error :throw :interrupt))
      (let ((held nil) (injected nil) (entered nil))
        (unwind-protect
             (progn
               (setf (symbol-function 'pg::physical-image-openat)
                     (lambda (&rest arguments)
                       (let ((fd (apply original arguments)))
                         (when (and (equal (second arguments) "physical-reseed.follow")
                                    (not (minusp fd)))
                           (setf held fd))
                         fd)))
               (let ((pg::*physical-reseed-follow-test-hook*
                       (lambda (point path)
                         (declare (ignore path))
                         (when (eq point :after-retirement-journal-open)
                           (setf injected t)
                           (ecase mode
                             (:error (error "retirement journal open cut"))
                             (:throw (throw 'retirement-journal-open-cut :cut))
                             (:interrupt
                              (sb-thread:interrupt-thread
                               sb-thread:*current-thread*
                               (lambda () (throw 'retirement-journal-open-cut :cut)))))))))
                 (ok
                  (eq :cut
                      (catch 'retirement-journal-open-cut
                        (handler-case
                            (pg::call-with-physical-reseed-follow-retirement-journal
                             root-fd "physical-reseed.follow" snapshot
                             (lambda (stream state)
                               (declare (ignore stream state))
                               (setf entered t))
                             check)
                          (error (condition)
                            (if (search "retirement journal open cut" (princ-to-string condition))
                                :cut (error condition)))))))))
          (setf (symbol-function 'pg::physical-image-openat) original))
        (ok injected)
        (ok (not entered))
        (ok (and held (handler-case (progn (sb-posix:fstat held) nil)
                        (sb-posix:syscall-error () t))))
        (ok (funcall check))
        (ok (pg::postmaster-pid-owned-p))))))

(deftest reseed-retirement-journal-scope-binds-the-held-file-and-closes-it-on-exit
    (call-with-retirement-intent-test-owner
     (lambda (owner root fixture-fd snapshot)
       (declare (ignore root fixture-fd))
       (pg::call-with-physical-reseed-follow-retirement-operation
        owner
        (lambda ()
          (pg::call-with-physical-reseed-follow-retirement-startup-root
           owner
           (lambda (root-fd check)
             (check-retirement-journal-open-cuts root-fd snapshot check)
             (dolist (mode '(:normal :error :throw :interrupt))
               (let ((held nil) (stream nil))
                 (ok
                  (eq :finished
                      (catch 'retirement-journal-cut
                        (handler-case
                            (pg::call-with-physical-reseed-follow-retirement-journal
                             root-fd "physical-reseed.follow" snapshot
                             (lambda (opened state)
                               (setf stream opened held (sb-sys:fd-stream-fd opened))
                               (ok (equal snapshot state))
                               (ok (logbitp 0 (sb-posix:fcntl held sb-posix:f-getfd)))
                               (ecase mode
                                 (:normal :finished)
                                 (:error (error "retirement journal cut"))
                                 (:throw (throw 'retirement-journal-cut :finished))
                                 (:interrupt
                                  (sb-thread:interrupt-thread
                                   sb-thread:*current-thread*
                                   (lambda () (throw 'retirement-journal-cut :finished))))))
                             check)
                          (error (condition)
                            (if (search "retirement journal cut" (princ-to-string condition))
                                :finished (error condition)))))))
                 (ok (not (open-stream-p stream)))
                 (ok (handler-case (progn (sb-posix:fstat held) nil)
                       (sb-posix:syscall-error () t)))
                 (ok (funcall check))
                 (ok (pg::postmaster-pid-owned-p)))))))))))

(deftest reseed-retirement-journal-rejects-same-record-name-replacement
    (call-with-retirement-intent-test-owner
     (lambda (owner root fixture-fd snapshot)
       (declare (ignore fixture-fd))
       (pg::call-with-physical-reseed-follow-retirement-operation
        owner
        (lambda ()
          (pg::call-with-physical-reseed-follow-retirement-startup-root
           owner
           (lambda (root-fd check)
             (let ((original-open (symbol-function 'pg::physical-image-openat))
                   (final (merge-pathnames "physical-reseed.follow" root))
                   (backup (merge-pathnames "retirement-test-held-original" root))
                   (bytes (pg::recovery-read-bytes (merge-pathnames "physical-reseed.follow" root)))
                   (held nil) (injected nil) (entered nil))
               (unwind-protect
                    (progn
                      (setf (symbol-function 'pg::physical-image-openat)
                            (lambda (&rest arguments)
                              (let ((fd (apply original-open arguments)))
                                (when (and (equal (second arguments) "physical-reseed.follow")
                                           (not (minusp fd)))
                                  (setf held fd))
                                fd)))
                      (let ((pg::*physical-reseed-follow-test-hook*
                              (lambda (point path)
                                (declare (ignore path))
                                (when (eq point :after-retirement-journal-open)
                                  (sb-posix:rename (namestring final) (namestring backup))
                                  (setf injected t)
                                  (reseed-follow-owner-test-write final bytes)))))
                        (ok
                         (handler-case
                             (progn
                               (pg::call-with-physical-reseed-follow-retirement-journal
                                root-fd "physical-reseed.follow" snapshot
                                (lambda (stream state)
                                  (declare (ignore stream state))
                                  (setf entered t))
                                check)
                               nil)
                           (error (condition)
                             (search "differs from its held descriptor" (princ-to-string condition))))))
                      (ok injected)
                      (ok (not entered))
                      (ok (and held (handler-case (progn (sb-posix:fstat held) nil)
                                      (sb-posix:syscall-error () t))))
                      (ok (equalp bytes (pg::recovery-read-bytes final)))
                      (ok (/= (sb-posix:stat-ino (sb-posix:stat (namestring final)))
                              (sb-posix:stat-ino (sb-posix:stat (namestring backup)))))
                      (ok (funcall check))
                      (ok (pg::postmaster-pid-owned-p)))
                 (setf (symbol-function 'pg::physical-image-openat) original-open)
                 (when injected
                   (when (probe-file final) (delete-file final))
                   (sb-posix:rename (namestring backup) (namestring final))))))))))))
