;;;; physical-reseed-retirement-publication-fault-tests.lisp -- Retirement publication durability and crash boundaries.

(in-package #:pg-physical-tests)

(defun check-retirement-publication-fsync-failures (&optional terminal-p)
  (loop for fail-at from 1 to 5
        do
           (ok
            (eq :checked
                (catch 'retirement-sync-failure-checked
                  (call-with-retirement-intent-test-owner
                   (lambda (owner root root-fd snapshot)
                     (let* ((original (symbol-function 'sb-posix:fsync))
                            (calls 0) (injected nil) (failed-fd nil) (failed-inode nil))
                       (unwind-protect
                            (progn
                              (setf (symbol-function 'sb-posix:fsync)
                                    (lambda (fd)
                                      (incf calls)
                                      (when (= calls fail-at)
                                        (setf injected t failed-fd fd
                                              failed-inode (sb-posix:stat-ino (sb-posix:fstat fd)))
                                        (error "injected retirement fsync failure"))
                                      (funcall original fd)))
                              (ok
                               (handler-case
                                   (progn
                                     (funcall (if terminal-p
                                                  #'pg::physical-reseed-follow-retirement-publish-terminal
                                                  #'pg::physical-reseed-follow-retirement-publish-initial)
                                              owner)
                                     nil)
                                 (error (condition)
                                   (search "injected retirement fsync failure" (princ-to-string condition))))))
                         (setf (symbol-function 'sb-posix:fsync) original))
                       (ok injected)
                       (ok (= calls fail-at))
                       (ok (handler-case (progn (sb-posix:fstat failed-fd) nil)
                             (sb-posix:syscall-error () t)))
                       (ok (not (pg::retirement-startup-busy-p owner)))
                       (ok (pg::retirement-startup-uncertain-p owner))
                       (ok (equal snapshot (getf (pg::retirement-startup-evidence owner) :snapshot)))
                       (let* ((temporary (merge-pathnames "physical-reseed.follow.tmp" root))
                              (path (case fail-at
                                      ((1 4) (merge-pathnames "physical-reseed.follow" root))
                                      ((2 5) root)
                                      (3 temporary)))
                              (actual (pg::physical-reseed-follow-snapshot-at root-fd)))
                         (ok (= failed-inode (sb-posix:stat-ino (sb-posix:stat (namestring path)))))
                         (if (< fail-at 4)
                             (progn
                               (ok (equal snapshot actual))
                               (if (= fail-at 3)
                                   (ok (equal
                                        (pg::physical-reseed-follow-retirement-next-record
                                         (getf snapshot :record)
                                         (pg::physical-reseed-follow-retirement-next-reference
                                          root-fd (getf snapshot :record)))
                                        (pg::physical-reseed-follow-read-at root-fd "physical-reseed.follow.tmp")))
                                   (ok (not (probe-file temporary)))))
                             (progn
                               (ok (eq (if terminal-p :retired :retiring)
                                       (getf (getf (getf actual :record) :retirement) :phase)))
                               (ok (= (if terminal-p 2 0)
                                      (getf (getf (getf actual :record) :retirement) :step)))
                               (ok (not (probe-file temporary))))))
                       (ok (pg::postmaster-pid-owned-p))
                       (throw 'retirement-sync-failure-checked :checked)))
                   (when terminal-p
                     (lambda (root root-fd snapshot)
                       (prepare-retirement-terminal-test root root-fd snapshot nil)))))))))

(deftest reseed-retirement-initial-publication-fences-each-fsync-failure
    (check-retirement-publication-fsync-failures))

(deftest reseed-retirement-terminal-fences-each-fsync-failure
    (check-retirement-publication-fsync-failures t))

(deftest reseed-retirement-publication-keeps-the-owner-fenced-after-postcommit-cleanup-failure
    (let ((captured-owner nil))
      (ok
       (handler-case
           (progn
             (call-with-retirement-intent-test-owner
              (lambda (owner root root-fd snapshot)
                (declare (ignore snapshot))
                (setf captured-owner owner)
                (let ((original (symbol-function 'pg::physical-store-close))
                      (armed nil) (captured-store nil) (failures 0))
                  (unwind-protect
                       (progn
                         (setf (symbol-function 'pg::physical-store-close)
                               (lambda (store)
                                 (when armed
                                   (setf captured-store store)
                                   (incf failures)
                                   (error "injected retirement store cleanup failure"))
                                 (funcall original store)))
                         (let ((pg::*physical-reseed-follow-test-hook*
                                 (lambda (point path)
                                   (declare (ignore path))
                                   (when (eq point :after-retirement-readback) (setf armed t)))))
                           (ok (handler-case
                                   (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                                 (error (condition)
                                   (search "injected retirement store cleanup failure"
                                           (princ-to-string condition))))))
                         (ok (= 1 failures))
                         (ok (not (pg::physical-store-closed-p captured-store)))
                         (ok (not (pg::retirement-startup-busy-p owner)))
                         (ok (pg::retirement-startup-uncertain-p owner))
                         (let ((actual (pg::physical-reseed-follow-snapshot-at root-fd)))
                           (ok (eq :retiring (getf (getf (getf actual :record) :retirement) :phase)))
                           (ok (zerop (getf (getf (getf actual :record) :retirement) :step)))
                           (ok (equal actual (getf (pg::retirement-startup-evidence owner) :snapshot))))
                         (ok (not (probe-file (merge-pathnames "physical-reseed.follow.tmp" root))))
                         (let ((entered nil))
                           (ok (handler-case
                                   (progn
                                     (pg::call-with-physical-reseed-follow-retirement-operation
                                      owner (lambda () (setf entered t)))
                                     nil)
                                 (error (condition)
                                   (search "busy or uncertain" (princ-to-string condition)))))
                           (ok (not entered))))
                    (setf (symbol-function 'pg::physical-store-close) original)
                    (when captured-store (funcall original captured-store)))
                  (ok (pg::physical-store-closed-p captured-store))
                  :ignored)))
             nil)
         (error (condition) (search "busy or uncertain" (princ-to-string condition)))))
      (ok (not (pg::retirement-startup-active-p captured-owner)))))

(deftest reseed-retirement-durable-guards-check-outer-lifetime-before-intent-access
    (dolist (operation (list
                        (lambda (check) (pg::physical-reseed-follow-retirement-intent-durable-scope nil nil check))
                        (lambda (check) (pg::physical-reseed-follow-retirement-intent-durable-extra nil nil -1 check))
                        (lambda (check) (pg::physical-reseed-follow-retirement-intent-check-durable-proof nil check))))
      (let ((checks 0))
        (ok (handler-case
                (progn (funcall operation (lambda () (incf checks) (error "expired durable outer scope"))) nil)
              (error (condition) (search "expired durable outer scope" (princ-to-string condition)))))
        (ok (= 1 checks)))))

(deftest reseed-retirement-durable-guard-refuses-incomplete-adoption-before-parent-access
    (dolist (case '((:complete t t t t t)
                    (:durable nil t t t t)
                    (:durable t nil t t t)
                    (:durable t t nil t t)
                    (:durable t t t nil t)
                    (:durable t t t t nil)))
      (destructuring-bind (phase claimed effect snapshot-present correct-thread correct-snapshot) case
        (let* ((parents 0) (outers 0)
                           (candidate (list :candidate t))
                           (snapshot (list :record candidate))
                           (owner (pg::make-physical-reseed-follow-retirement-startup-owner :busy-p t :uncertain-p t))
                           (witness (pg::make-physical-reseed-follow-retirement-intent-witness
                                     :owner owner :thread (if correct-thread sb-thread:*current-thread* :wrong-thread)
                                     :candidate candidate :phase phase :publication-claimed-p claimed :effect-p effect
                                     :final-snapshot (when snapshot-present snapshot)
                                     :parent-check (lambda () (incf parents) (error "unexpected parent access")))))
          (ok (handler-case
                  (progn
                    (pg::physical-reseed-follow-retirement-intent-durable-scope
                     witness (if correct-snapshot snapshot (list :record :wrong))
                     (lambda () (incf outers) t))
                    nil)
                (error (condition) (search "lost its durable adoption" (princ-to-string condition)))))
          (ok (zerop parents))
          (ok (= 1 outers))))))

(deftest reseed-retirement-durable-guard-rechecks-state-after-parent-callback
    (let* ((owner (pg::make-physical-reseed-follow-retirement-startup-owner :busy-p t :uncertain-p t))
           (candidate (list :candidate t))
           (snapshot (list :record candidate))
           (parents 0)
           (witness (pg::make-physical-reseed-follow-retirement-intent-witness
                     :owner owner :thread sb-thread:*current-thread*
                     :candidate candidate :phase :durable :publication-claimed-p t :effect-p t
                     :final-snapshot snapshot
                     :parent-check (lambda ()
                                     (incf parents)
                                     (setf (pg::retirement-startup-uncertain-p owner) nil))))
           (owner-check (symbol-function 'pg::physical-reseed-follow-retirement-check-startup-owner)))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-reseed-follow-retirement-check-startup-owner)
                   (lambda (value) (declare (ignore value)) t))
             (ok (handler-case
                     (progn
                       (pg::physical-reseed-follow-retirement-intent-durable-scope witness snapshot (lambda () t))
                       nil)
                   (error (condition) (search "lost its durable adoption" (princ-to-string condition)))))
             (ok (= 1 parents)))
        (setf (symbol-function 'pg::physical-reseed-follow-retirement-check-startup-owner) owner-check))))

(deftest reseed-retirement-publication-rechecks-existing-temporary-reader-cleanup
    (dolist (kind '(:initial :attempt :terminal))
      (ok
       (eq :checked
           (catch 'retirement-temporary-cleanup-checked
             (call-with-retirement-intent-test-owner
              (lambda (owner root root-fd snapshot)
                (declare (ignore snapshot))
                (let ((holder (symbol-function 'pg::call-with-physical-reseed-follow-retirement-journal))
                      (action (ecase kind
                                (:initial #'pg::physical-reseed-follow-retirement-publish-initial)
                                (:attempt #'pg::physical-reseed-follow-retirement-archive-attempt)
                                (:terminal #'pg::physical-reseed-follow-retirement-publish-terminal)))
                      (temporary-stream nil) (armed nil) (changed nil))
                  (unwind-protect
                       (progn
                         (setf (symbol-function 'pg::call-with-physical-reseed-follow-retirement-journal)
                               (lambda (fd name expected function check)
                                 (let ((temporary (equal name "physical-reseed.follow.tmp")))
                                   (multiple-value-prog1
                                       (funcall holder fd name expected
                                                (lambda (stream state)
                                                  (when temporary (setf temporary-stream stream))
                                                  (funcall function stream state))
                                                check)
                                     (when (and temporary armed)
                                       (ng (open-stream-p temporary-stream))
                                       (setf armed nil)
                                       (let ((record (getf (pg::physical-reseed-follow-snapshot-at fd) :record)))
                                         (reseed-test-replace-follow-record root record)
                                         (setf changed (pg::physical-reseed-follow-snapshot-at fd))))))))
                         (let ((pg::*physical-reseed-follow-test-hook*
                                 (lambda (point path)
                                   (declare (ignore path))
                                   (when (eq point :after-retirement-readback) (setf armed t)))))
                           (ok (handler-case
                                   (progn (funcall action owner) nil)
                                 (error (condition)
                                   (format t "~%RETIREMENT-TEMPORARY-CLEANUP-REFUSAL ~s ~a~%" kind condition)
                                   (not (null changed))))))
                         (ok changed)
                         (ng (equal changed (getf (pg::retirement-startup-evidence owner) :snapshot)))
                         (ok (equal changed (pg::physical-reseed-follow-snapshot-at root-fd)))
                         (ok (= 1 (sb-posix:stat-nlink
                                   (sb-posix:lstat (namestring (merge-pathnames "physical-reseed.follow" root))))))
                         (ng (pg::retirement-startup-busy-p owner))
                         (ok (pg::retirement-startup-uncertain-p owner))
                         (ok (handler-case
                                 (progn (funcall action owner) nil)
                               (error (condition) (search "busy or uncertain" (princ-to-string condition))))))
                    (setf (symbol-function 'pg::call-with-physical-reseed-follow-retirement-journal) holder))
                  (throw 'retirement-temporary-cleanup-checked :checked)))
              (lambda (root root-fd snapshot)
                (ecase kind
                  (:initial
                   (reseed-follow-owner-test-write
                    (merge-pathnames "physical-reseed.follow.tmp" root)
                    (pg::physical-reseed-follow-image
                     (reseed-retirement-test-initial-candidate root-fd snapshot))))
                  (:attempt
                   (prepare-retirement-attempt-archive-test root root-fd snapshot :temporary))
                  (:terminal
                   (prepare-retirement-terminal-test root root-fd snapshot t))))))))))

(deftest reseed-retirement-publication-refuses-a-caught-partial-publication-failure
    (ok
     (eq :checked
         (catch 'retirement-partial-return-checked
           (call-with-retirement-intent-test-owner
            (lambda (owner root root-fd snapshot)
              (let ((publish (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held))
                    (injected nil) (swallowed 0))
                (unwind-protect
                     (progn
                       (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held)
                             (lambda (witness &optional authority)
                               (handler-case (funcall publish witness authority)
                                 (error (condition)
                                   (if (search "injected swallowed publication failure" (princ-to-string condition))
                                       (progn (incf swallowed) (values nil nil))
                                       (error condition))))))
                       (let ((pg::*physical-reseed-follow-test-hook*
                               (lambda (point path)
                                 (declare (ignore path))
                                 (when (eq point :after-retirement-temporary-create)
                                   (setf injected t)
                                   (error "injected swallowed publication failure")))))
                         (ok (handler-case
                                 (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                               (error (condition)
                                 (search "lost its durable adoption" (princ-to-string condition))))))
                       (ok injected)
                       (ok (= 1 swallowed))
                       (ng (pg::retirement-startup-busy-p owner))
                       (ok (pg::retirement-startup-uncertain-p owner))
                       (ok (equal snapshot (pg::physical-reseed-follow-snapshot-at root-fd)))
                       (ok (zerop (length (pg::read-bounded-regular-file
                                           (merge-pathnames "physical-reseed.follow.tmp" root) 1 :minimum 0))))
                       (ok (handler-case
                               (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                             (error (condition) (search "busy or uncertain" (princ-to-string condition))))))
                  (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held) publish))
                (throw 'retirement-partial-return-checked :checked))))))))

(deftest reseed-retirement-publication-rechecks-adopted-owner-evidence
    (ok
     (eq :checked
         (catch 'retirement-owner-evidence-checked
           (call-with-retirement-intent-test-owner
            (lambda (owner root root-fd snapshot)
              (declare (ignore snapshot))
              (let ((publish (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held))
                    (changed nil))
                (unwind-protect
                     (progn
                       (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held)
                             (lambda (witness &optional authority)
                               (multiple-value-prog1 (funcall publish witness authority)
                                 (setf changed t
                                       (pg::retirement-startup-evidence owner)
                                       (append (pg::physical-adoption-attempt-value-copy
                                                (pg::retirement-startup-evidence owner))
                                               (list :unexpected-proof t))))))
                       (ok (handler-case
                               (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                             (error (condition)
                               (search "changed its owner evidence" (princ-to-string condition)))))
                       (ok changed)
                       (ok (getf (pg::retirement-startup-evidence owner) :unexpected-proof))
                       (ok (equal (getf (pg::retirement-startup-evidence owner) :snapshot)
                                  (pg::physical-reseed-follow-snapshot-at root-fd)))
                       (ng (pg::retirement-startup-busy-p owner))
                       (ok (pg::retirement-startup-uncertain-p owner))
                       (ng (probe-file (merge-pathnames "physical-reseed.follow.tmp" root)))
                       (ok (handler-case
                               (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                             (error (condition) (search "busy or uncertain" (princ-to-string condition))))))
                  (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held) publish))
                (throw 'retirement-owner-evidence-checked :checked))))))))

(deftest reseed-retirement-publication-refuses-same-byte-final-replacement-after-readback
    (ok
     (eq :checked
         (catch 'retirement-late-replacement-checked
           (call-with-retirement-intent-test-owner
            (lambda (owner root root-fd snapshot)
              (let* ((candidate
                       (pg::physical-reseed-follow-retirement-next-record
                        (getf snapshot :record)
                        (pg::physical-reseed-follow-retirement-next-reference root-fd (getf snapshot :record))))
                     (original (symbol-function 'pg::physical-reseed-follow-retirement-intent-adopt))
                     (completed-adoptions 0) (held-fd nil) (injected nil) (old-inode nil) (new-inode nil)
                     (baseline (retirement-intent-test-nonjournal-facts root)))
                (unwind-protect
                     (progn
                       (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-adopt)
                             (lambda (witness)
                               (setf held-fd (pg::retirement-intent-temporary-fd witness))
                               (multiple-value-prog1 (funcall original witness)
                                 (incf completed-adoptions))))
                       (let ((pg::*physical-reseed-follow-test-hook*
                               (lambda (point path)
                                 (declare (ignore path))
                                 (when (eq point :after-retirement-readback)
                                   (setf old-inode
                                         (third (getf (pg::physical-reseed-follow-snapshot-at root-fd) :row)))
                                   (reseed-test-replace-follow-record root candidate)
                                   (setf new-inode
                                         (third (getf (pg::physical-reseed-follow-snapshot-at root-fd) :row))
                                         injected t)))))
                         (ok
                          (handler-case
                              (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                            (error (condition)
                              (format t "~%RETIREMENT-LATE-REPLACEMENT-REFUSAL ~a~%" condition)
                              (search "target follow journal is not a bounded private single-link regular file"
                                      (princ-to-string condition)))))))
                  (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-adopt) original))
                (ok injected)
                (ok (and held-fd
                         (handler-case (progn (sb-posix:fstat held-fd) nil)
                           (sb-posix:syscall-error () t))))
                (ok (and old-inode new-inode (/= old-inode new-inode)))
                (ok (zerop completed-adoptions))
                (ok (equal candidate (getf (pg::physical-reseed-follow-snapshot-at root-fd) :record)))
                (ok (not (probe-file (merge-pathnames "physical-reseed.follow.tmp" root))))
                (ok (equal snapshot (getf (pg::retirement-startup-evidence owner) :snapshot)))
                (ok (not (pg::retirement-startup-busy-p owner)))
                (ok (pg::retirement-startup-uncertain-p owner))
                (ok (handler-case
                        (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                      (error (condition) (search "busy or uncertain" (princ-to-string condition)))))
                (ok (reseed-activation-layout-facts-equal-p
                     baseline (retirement-intent-test-nonjournal-facts root)))
                (ok (pg::postmaster-pid-owned-p))
                (throw 'retirement-late-replacement-checked :checked))))))))

(defun check-retirement-publication-native-cuts (&optional (operation :initial))
  (call-with-reseed-retirement-observation-fixture
   :same-timeline
   (lambda (offline root workspace fixture-fd initial check)
     (declare (ignore check))
     (close (pg::physical-adoption-owner-lock offline))
     (setf (pg::physical-adoption-owner-active-p offline) nil)
     (let* ((record (ecase operation
                      (:initial (getf initial :record))
                      (:terminal (prepare-retirement-terminal-test root fixture-fd initial nil))))
            (publisher (ecase operation
                         (:initial #'pg::physical-reseed-follow-retirement-publish-initial)
                         (:terminal #'pg::physical-reseed-follow-retirement-publish-terminal)))
            (baseline (list (retirement-intent-test-nonjournal-facts root)
                            (reseed-mapped-test-tree-facts workspace)))
            (candidate nil))
       (call-with-retirement-intent-published-owner
        root
        (lambda (owner directory root-fd snapshot)
          (declare (ignore owner directory))
          (setf candidate
                (pg::physical-reseed-follow-retirement-next-record
                 (getf snapshot :record)
                 (pg::physical-reseed-follow-retirement-next-reference root-fd (getf snapshot :record))))))
       (with-physical-store-directory (driver)
         (let ((cache (merge-pathnames "cache/" driver)))
           (dolist (point '(:after-retirement-old-final-fsync
                            :after-retirement-predecessor-directory-fsync
                            :after-retirement-temporary-create
                            :after-retirement-write-chunk
                            :after-retirement-temporary-fsync
                            :after-retirement-rename
                            :after-retirement-candidate-fsync
                            :after-retirement-directory-fsync
                            :after-retirement-readback))
             (retirement-intent-test-reset root record)
             (ok (reseed-activation-layout-facts-equal-p
                  baseline (list (retirement-intent-test-nonjournal-facts root)
                                 (reseed-mapped-test-tree-facts workspace))))
             (let* ((marker (merge-pathnames (format nil "~(~a~).marker" point) driver))
                    (pid (run-retirement-intent-test-crash-child root point cache marker :operation operation
                                                                                         :timeout (if (eq operation :terminal) 1200 300)))
                    (stale (pg::physical-reseed-read-pid root))
                    (temporary (merge-pathnames "physical-reseed.follow.tmp" root))
                    (partial (member point '(:after-retirement-temporary-create :after-retirement-write-chunk)))
                    (renamed (member point '(:after-retirement-rename :after-retirement-candidate-fsync
                                             :after-retirement-directory-fsync :after-retirement-readback))))
               (ok (= pid (getf stale :pid)))
               (ok (reseed-activation-layout-facts-equal-p
                    baseline (list (retirement-intent-test-nonjournal-facts root)
                                   (reseed-mapped-test-tree-facts workspace))))
               (if partial
                   (let ((entered nil)
                         (bytes (lineage-test-bytes temporary)))
                     (ok (handler-case
                             (progn
                               (call-with-retirement-intent-published-owner
                                root (lambda (&rest arguments)
                                       (declare (ignore arguments))
                                       (setf entered t)))
                               nil)
                           (error (condition)
                             (search
                              (if (eq point :after-retirement-temporary-create)
                                  "target follow journal is not a bounded private single-link regular file"
                                  "physical backup lease checksum mismatch")
                              (princ-to-string condition)))))
                     (ok (not entered))
                     (let ((after (pg::physical-reseed-read-pid root)))
                       (ok (= (getf stale :pid) (getf after :pid)))
                       (ok (equal (getf stale :identity) (getf after :identity)))
                       (ok (equalp (getf stale :bytes) (getf after :bytes))))
                     (ok (equalp bytes (lineage-test-bytes temporary)))
                     (ok (equalp (pg::physical-reseed-follow-image record)
                                 (pg::recovery-read-bytes (merge-pathnames "physical-reseed.follow" root)))))
                   (call-with-retirement-intent-published-owner
                    root
                    (lambda (owner directory root-fd snapshot)
                      (declare (ignore directory))
                      (if renamed
                          (ok (equal candidate (getf snapshot :record)))
                          (multiple-value-bind (published actual)
                              (funcall publisher owner)
                            (ok (equal candidate published))
                            (ok (equal actual (pg::physical-reseed-follow-snapshot-at root-fd)))))
                      (ok (not (probe-file temporary)))
                      (ok (pg::postmaster-pid-owned-p)))))
               (ok (reseed-activation-layout-facts-equal-p
                    baseline (list (retirement-intent-test-nonjournal-facts root)
                                   (reseed-mapped-test-tree-facts workspace))))))
           (retirement-intent-test-reset root record)))))))

(deftest reseed-retirement-publication-survives-process-crashes-under-fresh-startup
    (check-retirement-publication-native-cuts))

(deftest reseed-retirement-terminal-survives-process-crashes-under-fresh-startup
    (check-retirement-publication-native-cuts :terminal))
