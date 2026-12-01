;;;; physical-reseed-receipt-publication-tests.lisp -- Retired receipt publication and crash recovery.

(in-package #:pg-physical-tests)

(defun receipt-test-proof (mode inode delta)
  (multiple-value-bind (descriptors state) (reseed-startup-projection-fixture 20)
    (declare (ignore descriptors))
    (remf state :pid-file)
    (multiple-value-bind (follow receipt geometry) (retired-receipt-test-rows mode inode 80)
      (dolist (row (remove nil (list follow receipt))) (incf (ninth row) delta))
      (let* ((row (or follow receipt))
             (root (cdr (assoc :root (getf (getf state :layout) :directories)))))
        (setf (getf (getf state :snapshot) :row) row
              (getf (getf state :snapshot) :identity) (pg::physical-reseed-install-row-file-facts row)
              (getf state :journal) (list :geometry geometry :follow follow :receipt receipt :mount 7)
              (getf (getf (getf state :layout) :names) :root)
              (append (when follow '("physical-reseed.follow"))
                      (when receipt '("physical-reseed.retired"))
                      '("postmaster.pid")))
        (incf (seventh root) delta)
        (incf (eighth root) delta)
        (incf (ninth root) delta)
        state))))

(cl-spec:defproperty reseed-receipt-normalization-preserves-all-unowned-facts
    ((mode (range integer 0 2)) (inode (range integer 1 1000000)) (delta (range integer 1 1000000)))
  (:about pg::physical-reseed-follow-receipt-stable-proof)
  (:trials (:normal 100))
  (let* ((before (receipt-test-proof 0 inode 0))
         (after (receipt-test-proof mode inode delta))
         (normal (pg::physical-reseed-follow-receipt-stable-proof before)))
    (and (equal normal (pg::physical-reseed-follow-receipt-stable-proof after))
         (progn
           (incf (getf (getf after :install) :digest))
           (not (equal normal (pg::physical-reseed-follow-receipt-stable-proof after))))
         (progn
           (incf (third (getf (getf normal :snapshot) :row)))
           (= inode (third (getf (getf before :snapshot) :row)))))))

(deftest generated-reseed-receipt-normalization-contract
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'reseed-receipt-normalization-preserves-all-unowned-facts
                                       :seed 180 :profile :normal))))
      (ok (eq :passed (getf data :status)))))

(deftest reseed-receipt-normalization-retains-every-stable-proof-field
    (let* ((proof (receipt-test-proof 1 7 100))
           (normal (pg::physical-reseed-follow-receipt-stable-proof proof)))
      (dolist (field '(1 2 3 5 6 7))
        (let ((copy (pg::physical-adoption-attempt-value-copy proof)))
          (incf (nth field (getf (getf copy :snapshot) :row)))
          (ok (not (equal normal (pg::physical-reseed-follow-receipt-stable-proof copy))))))
      (dolist (field '(0 1 2 4 5 6))
        (let ((copy (pg::physical-adoption-attempt-value-copy proof)))
          (incf (nth field (getf (getf copy :snapshot) :identity)))
          (ok (not (equal normal (pg::physical-reseed-follow-receipt-stable-proof copy))))))
      (dolist (change
               (list
                (lambda (copy) (incf (getf (getf (getf copy :snapshot) :record) :generation)))
                (lambda (copy) (incf (getf (getf copy :install) :digest)))
                (lambda (copy) (incf (getf (getf copy :attempt) :digest)))
                (lambda (copy) (incf (getf (getf copy :journal) :mount)))
                (lambda (copy) (incf (sixth (cdr (assoc :root (getf (getf copy :layout) :directories))))))
                (lambda (copy) (incf (ninth (cdr (assoc :saved (getf (getf copy :layout) :directories))))))
                (lambda (copy) (push "foreign" (getf (getf (getf copy :layout) :names) :root)))
                (lambda (copy) (push "physical-reseed.retired" (getf (getf (getf copy :layout) :names) :saved)))))
        (let ((copy (pg::physical-adoption-attempt-value-copy proof)))
          (funcall change copy)
          (ok (not (equal normal (pg::physical-reseed-follow-receipt-stable-proof copy))))))))

(defun call-with-receipt-test-counted-syncs (function)
  (let ((original (symbol-function 'sb-posix:fsync)) (calls 0))
    (unwind-protect
         (progn
           (setf (symbol-function 'sb-posix:fsync)
                 (lambda (fd) (incf calls) (funcall original fd)))
           (values (funcall function) calls))
      (setf (symbol-function 'sb-posix:fsync) original))))

(deftest reseed-retirement-publishes-and-recovers-owned-receipts
    (dolist (kind '(:same-timeline :retained-timeline :before-fork :at-fork :later-writer))
      (call-with-retired-startup-test-fixture
       kind
       (lambda (root workspace root-fd record)
         (declare (ignore workspace))
         (dolist (geometry '(:follow :alias :receipt))
           (reset-retired-reader-test-files root record geometry)
           (call-with-retired-startup-test-context
            root
            (lambda (before after)
              (declare (ignore before))
              (pg::call-with-physical-reseed-follow-retirement-startup-owner
               after
               (lambda (owner)
                 (multiple-value-bind (evidence syncs)
                     (call-with-receipt-test-counted-syncs
                      (lambda () (pg::physical-reseed-follow-retirement-publish-receipt owner)))
                   (ok (= syncs (ecase geometry (:follow 6) (:alias 4) (:receipt 2))))
                   (ok (eq :receipt (getf (getf evidence :journal) :geometry)))
                   (ok (equal evidence (pg::retirement-startup-evidence owner)))
                   (ok (not (pg::retirement-startup-uncertain-p owner)))
                   (ok (not (pg::retirement-startup-busy-p owner)))
                   (ok (not (probe-file (merge-pathnames "physical-reseed.follow" root))))
                   (ok (= 1 (sb-posix:stat-nlink
                             (sb-posix:lstat (namestring (merge-pathnames "physical-reseed.retired" root))))))
                   (pg::call-with-physical-reseed-follow-retirement-startup-observation
                    owner
                    (lambda (descriptors state verify)
                      (ok (equal evidence (pg::physical-reseed-follow-retired-startup-projection
                                           descriptors state)))
                      (ok (funcall verify))))
                   (multiple-value-bind (retry retry-syncs)
                       (call-with-receipt-test-counted-syncs
                        (lambda () (pg::physical-reseed-follow-retirement-publish-receipt owner)))
                     (ok (equal evidence retry))
                     (ok (= 2 retry-syncs)))
                   (ok (pg::postmaster-pid-owned-p)))))))
           (ok (not (probe-file (merge-pathnames "postmaster.pid" root))))
           (ok (sb-posix:fstat root-fd)))))))

(defun check-receipt-effect-syscall-failure (root root-fd record case)
  (destructuring-bind (geometry operation point after-real expected role) case
    (reset-retired-reader-test-files root record geometry)
    (let* ((source (pg::physical-reseed-follow-retired-journal-at root-fd (constantly t)))
           (original-row (getf (getf source :snapshot) :row))
           (run (symbol-function 'pg::physical-reseed-follow-receipt-run))
           (syscall (symbol-function operation))
           (captured nil) (armed nil) (seen 0) (failures 0) (failed-fd nil)
           (saved (merge-pathnames "saved/" (pathname
                                             (getf (getf (getf record :configuration) :workspace) :directory)))))
      (ok
       (eq :checked
           (catch 'receipt-effect-failure-checked
             (call-with-retired-startup-test-context
              root
              (lambda (before after)
                (declare (ignore before))
                (pg::call-with-physical-reseed-follow-retirement-startup-owner
                 after
                 (lambda (owner)
                   (unwind-protect
                        (progn
                          (setf (symbol-function 'pg::physical-reseed-follow-receipt-run)
                                (lambda (witness) (setf captured witness) (funcall run witness))
                                (symbol-function operation)
                                (lambda (&rest arguments)
                                  (when armed
                                    (setf armed nil)
                                    (let* ((held-root (pg::receipt-witness-root captured))
                                           (held-file (sb-sys:fd-stream-fd (pg::receipt-witness-stream captured)))
                                           (expected-arguments
                                             (ecase role
                                               (:file (list held-file))
                                               (:root (list held-root))
                                               (:link (list held-root "physical-reseed.follow"
                                                            held-root "physical-reseed.retired" 0))
                                               (:unlink (list held-root "physical-reseed.follow" 0)))))
                                      (unless (equal arguments expected-arguments)
                                        (error "wrong receipt syscall injection site"))
                                      (setf failed-fd (first arguments))
                                      (incf failures)
                                      (when after-real
                                        (unless (zerop (apply syscall arguments))
                                          (error "real receipt namespace syscall failed before injection")))
                                      (error 'sb-posix:syscall-error :name operation :errno sb-posix:eio)))
                                  (apply syscall arguments)))
                          (let ((pg::*physical-reseed-follow-test-hook*
                                  (lambda (event path)
                                    (declare (ignore path))
                                    (when (eq event point) (incf seen) (setf armed t)))))
                            (ok (handler-case
                                    (progn (pg::physical-reseed-follow-retirement-publish-receipt owner) nil)
                                  (sb-posix:syscall-error (condition)
                                    (= sb-posix:eio (sb-posix:syscall-errno condition))))))
                          (ok (= 1 seen failures))
                          (ok (not (pg::retirement-startup-busy-p owner)))
                          (ok (pg::retirement-startup-uncertain-p owner))
                          (ok (equal (getf after :evidence) (pg::retirement-startup-evidence owner)))
                          (ok (handler-case
                                  (progn (pg::physical-reseed-follow-retirement-publish-receipt owner) nil)
                                (error (condition)
                                  (search "busy or uncertain" (princ-to-string condition)))))
                          (ok (handler-case (progn (sb-posix:fstat failed-fd) nil)
                                (sb-posix:syscall-error () t)))
                          (ok (pg::postmaster-pid-owned-p)))
                     (setf (symbol-function operation) syscall
                           (symbol-function 'pg::physical-reseed-follow-receipt-run) run))
                   (throw 'receipt-effect-failure-checked :checked))))))))
      (let* ((actual (pg::physical-reseed-follow-retired-journal-at root-fd (constantly t)))
             (row (getf (getf actual :snapshot) :row)))
        (ok (eq expected (getf actual :geometry)))
        (ok (equal record (getf (getf actual :snapshot) :record)))
        (ok (equalp (getf source :bytes) (getf actual :bytes)))
        (ok (equal (subseq original-row 1 4) (subseq row 1 4)))
        (ok (not (probe-file (merge-pathnames "postmaster.pid" root))))
        (ok (not (probe-file (merge-pathnames "physical-reseed.follow.tmp" root)))))
      (call-with-retired-startup-test-context
       root
       (lambda (before after)
         (declare (ignore before))
         (pg::call-with-physical-reseed-follow-retirement-startup-owner
          after
          (lambda (owner)
            (let ((evidence (pg::physical-reseed-follow-retirement-publish-receipt owner)))
              (ok (eq :receipt (getf (getf evidence :journal) :geometry)))
              (ok (not (pg::retirement-startup-uncertain-p owner)))
              (ok (pg::physical-reseed-follow-retirement-check-startup-idle owner)))))))
      (ok (probe-file (merge-pathnames "physical-reseed.install" saved)))
      (ok (probe-file (merge-pathnames "physical-reseed.attempt" saved)))
      (ok (sb-posix:fstat root-fd)))))

(deftest reseed-receipt-fences-each-inode-and-root-sync-failure
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace))
       (dolist (case '((:follow sb-posix:fsync :before-retirement-receipt-source-fsync nil :follow :file)
                       (:follow sb-posix:fsync :before-retirement-receipt-source-root-fsync nil :follow :root)
                       (:follow sb-posix:fsync :before-retirement-receipt-alias-fsync nil :alias :file)
                       (:follow sb-posix:fsync :before-retirement-receipt-alias-root-fsync nil :alias :root)
                       (:follow sb-posix:fsync :before-retirement-receipt-final-fsync nil :receipt :file)
                       (:follow sb-posix:fsync :before-retirement-receipt-final-root-fsync nil :receipt :root)))
         (check-receipt-effect-syscall-failure root root-fd record case)))))

(deftest reseed-receipt-fences-namespace-failure-before-and-after-real-effects
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace))
       (dolist (case '((:follow pg::port-linkat :before-retirement-receipt-link nil :follow :link)
                       (:follow pg::port-linkat :before-retirement-receipt-link t :alias :link)
                       (:follow pg::port-unlinkat :before-retirement-receipt-unlink nil :alias :unlink)
                       (:follow pg::port-unlinkat :before-retirement-receipt-unlink t :receipt :unlink)))
         (check-receipt-effect-syscall-failure root root-fd record case)))))

(deftest reseed-receipt-recovery-repeats-alias-and-final-durability-barriers
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace))
       (dolist (case '((:alias sb-posix:fsync :before-retirement-receipt-alias-fsync nil :alias :file)
                       (:alias sb-posix:fsync :before-retirement-receipt-alias-root-fsync nil :alias :root)
                       (:receipt sb-posix:fsync :before-retirement-receipt-final-fsync nil :receipt :file)
                       (:receipt sb-posix:fsync :before-retirement-receipt-final-root-fsync nil :receipt :root)))
         (check-receipt-effect-syscall-failure root root-fd record case)))))

(defun receipt-test-crash-child-arguments (root point cache marker &optional (operation :receipt))
  (let* ((arguments (retirement-intent-test-child-arguments root point cache marker))
         (form
           `(let ((pg::*physical-reseed-follow-test-hook*
                    (lambda (event path)
                      (declare (ignore path))
                      (when (eq event ,point)
                        (with-open-file (out ,marker :direction :output :if-exists :error)
                          (write (list (sb-posix:getpid) ,point) :stream out :readably t))
                        (format t "~%RECEIPT-CRASH-REACHED ~d ~s~%" (sb-posix:getpid) ,point)
                        (finish-output)
                        (sb-posix:kill (sb-posix:getpid) sb-posix:sigkill)
                        (error "receipt child SIGKILL returned")))))
              (format t "~%RETIREMENT-CRASH-CHILD ~d ~s ~s~%" (sb-posix:getpid) ,root ,point)
              (finish-output)
              (call-with-retired-startup-test-context
               ,root
               (lambda (before after)
                 (declare (ignore before))
                 (pg::call-with-physical-reseed-follow-retirement-startup-owner
                  after
                  ,(ecase operation
                     (:receipt '(function pg::physical-reseed-follow-retirement-publish-receipt))
                     (:receipt-consumption '(function pg::physical-reseed-follow-retirement-consume-receipt))))))
              (error "receipt child did not reach its crash point"))))
    (let ((*package* (find-package :cl-user))
          (*print-length* nil) (*print-level* nil) (*print-readably* t))
      (append (butlast arguments 2) (list "--eval" (write-to-string form))))))

(deftest reseed-receipt-survives-native-process-crashes-at-every-durability-boundary
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (let ((baseline (list (retirement-intent-test-nonjournal-facts root '("physical-reseed.retired"))
                             (reseed-mapped-test-tree-facts workspace))))
         (with-physical-store-directory (driver)
           (let ((cache (merge-pathnames "cache/" driver)))
             (dolist (case '((:after-retirement-receipt-source-fsync :follow)
                             (:after-retirement-receipt-source-root-fsync :follow)
                             (:after-retirement-receipt-link :alias)
                             (:after-retirement-receipt-alias-fsync :alias)
                             (:after-retirement-receipt-alias-root-fsync :alias)
                             (:after-retirement-receipt-unlink :receipt)
                             (:after-retirement-receipt-final-fsync :receipt)
                             (:after-retirement-receipt-final-root-fsync :receipt)))
               (destructuring-bind (point expected) case
                 (reset-retired-reader-test-files root record :follow)
                 (let* ((marker (merge-pathnames (format nil "~(~a~).marker" point) driver))
                        (pid (run-retirement-intent-test-crash-child
                              root point cache marker :operation :receipt :timeout 1200))
                        (stale (pg::physical-reseed-read-pid root))
                        (source (pg::physical-reseed-follow-retired-journal-at root-fd (constantly t))))
                   (ok (= pid (getf stale :pid)))
                   (ok (eq expected (getf source :geometry)))
                   (ok (equal record (getf (getf source :snapshot) :record)))
                   (ok (equalp (pg::physical-reseed-follow-image record) (getf source :bytes)))
                   (ok (reseed-activation-layout-facts-equal-p
                        baseline
                        (list (retirement-intent-test-nonjournal-facts root '("physical-reseed.retired"))
                              (reseed-mapped-test-tree-facts workspace))))
                   (call-with-retired-startup-test-context
                    root
                    (lambda (before after)
                      (declare (ignore before))
                      (pg::call-with-physical-reseed-follow-retirement-startup-owner
                       after
                       (lambda (owner)
                         (let ((evidence (pg::physical-reseed-follow-retirement-publish-receipt owner)))
                           (ok (eq :receipt (getf (getf evidence :journal) :geometry)))
                           (ok (not (pg::retirement-startup-uncertain-p owner)))
                           (ok (pg::physical-reseed-follow-retirement-check-startup-idle owner))
                           (ok (pg::postmaster-pid-owned-p)))))))
                   (ok (not (probe-file (merge-pathnames "postmaster.pid" root))))
                   (ok (reseed-activation-layout-facts-equal-p
                        baseline
                        (list (retirement-intent-test-nonjournal-facts root '("physical-reseed.retired"))
                              (reseed-mapped-test-tree-facts workspace))))
                   (ok (sb-posix:fstat root-fd)))))))))))

(defun check-receipt-finalization-cut (root root-fd record mode)
  (reset-retired-reader-test-files root record :receipt)
  (let* ((saved (pathname (getf (getf (getf record :configuration) :workspace) :directory)))
         (archive (merge-pathnames "saved/physical-reseed.attempt" saved))
         (bytes (lineage-test-bytes archive))
         (stat (sb-posix:stat (namestring archive)))
         (run (symbol-function 'pg::physical-reseed-follow-receipt-run))
         (pid-reader (symbol-function 'pg::physical-reseed-read-pid))
         (stamp-check (symbol-function 'pg::physical-reseed-follow-retirement-check-stamp))
         (captured nil) (fired nil) (closed nil))
    (unwind-protect
         (ok
          (eq :checked
              (catch 'receipt-finalization-checked
                (call-with-retired-startup-test-context
                 root
                 (lambda (before after)
                   (declare (ignore before))
                   (pg::call-with-physical-reseed-follow-retirement-startup-owner
                    after
                    (lambda (owner)
                      (flet ((finishing ()
                               (and captured (not fired)
                                    (not (pg::receipt-witness-active-p captured))
                                    (pg::retirement-startup-busy-p owner)
                                    (not (pg::retirement-startup-uncertain-p owner))))
                             (cut ()
                               (setf fired t
                                     closed (and (not (open-stream-p (pg::receipt-witness-stream captured)))
                                                 (handler-case
                                                     (progn (sb-posix:fstat (pg::receipt-witness-root captured)) nil)
                                                   (sb-posix:syscall-error () t))))
                               (ecase mode
                                 (:pid-close-mutation
                                  (let ((changed (copy-seq bytes)))
                                    (setf (aref changed 0) (logxor 1 (aref changed 0)))
                                    (with-open-file (stream archive :direction :io
                                                                    :element-type '(unsigned-byte 8)
                                                                    :if-exists :overwrite)
                                      (write-sequence changed stream)
                                      (finish-output stream))))
                                 (:error (error "receipt final audit cut"))
                                 (:throw (throw 'receipt-final-audit-cut :cut))
                                 (:interrupt
                                  (sb-thread:interrupt-thread
                                   sb-thread:*current-thread*
                                   (lambda () (throw 'receipt-final-audit-cut :cut)))))))
                        (unwind-protect
                             (progn
                               (setf (symbol-function 'pg::physical-reseed-follow-receipt-run)
                                     (lambda (witness) (setf captured witness) (funcall run witness))
                                     (symbol-function 'pg::physical-reseed-read-pid)
                                     (lambda (directory)
                                       (multiple-value-prog1 (funcall pid-reader directory)
                                         (when (and (eq mode :pid-close-mutation) (finishing)) (cut))))
                                     (symbol-function 'pg::physical-reseed-follow-retirement-check-stamp)
                                     (lambda (stamp)
                                       (when (and (not (eq mode :pid-close-mutation)) (finishing)) (cut))
                                       (funcall stamp-check stamp)))
                               (ok (eq :cut
                                       (catch 'receipt-final-audit-cut
                                         (handler-case
                                             (progn (pg::physical-reseed-follow-retirement-publish-receipt owner) nil)
                                           (error (condition)
                                             (if (search (if (eq mode :pid-close-mutation)
                                                             "changed during resource cleanup"
                                                             "receipt final audit cut")
                                                         (princ-to-string condition))
                                                 :cut
                                                 (error condition)))))))
                               (ok fired)
                               (ok closed)
                               (ok (pg::retirement-startup-uncertain-p owner))
                               (ok (not (pg::retirement-startup-busy-p owner)))
                               (ok (eq :receipt (getf (getf (pg::retirement-startup-evidence owner) :journal)
                                                      :geometry)))
                               (ok (pg::postmaster-pid-owned-p)))
                          (setf (symbol-function 'pg::physical-reseed-follow-receipt-run) run
                                (symbol-function 'pg::physical-reseed-read-pid) pid-reader
                                (symbol-function 'pg::physical-reseed-follow-retirement-check-stamp) stamp-check)))
                      (throw 'receipt-finalization-checked :checked))))))))
      (when (eq mode :pid-close-mutation)
        (restore-retirement-cleanup-test-file archive bytes stat)))
    (when (eq mode :pid-close-mutation)
      (ok (= (length bytes) (length (lineage-test-bytes archive)))))
    (ok (not (probe-file (merge-pathnames "postmaster.pid" root))))
    (call-with-retired-startup-test-context
     root
     (lambda (before after)
       (declare (ignore before))
       (pg::call-with-physical-reseed-follow-retirement-startup-owner
        after
        (lambda (owner)
          (let ((evidence (pg::physical-reseed-follow-retirement-publish-receipt owner)))
            (ok (eq :receipt (getf (getf evidence :journal) :geometry)))
            (ok (pg::physical-reseed-follow-retirement-check-startup-idle owner)))))))
    (ok (sb-posix:fstat root-fd))))

(deftest reseed-receipt-finalization-fences-last-pid-close-and-final-audit-nonlocal-exits
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace))
       (dolist (mode '(:pid-close-mutation :error :throw :interrupt))
         (check-receipt-finalization-cut root root-fd record mode)))))
