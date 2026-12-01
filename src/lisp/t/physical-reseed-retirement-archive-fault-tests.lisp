;;;; physical-reseed-retirement-archive-fault-tests.lisp -- Archive nonlocal exits, syscall failures, and proof rechecks.

(in-package #:pg-physical-tests)

(defun retirement-archive-test-plan (root-fd record step)
  (let ((saved (unless (zerop step)
                 (pg::physical-backup-open-directory
                  (merge-pathnames "saved/" (getf (getf (getf record :configuration) :workspace) :directory))))))
    (unwind-protect
         (getf (if saved
                   (pg::physical-reseed-install-read-archive-at root-fd saved)
                   (pg::physical-reseed-install-read-at root-fd "physical-reseed.install"))
               :plan)
      (when saved (sb-posix:close saved)))))

(defun check-retirement-archive-test-cut (root record point mode &optional (step 0))
  (let ((name (ecase step (0 "physical-reseed.install") (1 "physical-reseed.attempt")))
        (archive (if (zerop step)
                     #'pg::physical-reseed-follow-retirement-archive-install
                     #'pg::physical-reseed-follow-retirement-archive-attempt)))
    (retirement-archive-test-reset root record name)
    (catch 'retirement-archive-cut-checked
      (call-with-retirement-intent-published-owner
       root
       (lambda (owner directory root-fd snapshot)
         (declare (ignore directory))
         (let* ((workspace (pathname (getf (getf (getf record :configuration) :workspace) :directory)))
                (plan (retirement-archive-test-plan root-fd record step))
                (auxiliaries (mapcar (lambda (key) (pathname (getf (getf plan key) :directory)))
                                     '(:incoming :quarantine)))
                (baseline (retirement-archive-test-invariants root workspace auxiliaries name))
                (original-row (pg::physical-reseed-install-old-observe
                               root-fd name
                               (pg::physical-adoption-install-mount-id nil :directory-fd root-fd)))
                (original-bytes (lineage-test-bytes (merge-pathnames name root)))
                (candidate (pg::physical-reseed-follow-retirement-next-record
                            record (getf (getf record :retirement) :attempt-file)))
                (bytes (pg::physical-reseed-follow-image candidate))
                (pg::*physical-reseed-follow-write-limit* (ceiling (length bytes) 2))
                (injected nil)
                (pg::*physical-reseed-follow-test-hook*
                  (lambda (event path)
                    (declare (ignore path))
                    (when (and (eq event point) (not injected))
                      (setf injected t)
                      (ecase mode
                        (:error (error "injected retirement archive cut"))
                        (:throw (throw 'retirement-archive-injected-cut :cut))
                        (:interrupt
                         (sb-thread:interrupt-thread
                          sb-thread:*current-thread*
                          (lambda () (error "injected retirement archive cut")))))))))
           (let ((outcome
                   (catch 'retirement-archive-injected-cut
                     (handler-case
                         (progn (funcall archive owner) :returned)
                       (error (condition)
                         (if (search "injected retirement archive cut" (princ-to-string condition))
                             :error
                             (progn
                               (format t "~%RETIREMENT-ARCHIVE-UNEXPECTED-CUT-ERROR ~s ~s ~a~%"
                                       point mode condition)
                               :wrong-error)))))))
             (ok (eq (if (eq mode :throw) :cut :error) outcome)))
           (ok injected)
           (ng (pg::retirement-startup-busy-p owner))
           (ok (pg::retirement-startup-uncertain-p owner))
           (ok (handler-case
                   (progn (funcall archive owner) nil)
                 (error (condition) (search "busy or uncertain" (princ-to-string condition)))))
           (ok (equal snapshot (getf (pg::retirement-startup-evidence owner) :snapshot)))
           (ok (pg::postmaster-pid-owned-p))
           (check-retirement-archive-test-location
            root-fd record
            (cond ((member point '(:after-retirement-archive-old-final-fsync
                                   :after-retirement-archive-baseline-root-fsync
                                   :after-retirement-archive-source-fsync)) :source)
                  ((member point '(:after-retirement-archive-link
                                   :after-retirement-archive-alias-fsync
                                   :after-retirement-archive-saved-fsync)) :alias)
                  (t :saved))
            original-row original-bytes name)
           (let* ((actual (pg::physical-reseed-follow-snapshot-at root-fd))
                  (temporary (merge-pathnames "physical-reseed.follow.tmp" root))
                  (renamed (member point '(:after-retirement-rename :after-retirement-candidate-fsync
                                           :after-retirement-directory-fsync :after-retirement-readback))))
             (if renamed
                 (progn (ok (equal candidate (getf actual :record))) (ng (probe-file temporary)))
                 (progn
                   (ok (equal snapshot actual))
                   (cond
                     ((eq point :after-retirement-temporary-create)
                      (ok (zerop (length (pg::read-bounded-regular-file temporary 1 :minimum 0)))))
                     ((eq point :after-retirement-write-chunk)
                      (ok (equalp (subseq bytes 0 (ceiling (length bytes) 2)) (lineage-test-bytes temporary))))
                     ((eq point :after-retirement-temporary-fsync)
                      (ok (equalp bytes (lineage-test-bytes temporary))))
                     (t (ng (probe-file temporary)))))))
           (ok (reseed-activation-layout-facts-equal-p
                baseline (retirement-archive-test-invariants root workspace auxiliaries name)))
           (throw 'retirement-archive-cut-checked :checked)))))))

(deftest reseed-retirement-install-archive-fences-error-throw-and-self-interrupt-cuts
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (offline root workspace root-fd initial check)
       (declare (ignore workspace check))
       (close (pg::physical-adoption-owner-lock offline))
       (setf (pg::physical-adoption-owner-active-p offline) nil)
       (let ((record (prepare-retirement-install-archive-test root root-fd initial :source)))
         (dolist (point '(:after-retirement-archive-old-final-fsync
                          :after-retirement-archive-baseline-root-fsync
                          :after-retirement-archive-source-fsync
                          :after-retirement-archive-link
                          :after-retirement-archive-alias-fsync
                          :after-retirement-archive-saved-fsync
                          :after-retirement-archive-unlink
                          :after-retirement-archive-inode-fsync
                          :after-retirement-archive-root-fsync
                          :after-retirement-old-final-fsync
                          :after-retirement-predecessor-directory-fsync
                          :after-retirement-temporary-create
                          :after-retirement-write-chunk
                          :after-retirement-temporary-fsync
                          :after-retirement-rename
                          :after-retirement-candidate-fsync
                          :after-retirement-directory-fsync
                          :after-retirement-readback))
           (ok (eq :checked (check-retirement-archive-test-cut root record point :error))))
         (dolist (mode '(:throw :interrupt))
           (dolist (point '(:after-retirement-archive-old-final-fsync
                            :after-retirement-archive-link
                            :after-retirement-archive-saved-fsync
                            :after-retirement-archive-unlink
                            :after-retirement-temporary-create
                            :after-retirement-readback))
             (ok (eq :checked (check-retirement-archive-test-cut root record point mode)))))
         (retirement-archive-test-reset root record)))))

(deftest reseed-retirement-attempt-archive-fences-error-throw-and-self-interrupt-cuts
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (offline root workspace root-fd initial check)
       (declare (ignore workspace check))
       (close (pg::physical-adoption-owner-lock offline))
       (setf (pg::physical-adoption-owner-active-p offline) nil)
       (let ((record (prepare-retirement-attempt-archive-test root root-fd initial :source)))
         (dolist (mode '(:error :throw :interrupt))
           (dolist (point '(:after-retirement-archive-link
                            :after-retirement-archive-saved-fsync
                            :after-retirement-archive-unlink
                            :after-retirement-archive-root-fsync
                            :after-retirement-temporary-fsync
                            :after-retirement-rename))
             (ok (eq :checked (check-retirement-archive-test-cut root record point mode 1)))))
         (retirement-archive-test-reset root record "physical-reseed.attempt")))))

(defun check-retirement-archive-syscall-failure (root record case &optional (step 0))
  (let ((name (ecase step (0 "physical-reseed.install") (1 "physical-reseed.attempt")))
        (archive (if (zerop step)
                     #'pg::physical-reseed-follow-retirement-archive-install
                     #'pg::physical-reseed-follow-retirement-archive-attempt)))
    (destructuring-bind (operation event occurrence geometry final-step temporary-state role after-real) case
      (retirement-archive-test-reset root record name)
      (catch 'retirement-archive-syscall-checked
        (call-with-retirement-intent-published-owner
         root
         (lambda (owner directory root-fd snapshot)
           (declare (ignore directory snapshot))
           (let* ((syscall (symbol-function operation))
                  (run (symbol-function 'pg::physical-reseed-follow-retirement-archive-run))
                  (captured nil) (armed nil) (seen 0) (failures 0)
                  (workspace (pathname (getf (getf (getf record :configuration) :workspace) :directory)))
                  (plan (retirement-archive-test-plan root-fd record step))
                  (auxiliaries (mapcar (lambda (key) (pathname (getf (getf plan key) :directory)))
                                       '(:incoming :quarantine)))
                  (baseline (retirement-archive-test-invariants root workspace auxiliaries name))
                  (original-row (pg::physical-reseed-install-old-observe
                                 root-fd name
                                 (pg::physical-adoption-install-mount-id nil :directory-fd root-fd)))
                  (original-bytes (lineage-test-bytes (merge-pathnames name root))))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'pg::physical-reseed-follow-retirement-archive-run)
                          (lambda (witness) (setf captured witness) (funcall run witness))
                          (symbol-function operation)
                          (lambda (&rest arguments)
                            (when armed
                              (setf armed nil)
                              (let* ((intent (pg::retirement-archive-intent captured))
                                     (root (pg::physical-reseed-follow-retirement-archive-directory captured :root))
                                     (saved (pg::physical-reseed-follow-retirement-archive-directory captured :saved))
                                     (expected
                                       (ecase role
                                         (:file (list (sb-sys:fd-stream-fd (pg::retirement-archive-stream captured))))
                                         (:old-final (list (sb-sys:fd-stream-fd (pg::retirement-intent-old-stream intent))))
                                         (:temporary (list (pg::retirement-intent-temporary-fd intent)))
                                         (:root (list root))
                                         (:saved (list saved))
                                         (:link (list root name saved name 0))
                                         (:unlink (list root name 0)))))
                                (unless (equal arguments expected) (error "wrong archive syscall injection site"))
                                (incf failures)
                                (when after-real
                                  (unless (zerop (apply syscall arguments))
                                    (error "real archive namespace syscall failed before injection")))
                                (error 'sb-posix:syscall-error :name operation :errno sb-posix:eio)))
                            (apply syscall arguments)))
                    (let ((pg::*physical-reseed-follow-test-hook*
                            (lambda (point path)
                              (declare (ignore path))
                              (when (eq point event)
                                (incf seen)
                                (when (= seen occurrence) (setf armed t))))))
                      (ok (handler-case
                              (progn (funcall archive owner) nil)
                            (sb-posix:syscall-error (condition) (= sb-posix:eio (sb-posix:syscall-errno condition))))))
                    (ok (= occurrence seen))
                    (ok (= 1 failures))
                    (ng (pg::retirement-startup-busy-p owner))
                    (ok (pg::retirement-startup-uncertain-p owner))
                    (ok (handler-case
                            (progn (funcall archive owner) nil)
                          (error (condition) (search "busy or uncertain" (princ-to-string condition)))))
                    (let* ((actual (pg::physical-reseed-follow-snapshot-at root-fd))
                           (temporary (merge-pathnames "physical-reseed.follow.tmp" root))
                           (candidate (pg::physical-reseed-follow-retirement-next-record
                                       record (getf (getf record :retirement) :attempt-file))))
                      (ok (equal (if (zerop final-step) record candidate) (getf actual :record)))
                      (ecase temporary-state
                        (:absent (ng (probe-file temporary)))
                        (:complete
                         (ok (equalp (pg::physical-reseed-follow-image candidate) (lineage-test-bytes temporary))))))
                    (check-retirement-archive-test-location
                     root-fd record geometry original-row original-bytes name)
                    (ok (reseed-activation-layout-facts-equal-p
                         baseline (retirement-archive-test-invariants root workspace auxiliaries name))))
               (setf (symbol-function operation) syscall
                     (symbol-function 'pg::physical-reseed-follow-retirement-archive-run) run))
             (throw 'retirement-archive-syscall-checked :checked))))))))

(deftest reseed-retirement-install-archive-fences-each-real-effect-syscall-failure
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (offline root workspace root-fd initial check)
       (declare (ignore workspace check))
       (close (pg::physical-adoption-owner-lock offline))
       (setf (pg::physical-adoption-owner-active-p offline) nil)
       (let ((record (prepare-retirement-install-archive-test root root-fd initial :source)))
         (dolist (case '((sb-posix:fsync :before-retirement-archive-old-final-fsync 1 :source 0 :absent :old-final nil)
                         (sb-posix:fsync :before-retirement-archive-baseline-root-fsync 1 :source 0 :absent :root nil)
                         (sb-posix:fsync :before-retirement-archive-source-fsync 1 :source 0 :absent :file nil)
                         (sb-posix:fsync :before-retirement-archive-alias-fsync 1 :alias 0 :absent :file nil)
                         (sb-posix:fsync :before-retirement-archive-saved-fsync 1 :alias 0 :absent :saved nil)
                         (sb-posix:fsync :before-retirement-archive-inode-fsync 1 :saved 0 :absent :file nil)
                         (sb-posix:fsync :before-retirement-archive-saved-fsync 2 :saved 0 :absent :saved nil)
                         (sb-posix:fsync :before-retirement-archive-root-fsync 1 :saved 0 :absent :root nil)
                         (sb-posix:fsync :before-retirement-old-final-fsync 1 :saved 0 :absent :old-final nil)
                         (sb-posix:fsync :before-retirement-predecessor-directory-fsync 1 :saved 0 :absent :root nil)
                         (sb-posix:fsync :before-retirement-temporary-fsync 1 :saved 0 :complete :temporary nil)
                         (sb-posix:fsync :before-retirement-candidate-fsync 1 :saved 1 :absent :temporary nil)
                         (sb-posix:fsync :before-retirement-directory-fsync 1 :saved 1 :absent :root nil)
                         (pg::port-linkat :before-retirement-archive-link 1 :source 0 :absent :link nil)
                         (pg::port-linkat :before-retirement-archive-link 1 :alias 0 :absent :link t)
                         (pg::port-unlinkat :before-retirement-archive-unlink 1 :alias 0 :absent :unlink nil)
                         (pg::port-unlinkat :before-retirement-archive-unlink 1 :saved 0 :absent :unlink t)))
           (ok (eq :checked (check-retirement-archive-syscall-failure root record case))))
         (retirement-archive-test-reset root record)))))

(deftest reseed-retirement-attempt-archive-fences-real-effect-syscall-failures
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (offline root workspace root-fd initial check)
       (declare (ignore workspace check))
       (close (pg::physical-adoption-owner-lock offline))
       (setf (pg::physical-adoption-owner-active-p offline) nil)
       (let ((record (prepare-retirement-attempt-archive-test root root-fd initial :source)))
         (dolist (case '((sb-posix:fsync :before-retirement-archive-old-final-fsync 1 :source 0 :absent :old-final nil)
                         (sb-posix:fsync :before-retirement-archive-baseline-root-fsync 1 :source 0 :absent :root nil)
                         (sb-posix:fsync :before-retirement-archive-source-fsync 1 :source 0 :absent :file nil)
                         (sb-posix:fsync :before-retirement-archive-alias-fsync 1 :alias 0 :absent :file nil)
                         (sb-posix:fsync :before-retirement-archive-saved-fsync 1 :alias 0 :absent :saved nil)
                         (sb-posix:fsync :before-retirement-archive-inode-fsync 1 :saved 0 :absent :file nil)
                         (sb-posix:fsync :before-retirement-archive-saved-fsync 2 :saved 0 :absent :saved nil)
                         (sb-posix:fsync :before-retirement-archive-root-fsync 1 :saved 0 :absent :root nil)
                         (sb-posix:fsync :before-retirement-old-final-fsync 1 :saved 0 :absent :old-final nil)
                         (sb-posix:fsync :before-retirement-predecessor-directory-fsync 1 :saved 0 :absent :root nil)
                         (sb-posix:fsync :before-retirement-temporary-fsync 1 :saved 0 :complete :temporary nil)
                         (sb-posix:fsync :before-retirement-candidate-fsync 1 :saved 1 :absent :temporary nil)
                         (sb-posix:fsync :before-retirement-directory-fsync 1 :saved 1 :absent :root nil)
                         (pg::port-linkat :before-retirement-archive-link 1 :source 0 :absent :link nil)
                         (pg::port-linkat :before-retirement-archive-link 1 :alias 0 :absent :link t)
                         (pg::port-unlinkat :before-retirement-archive-unlink 1 :alias 0 :absent :unlink nil)
                         (pg::port-unlinkat :before-retirement-archive-unlink 1 :saved 0 :absent :unlink t)))
           (ok (eq :checked (check-retirement-archive-syscall-failure root record case 1))))
         (retirement-archive-test-reset root record "physical-reseed.attempt")))))

(deftest reseed-retirement-install-archive-fences-postcommit-store-cleanup-failure
    (check-retirement-archive-postcommit-cleanup :error))

(defun check-retirement-archive-postcommit-cleanup (mode)
  (ok
   (eq :checked
       (catch 'retirement-archive-cleanup-checked
         (call-with-retirement-intent-test-owner
          (lambda (owner root root-fd snapshot)
            (declare (ignore snapshot))
            (let ((close-store (symbol-function 'pg::physical-store-close))
                  (run (symbol-function 'pg::physical-reseed-follow-retirement-archive-run))
                  (captured-store nil) (captured-archive nil) (armed nil) (failures 0))
              (unwind-protect
                   (progn
                     (setf (symbol-function 'pg::physical-reseed-follow-retirement-archive-run)
                           (lambda (witness)
                             (setf captured-archive witness)
                             (funcall run witness))
                           (symbol-function 'pg::physical-store-close)
                           (lambda (store)
                             (when armed
                               (setf captured-store store)
                               (incf failures)
                               (ecase mode
                                 (:error (error "injected archive store cleanup failure"))
                                 (:throw (throw 'retirement-archive-cleanup-cut :cut))
                                 (:interrupt
                                  (sb-thread:interrupt-thread
                                   sb-thread:*current-thread*
                                   (lambda () (error "injected archive store cleanup failure")))
                                  (error "archive cleanup interrupt did not run"))))
                             (funcall close-store store)))
                     (let ((pg::*physical-reseed-follow-test-hook*
                             (lambda (event path)
                               (declare (ignore path))
                               (when (eq event :after-retirement-readback) (setf armed t)))))
                       (ok (eq (if (eq mode :throw) :cut :error)
                               (catch 'retirement-archive-cleanup-cut
                                 (handler-case
                                     (progn (pg::physical-reseed-follow-retirement-archive-install owner) nil)
                                   (error (condition)
                                     (when (search "injected archive store cleanup failure"
                                                   (princ-to-string condition))
                                       :error)))))))
                     (ok (= 1 failures))
                     (ng (pg::physical-store-closed-p captured-store))
                     (ng (pg::retirement-archive-active-p captured-archive))
                     (ng (open-stream-p (pg::retirement-archive-stream captured-archive)))
                     (ng (pg::retirement-startup-busy-p owner))
                     (ok (pg::retirement-startup-uncertain-p owner))
                     (let ((actual (pg::physical-reseed-follow-snapshot-at root-fd)))
                       (ok (= 1 (getf (getf (getf actual :record) :retirement) :step)))
                       (ok (equal actual (getf (pg::retirement-startup-evidence owner) :snapshot))))
                     (ng (probe-file (merge-pathnames "physical-reseed.follow.tmp" root)))
                     (ok (handler-case
                             (progn (pg::physical-reseed-follow-retirement-archive-install owner) nil)
                           (error (condition) (search "busy or uncertain" (princ-to-string condition))))))
                (setf (symbol-function 'pg::physical-store-close) close-store
                      (symbol-function 'pg::physical-reseed-follow-retirement-archive-run) run)
                (when captured-store (funcall close-store captured-store)))
              (ok (pg::physical-store-closed-p captured-store))
              (throw 'retirement-archive-cleanup-checked :checked)))
          (lambda (root root-fd snapshot)
            (prepare-retirement-install-archive-test root root-fd snapshot :source)))))))

(deftest reseed-retirement-install-archive-fences-postcommit-cleanup-nonlocal-exits
    (dolist (mode '(:throw :interrupt))
      (check-retirement-archive-postcommit-cleanup mode)))

(deftest reseed-retirement-install-archive-final-handover-rejects-a-replaced-published-journal
    (ok
     (eq :checked
         (catch 'retirement-archive-final-replacement-checked
           (call-with-retirement-intent-test-owner
            (lambda (owner root root-fd snapshot)
              (declare (ignore snapshot))
              (let ((publish (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held))
                    (replaced nil) (replacement-inode nil) (published-snapshot nil))
                (unwind-protect
                     (progn
                       (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held)
                             (lambda (witness &optional authority)
                               (multiple-value-bind (record actual) (funcall publish witness authority)
                                 (setf published-snapshot (pg::physical-adoption-attempt-value-copy actual))
                                 (reseed-test-replace-follow-record root record)
                                 (setf replaced t
                                       replacement-inode
                                       (sb-posix:stat-ino
                                        (sb-posix:lstat (namestring (merge-pathnames "physical-reseed.follow" root)))))
                                 (values record actual))))
                       (ok (handler-case
                               (progn (pg::physical-reseed-follow-retirement-archive-install owner) nil)
                             (error (condition)
                               (search "target follow final generation changed" (princ-to-string condition)))))
                       (ok replaced)
                       (ng (pg::retirement-startup-busy-p owner))
                       (ok (pg::retirement-startup-uncertain-p owner))
                       (let ((actual (pg::physical-reseed-follow-snapshot-at root-fd)))
                         (ok (= replacement-inode (second (getf actual :identity))))
                         (ok (/= replacement-inode (second (getf published-snapshot :identity))))
                         (ok (equal (getf actual :record) (getf published-snapshot :record)))
                         (ok (equal published-snapshot (getf (pg::retirement-startup-evidence owner) :snapshot))))
                       (ok (handler-case
                               (progn (pg::physical-reseed-follow-retirement-archive-install owner) nil)
                             (error (condition) (search "busy or uncertain" (princ-to-string condition))))))
                  (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held) publish))
                (throw 'retirement-archive-final-replacement-checked :checked)))
            (lambda (root root-fd snapshot)
              (prepare-retirement-install-archive-test root root-fd snapshot :source)))))))

(defun check-retirement-archive-late-bridge-mutation (root record operation target)
  (retirement-archive-test-reset root record)
  (catch 'retirement-archive-mutation-checked
    (call-with-retirement-intent-published-owner
     root
     (lambda (owner directory root-fd snapshot)
       (declare (ignore directory snapshot))
       (let* ((syscall-name (ecase operation (:link 'pg::port-linkat) (:unlink 'pg::port-unlinkat)))
              (syscall (symbol-function syscall-name))
              (proof (symbol-function 'pg::physical-reseed-follow-retirement-prefix-proof-at))
              (run (symbol-function 'pg::physical-reseed-follow-retirement-archive-run))
              (captured nil) (armed nil) (injected nil) (after-row nil))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::physical-reseed-follow-retirement-archive-run)
                      (lambda (witness) (setf captured witness) (funcall run witness))
                      (symbol-function syscall-name)
                      (lambda (&rest arguments)
                        (let ((result (apply syscall arguments)))
                          (unless (zerop result) (error "late-mutation fixture syscall failed"))
                          (setf armed t)
                          result))
                      (symbol-function 'pg::physical-reseed-follow-retirement-prefix-proof-at)
                      (lambda (&rest arguments)
                        (when (and armed (not injected))
                          (setf injected t armed nil)
                          (let* ((intent (pg::retirement-archive-intent captured))
                                 (mount (pg::retirement-startup-mount (pg::retirement-intent-owner intent)))
                                 (fd (if (eq target :file)
                                         (sb-sys:fd-stream-fd (pg::retirement-archive-stream captured))
                                         (pg::physical-reseed-follow-retirement-archive-directory
                                          captured (if (eq operation :link) :saved :root))))
                                 (before (pg::physical-reseed-follow-retirement-held-file-facts fd mount)))
                            (sleep 1.1)
                            (sb-posix:fchmod fd (if (eq target :file) #o600 #o700))
                            (setf after-row (pg::physical-reseed-follow-retirement-held-file-facts fd mount))
                            (ok (equal (butlast before) (butlast after-row)))
                            (ok (/= (car (last before)) (car (last after-row))))))
                        (apply proof arguments)))
                (ok (handler-case
                        (progn (pg::physical-reseed-follow-retirement-archive-install owner) nil)
                      (error (condition)
                        (search "retirement archive bridge changed its post-syscall facts"
                                (princ-to-string condition)))))
                (ok injected)
                (ng (pg::retirement-startup-busy-p owner))
                (ok (pg::retirement-startup-uncertain-p owner))
                (ok (equal record (getf (pg::physical-reseed-follow-snapshot-at root-fd) :record)))
                (let* ((workspace (getf (getf record :configuration) :workspace))
                       (saved (pg::physical-backup-open-directory
                               (merge-pathnames "saved/" (getf workspace :directory))))
                       (fd (if (and (eq target :directory) (eq operation :unlink)) root-fd saved))
                       (name (if (eq target :file) "physical-reseed.install" ".")))
                  (unwind-protect
                       (ok (equal after-row
                                  (rest (pg::physical-reseed-install-old-observe
                                         fd name (pg::physical-adoption-install-mount-id
                                                  nil :directory-fd root-fd)))))
                    (sb-posix:close saved))))
           (setf (symbol-function syscall-name) syscall
                 (symbol-function 'pg::physical-reseed-follow-retirement-prefix-proof-at) proof
                 (symbol-function 'pg::physical-reseed-follow-retirement-archive-run) run))
         (throw 'retirement-archive-mutation-checked :checked))))))

(deftest reseed-retirement-install-archive-seals-metadata-before-post-syscall-proof-callbacks
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (offline root workspace root-fd initial check)
       (declare (ignore workspace check))
       (close (pg::physical-adoption-owner-lock offline))
       (setf (pg::physical-adoption-owner-active-p offline) nil)
       (let ((record (prepare-retirement-install-archive-test root root-fd initial :source)))
         (dolist (operation '(:link :unlink))
           (dolist (target '(:directory :file))
             (ok (eq :checked (check-retirement-archive-late-bridge-mutation root record operation target)))))
         (retirement-archive-test-reset root record)))))
