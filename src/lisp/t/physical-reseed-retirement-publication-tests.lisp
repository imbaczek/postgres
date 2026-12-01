;;;; physical-reseed-retirement-publication-tests.lisp -- Retirement intent publication, recovery, and authority.

(in-package #:pg-physical-tests)

(deftest reseed-retirement-initial-publication-adopts-one-durable-next-record
    (call-with-retirement-intent-test-owner
     (lambda (owner root root-fd snapshot)
       (let* ((record (getf snapshot :record))
              (reference (pg::physical-reseed-follow-retirement-next-reference root-fd record))
              (expected (pg::physical-reseed-follow-retirement-next-record record reference))
              (before (pg::recovery-read-bytes (merge-pathnames "physical-reseed.follow" root)))
              (pg::*physical-reseed-follow-write-limit*
                (ceiling (length (pg::physical-reseed-follow-image expected)) 2))
              (original-sync (symbol-function 'sb-posix:fsync))
              (original-close (symbol-function 'pg::physical-store-close))
              (cleanup-fenced nil) (readback nil)
              (pending nil) (events nil) (chunks 0)
              (published nil) (actual nil))
         (unwind-protect
              (progn
                (setf (symbol-function 'sb-posix:fsync)
                      (lambda (fd)
                        (let ((stat (sb-posix:fstat fd)))
                          (push (list pending (sb-posix:stat-ino stat)
                                      (sb-posix:s-isdir (sb-posix:stat-mode stat)))
                                events))
                        (funcall original-sync fd))
                      (symbol-function 'pg::physical-store-close)
                      (lambda (store)
                        (when readback
                          (setf cleanup-fenced (pg::retirement-startup-uncertain-p owner)))
                        (funcall original-close store)))
                (let ((pg::*physical-reseed-follow-test-hook*
                        (lambda (point path)
                          (declare (ignore path))
                          (when (member point '(:before-retirement-old-final-fsync
                                                :before-retirement-predecessor-directory-fsync
                                                :before-retirement-temporary-fsync
                                                :before-retirement-candidate-fsync
                                                :before-retirement-directory-fsync))
                            (setf pending point))
                          (when (eq point :after-retirement-write-chunk) (incf chunks))
                          (when (eq point :after-retirement-readback) (setf readback t)))))
                  (multiple-value-setq (published actual)
                    (pg::physical-reseed-follow-retirement-publish-initial owner))))
           (setf (symbol-function 'sb-posix:fsync) original-sync
                 (symbol-function 'pg::physical-store-close) original-close))
         (setf events (nreverse events))
         (ok (equal (mapcar #'first events)
                    '(:before-retirement-old-final-fsync :before-retirement-predecessor-directory-fsync
                      :before-retirement-temporary-fsync :before-retirement-candidate-fsync
                      :before-retirement-directory-fsync)))
         (ok (equal (mapcar #'third events) '(nil t nil nil t)))
         (ok (= (third (getf snapshot :row)) (second (first events))))
         (ok (= (second (second events)) (second (fifth events))))
         (ok (= (second (third events)) (second (fourth events))))
         (ok (= 2 chunks))
         (ok cleanup-fenced)
         (ok (equal expected published))
         (ok (equal expected (getf actual :record)))
         (ok (equal actual (pg::physical-reseed-follow-snapshot-at root-fd)))
         (ok (not (equalp before (pg::recovery-read-bytes (merge-pathnames "physical-reseed.follow" root)))))
         (ok (not (probe-file (merge-pathnames "physical-reseed.follow.tmp" root))))
         (ok (not (pg::retirement-startup-busy-p owner)))
         (ok (not (pg::retirement-startup-uncertain-p owner)))
         (ok (pg::postmaster-pid-owned-p))
         (ok
          (pg::call-with-physical-reseed-follow-retirement-startup-observation
           owner
           (lambda (descriptors state check)
             (declare (ignore descriptors))
             (ok (equal actual (getf state :snapshot)))
             (funcall check))))))))

(deftest reseed-retirement-initial-publication-recovers-the-exact-complete-temporary
    (let ((expected nil) (temporary-inode nil) (writes 0))
      (call-with-retirement-intent-test-owner
       (lambda (owner root root-fd snapshot)
         (declare (ignore snapshot))
         (let ((pg::*physical-reseed-follow-test-hook*
                 (lambda (point path)
                   (declare (ignore path))
                   (when (member point '(:before-retirement-temporary-create :after-retirement-write-chunk))
                     (incf writes)
                     (error "complete retirement temporary must be reused")))))
           (multiple-value-bind (published actual)
               (pg::physical-reseed-follow-retirement-publish-initial owner)
             (ok (equal expected published))
             (ok (equal expected (getf actual :record)))
             (ok (= temporary-inode (third (getf actual :row))))
             (ok (equal actual (pg::physical-reseed-follow-snapshot-at root-fd)))
             (ok (not (probe-file (merge-pathnames "physical-reseed.follow.tmp" root))))
             (ok (not (pg::retirement-startup-busy-p owner)))
             (ok (not (pg::retirement-startup-uncertain-p owner)))
             (ok (pg::postmaster-pid-owned-p))
             (ok (zerop writes)))))
       (lambda (root root-fd snapshot)
         (setf expected
               (pg::physical-reseed-follow-retirement-next-record
                (getf snapshot :record)
                (pg::physical-reseed-follow-retirement-next-reference root-fd (getf snapshot :record))))
         (reseed-follow-owner-test-write
          (merge-pathnames "physical-reseed.follow.tmp" root)
          (pg::physical-reseed-follow-image expected))
         (setf temporary-inode
               (third (nth-value 1 (pg::physical-reseed-follow-entry root-fd "physical-reseed.follow.tmp"))))))))

(deftest reseed-retirement-publication-and-temporary-recovery-cover-every-geometry
    (dolist (kind '(:same-timeline :retained-timeline :before-fork :at-fork :later-writer))
      (call-with-reseed-retirement-observation-fixture
       kind
       (lambda (offline root workspace fixture-fd initial check)
         (declare (ignore check))
         (close (pg::physical-adoption-owner-lock offline))
         (setf (pg::physical-adoption-owner-active-p offline) nil)
         (let* ((record (getf initial :record))
                (candidate
                  (pg::physical-reseed-follow-retirement-next-record
                   record (pg::physical-reseed-follow-retirement-next-reference fixture-fd record)))
                (baseline (list (retirement-intent-test-nonjournal-facts root)
                                (reseed-mapped-test-tree-facts workspace)))
                (temporary (merge-pathnames "physical-reseed.follow.tmp" root)))
           (dolist (recover '(nil t))
             (retirement-intent-test-reset root record)
             (when recover
               (reseed-follow-owner-test-write temporary (pg::physical-reseed-follow-image candidate)))
             (let ((temporary-inode
                     (when recover
                       (third (nth-value 1 (pg::physical-reseed-follow-entry
                                            fixture-fd "physical-reseed.follow.tmp")))))
                   (writes 0) (captured-owner nil))
               (call-with-retirement-intent-published-owner
                root
                (lambda (owner directory root-fd snapshot)
                  (declare (ignore directory snapshot))
                  (setf captured-owner owner)
                  (let ((pg::*physical-reseed-follow-test-hook*
                          (lambda (point path)
                            (declare (ignore path))
                            (when (member point '(:before-retirement-temporary-create
                                                  :after-retirement-write-chunk))
                              (incf writes)
                              (when recover (error "complete temporary must be reused"))))))
                    (multiple-value-bind (published actual)
                        (pg::physical-reseed-follow-retirement-publish-initial owner)
                      (ok (equal candidate published))
                      (ok (equal actual (pg::physical-reseed-follow-snapshot-at root-fd)))
                      (ok (equal actual (getf (pg::retirement-startup-evidence owner) :snapshot)))
                      (when recover (ok (= temporary-inode (third (getf actual :row)))))
                      (ok (not (probe-file temporary)))
                      (ok (not (pg::retirement-startup-busy-p owner)))
                      (ok (not (pg::retirement-startup-uncertain-p owner)))
                      (ok (pg::postmaster-pid-owned-p))))))
               (ok (if recover (zerop writes) (plusp writes)))
               (ok (not (pg::retirement-startup-active-p captured-owner)))
               (ok (reseed-activation-layout-facts-equal-p
                    baseline (list (retirement-intent-test-nonjournal-facts root)
                                   (reseed-mapped-test-tree-facts workspace))))))
           (retirement-intent-test-reset root record))))))

(deftest reseed-retirement-initial-publication-preserves-invalid-temporaries-before-sync
    (call-with-retirement-intent-test-owner
     (lambda (owner root root-fd snapshot)
       (let* ((record (getf snapshot :record))
              (reference (pg::physical-reseed-follow-retirement-next-reference root-fd record))
              (candidate (pg::physical-reseed-follow-retirement-next-record record reference))
              (wrong-next (pg::physical-reseed-follow-retirement-next-record candidate reference))
              (path (merge-pathnames "physical-reseed.follow.tmp" root))
              (original-sync (symbol-function 'sb-posix:fsync))
              (syncs 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'sb-posix:fsync)
                      (lambda (fd) (incf syncs) (funcall original-sync fd)))
                (dolist (bytes (list (make-array 0 :element-type '(unsigned-byte 8))
                                     (pg::string->bytes "partial")
                                     (pg::physical-reseed-follow-image wrong-next)))
                  (unwind-protect
                       (progn
                         (reseed-follow-owner-test-write path bytes)
                         (ok (handler-case
                                 (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                               (error () t)))
                         (ok (zerop syncs))
                         (ok (equalp bytes (pg::read-bounded-regular-file path (max 1 (length bytes)) :minimum 0)))
                         (ok (equal snapshot (pg::physical-reseed-follow-snapshot-at root-fd)))
                         (ok (not (pg::retirement-startup-busy-p owner)))
                         (ok (not (pg::retirement-startup-uncertain-p owner)))
                         (ok (pg::postmaster-pid-owned-p)))
                    (when (probe-file path) (delete-file path)))))
           (setf (symbol-function 'sb-posix:fsync) original-sync))))))

(defun check-retirement-intent-effect-phases (witness original-held)
  (let ((owner (pg::retirement-intent-owner witness)))
    (unwind-protect
         (progn
           (setf (pg::retirement-intent-effect-p witness) t
                 (pg::retirement-startup-uncertain-p owner) t)
           (dolist
               (case
                   (list
                    (list :complete
                          (lambda () (pg::call-with-physical-reseed-follow-retirement-intent-created
                                      witness (lambda (current) (declare (ignore current))))))
                    (list :predecessor
                          (lambda () (pg::physical-reseed-follow-retirement-intent-write witness)))
                    (list :predecessor
                          (lambda () (pg::physical-reseed-follow-retirement-intent-promote witness)))
                    (list :predecessor
                          (lambda () (pg::physical-reseed-follow-retirement-intent-adopt witness)))
                    (list :writing
                          (lambda () (pg::physical-reseed-follow-retirement-intent-sync
                                      witness :old-final :negative-before-sync :negative-after-sync)))
                    (list :predecessor
                          (lambda () (pg::physical-reseed-follow-retirement-intent-sync
                                      witness :temporary :negative-before-sync :negative-after-sync)))
                    (list :predecessor
                          (lambda () (pg::physical-reseed-follow-retirement-intent-sync
                                      witness :candidate :negative-before-sync :negative-after-sync)))))
             (setf (pg::retirement-intent-phase witness) (first case))
             (ok (handler-case (progn (funcall (second case)) nil)
                   (error (condition) (search "requires phase" (princ-to-string condition))))))
           (setf (pg::retirement-intent-phase witness) :predecessor)
           (ok (handler-case
                   (progn (funcall original-held witness) nil)
                 (error (condition) (search "already started" (princ-to-string condition)))))
           (setf (pg::retirement-intent-temporary-stream witness) :already-held)
           (unwind-protect
                (ok (handler-case
                        (progn
                          (pg::call-with-physical-reseed-follow-retirement-intent-created
                           witness (lambda (current) (declare (ignore current))))
                          nil)
                      (error (condition) (search "already held" (princ-to-string condition)))))
             (setf (pg::retirement-intent-temporary-stream witness) nil))
           (let* ((hit nil)
                  (pg::*physical-reseed-follow-test-hook*
                    (lambda (point path)
                      (declare (ignore path))
                      (when (eq point :negative-before-sync)
                        (setf hit t
                              (pg::retirement-intent-effect-p witness) nil
                              (pg::retirement-startup-uncertain-p owner) nil)))))
             (ok (handler-case
                     (progn
                       (pg::physical-reseed-follow-retirement-intent-sync
                        witness :old-final :negative-before-sync :negative-after-sync)
                       nil)
                   (error (condition)
                     (search "requires an uncertain operation" (princ-to-string condition)))))
             (ok hit)))
      (setf (pg::retirement-intent-phase witness) :predecessor
            (pg::retirement-intent-effect-p witness) nil
            (pg::retirement-startup-uncertain-p owner) nil))))

(deftest reseed-retirement-publication-claims-its-witness-before-proof-callbacks
    (let ((witness (pg::make-physical-reseed-follow-retirement-intent-witness
                    :active-p t :thread sb-thread:*current-thread* :phase :predecessor))
          (scope (symbol-function 'pg::physical-reseed-follow-retirement-intent-check-scope))
          (proof (symbol-function 'pg::physical-reseed-follow-retirement-intent-check))
          (proofs 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-check-scope)
                   (lambda (current) (declare (ignore current)) t)
                   (symbol-function 'pg::physical-reseed-follow-retirement-intent-check)
                   (lambda (current)
                     (declare (ignore current))
                     (incf proofs)
                     (throw 'retirement-publication-claim-cut :cut)))
             (ok (eq :cut
                     (catch 'retirement-publication-claim-cut
                       (pg::physical-reseed-follow-retirement-intent-publish-held witness))))
             (ok (eq :refused
                     (catch 'retirement-publication-claim-cut
                       (handler-case
                           (pg::physical-reseed-follow-retirement-intent-publish-held witness)
                         (error (condition)
                           (when (search "publication already claimed" (princ-to-string condition))
                             :refused))))))
             (ok (= 1 proofs)))
        (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-check-scope) scope
              (symbol-function 'pg::physical-reseed-follow-retirement-intent-check) proof))))

(deftest reseed-retirement-progress-publication-refuses-untyped-or-unmoved-authority
    (let ((scope (symbol-function 'pg::physical-reseed-follow-retirement-intent-check-scope))
          (check (symbol-function 'pg::physical-reseed-follow-retirement-intent-check))
          (sync (symbol-function 'pg::physical-reseed-follow-retirement-intent-sync))
          (effects 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-check-scope)
                   (lambda (witness) (declare (ignore witness)) t)
                   (symbol-function 'pg::physical-reseed-follow-retirement-intent-check)
                   (lambda (witness) (declare (ignore witness)) t)
                   (symbol-function 'pg::physical-reseed-follow-retirement-intent-sync)
                   (lambda (&rest arguments)
                     (declare (ignore arguments))
                     (incf effects)
                     (error "unexpected progress publication effect")))
             (dolist (case '((1 nil nil "strict Active2 predecessor")
                             (0 (:phase :retiring :step 0) nil "strict Active2 predecessor")
                             (1 (:phase :retiring :step 0) t "live archive authority")))
               (destructuring-bind (prefix retirement authority message) case
                 (let* ((owner (pg::make-physical-reseed-follow-retirement-startup-owner))
                        (witness
                          (pg::make-physical-reseed-follow-retirement-intent-witness
                           :owner owner :thread sb-thread:*current-thread* :active-p t :phase :predecessor
                           :proof (list :prefix prefix)
                           :snapshot (list :record (list :retirement retirement)))))
                   (ok (handler-case
                           (progn
                             (pg::physical-reseed-follow-retirement-intent-publish-held witness authority)
                             nil)
                         (error (condition) (search message (princ-to-string condition)))))
                   (ok (pg::retirement-intent-publication-claimed-p witness))
                   (ng (pg::retirement-intent-effect-p witness))
                   (ng (pg::retirement-startup-uncertain-p owner)))))
             (let* ((publisher (pg::make-physical-reseed-follow-retirement-intent-witness))
                    (other (pg::make-physical-reseed-follow-retirement-intent-witness))
                    (authority (pg::make-physical-reseed-follow-retirement-archive-witness :intent other)))
               (ok (handler-case
                       (progn
                         (pg::physical-reseed-follow-retirement-authorize-progress authority publisher)
                         nil)
                     (error (condition) (search "belongs to another publisher" (princ-to-string condition))))))
             (ok (zerop effects)))
        (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-check-scope) scope
              (symbol-function 'pg::physical-reseed-follow-retirement-intent-check) check
              (symbol-function 'pg::physical-reseed-follow-retirement-intent-sync) sync))))

(deftest reseed-retirement-archive-claims-its-witness-before-proof-callbacks
    (let ((witness (pg::make-physical-reseed-follow-retirement-archive-witness
                    :active-p t :thread sb-thread:*current-thread* :phase :ready))
          (check (symbol-function 'pg::physical-reseed-follow-retirement-archive-check))
          (checks 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-reseed-follow-retirement-archive-check)
                   (lambda (current)
                     (declare (ignore current))
                     (incf checks)
                     (throw 'retirement-archive-claim-cut :cut)))
             (ok (eq :cut (catch 'retirement-archive-claim-cut
                            (pg::physical-reseed-follow-retirement-archive-run witness))))
             (ok (handler-case
                     (progn (pg::physical-reseed-follow-retirement-archive-run witness) nil)
                   (error (condition) (search "already claimed" (princ-to-string condition)))))
             (ok (= 1 checks)))
        (setf (symbol-function 'pg::physical-reseed-follow-retirement-archive-check) check))))

(deftest reseed-retirement-publication-rejects-inconsistent-phase-and-temporary-ownership
    (let ((scope (symbol-function 'pg::physical-reseed-follow-retirement-intent-check-scope))
          (check (symbol-function 'pg::physical-reseed-follow-retirement-intent-check))
          (sync (symbol-function 'pg::physical-reseed-follow-retirement-intent-sync))
          (effects 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-check-scope)
                   (lambda (witness) (declare (ignore witness)) t)
                   (symbol-function 'pg::physical-reseed-follow-retirement-intent-check)
                   (lambda (witness) (declare (ignore witness)) t)
                   (symbol-function 'pg::physical-reseed-follow-retirement-intent-sync)
                   (lambda (&rest arguments)
                     (declare (ignore arguments))
                     (incf effects)
                     (error "unexpected retirement publication effect")))
             (dolist (phase '(:predecessor :complete))
               (let* ((owner (pg::make-physical-reseed-follow-retirement-startup-owner))
                      (witness
                        (pg::make-physical-reseed-follow-retirement-intent-witness
                         :owner owner :phase phase :active-p t :thread sb-thread:*current-thread*
                         :temporary-stream (when (eq phase :predecessor) :held)
                         :temporary-fd (when (eq phase :predecessor) 1))))
                 (ok (handler-case
                         (progn (pg::physical-reseed-follow-retirement-intent-publish-held witness) nil)
                       (error (condition) (search "changed phase" (princ-to-string condition)))))
                 (ok (zerop effects))
                 (ok (not (pg::retirement-intent-effect-p witness)))
                 (ok (not (pg::retirement-startup-uncertain-p owner))))))
        (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-check-scope) scope
              (symbol-function 'pg::physical-reseed-follow-retirement-intent-check) check
              (symbol-function 'pg::physical-reseed-follow-retirement-intent-sync) sync))))

(deftest reseed-retirement-effect-leaves-require-uncertainty-before-filesystem-effects
    (let ((original-held (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held))
          (captured nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held)
                   (lambda (witness)
                     (setf captured witness)
                     (let ((original-sync (symbol-function 'sb-posix:fsync))
                           (original-open (symbol-function 'pg::physical-image-openat))
                           (original-write (symbol-function 'pg::physical-adoption-install-write-bytes))
                           (effects 0))
                       (unwind-protect
                            (progn
                              (setf (symbol-function 'sb-posix:fsync)
                                    (lambda (&rest arguments)
                                      (declare (ignore arguments))
                                      (incf effects)
                                      (error "unexpected sync before uncertainty"))
                                    (symbol-function 'pg::physical-adoption-install-write-bytes)
                                    (lambda (&rest arguments)
                                      (declare (ignore arguments))
                                      (incf effects)
                                      (error "unexpected write before uncertainty"))
                                    (symbol-function 'pg::physical-image-openat)
                                    (lambda (&rest arguments)
                                      (when (logtest sb-posix:o-creat (third arguments))
                                        (incf effects)
                                        (error "unexpected create before uncertainty"))
                                      (apply original-open arguments)))
                              (dolist
                                  (effect
                                   (list
                                    (lambda () (pg::physical-reseed-follow-retirement-intent-sync
                                                witness :predecessor-root :negative-before-sync :negative-after-sync))
                                    (lambda () (pg::call-with-physical-reseed-follow-retirement-intent-created
                                                witness (lambda (current) (declare (ignore current)))))
                                    (lambda () (pg::physical-reseed-follow-retirement-intent-write witness))
                                    (lambda () (pg::physical-reseed-follow-retirement-intent-promote witness))
                                    (lambda () (pg::physical-reseed-follow-retirement-intent-adopt witness))))
                                (unwind-protect
                                     (ok (handler-case (progn (funcall effect) nil)
                                           (error (condition)
                                             (search "requires an uncertain operation" (princ-to-string condition)))))
                                  (setf (pg::retirement-intent-active-p witness) t))
                                (ok (zerop effects))
                                (ok (not (pg::retirement-intent-effect-p witness)))
                                (ok (not (pg::retirement-startup-uncertain-p
                                          (pg::retirement-intent-owner witness)))))
                              (check-retirement-intent-effect-phases witness original-held)
                              (ok (zerop effects)))
                         (setf (symbol-function 'sb-posix:fsync) original-sync
                               (symbol-function 'pg::physical-image-openat) original-open
                               (symbol-function 'pg::physical-adoption-install-write-bytes) original-write)))
                     :checked))
             (call-with-retirement-intent-test-owner
              (lambda (owner root root-fd snapshot)
                (declare (ignore root))
                (ok (eq :checked (pg::physical-reseed-follow-retirement-publish-initial owner)))
                (ok (equal snapshot (pg::physical-reseed-follow-snapshot-at root-fd)))
                (ok (not (pg::retirement-startup-busy-p owner)))
                (ok (not (pg::retirement-startup-uncertain-p owner))))))
        (setf (symbol-function 'pg::physical-reseed-follow-retirement-intent-publish-held) original-held))
      (ok (not (pg::retirement-intent-active-p captured)))
      (ok (handler-case
              (progn (pg::physical-reseed-follow-retirement-intent-check-scope captured) nil)
            (error (condition) (search "ended or changed thread" (princ-to-string condition)))))))

(deftest reseed-retirement-initial-publication-fences-every-publication-cut
    (dolist (point '(:after-retirement-old-final-fsync
                     :after-retirement-predecessor-directory-fsync
                     :after-retirement-temporary-create
                     :after-retirement-write-chunk
                     :after-retirement-temporary-fsync
                     :after-retirement-rename
                     :after-retirement-candidate-fsync
                     :after-retirement-directory-fsync
                     :after-retirement-readback))
      (ok
       (eq :checked
           (catch 'retirement-publication-cut-checked
             (call-with-retirement-intent-test-owner
              (lambda (owner root root-fd snapshot)
                (let* ((record (getf snapshot :record))
                       (expected (pg::physical-reseed-follow-retirement-next-record
                                  record (pg::physical-reseed-follow-retirement-next-reference root-fd record)))
                       (bytes (pg::physical-reseed-follow-image expected))
                       (pg::*physical-reseed-follow-write-limit* (ceiling (length bytes) 2))
                       (injected nil)
                       (pg::*physical-reseed-follow-test-hook*
                         (lambda (event path)
                           (declare (ignore path))
                           (when (eq event point)
                             (setf injected t)
                             (error "injected retirement publication cut")))))
                  (ok
                   (handler-case
                       (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                     (error (condition)
                       (search "injected retirement publication cut" (princ-to-string condition)))))
                  (ok injected)
                  (ok (not (pg::retirement-startup-busy-p owner)))
                  (ok (pg::retirement-startup-uncertain-p owner))
                  (ok
                   (handler-case
                       (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                     (error (condition) (search "busy or uncertain" (princ-to-string condition)))))
                  (ok (equal snapshot (getf (pg::retirement-startup-evidence owner) :snapshot)))
                  (ok (pg::postmaster-pid-owned-p))
                  (let* ((actual (pg::physical-reseed-follow-snapshot-at root-fd))
                         (temporary (merge-pathnames "physical-reseed.follow.tmp" root))
                         (renamed (member point '(:after-retirement-rename
                                                  :after-retirement-candidate-fsync
                                                  :after-retirement-directory-fsync
                                                  :after-retirement-readback))))
                    (if renamed
                        (progn
                          (ok (equal expected (getf actual :record)))
                          (ok (not (probe-file temporary))))
                        (progn
                          (ok (equal snapshot actual))
                          (cond
                            ((member point '(:after-retirement-old-final-fsync
                                             :after-retirement-predecessor-directory-fsync))
                             (ok (not (probe-file temporary))))
                            ((eq point :after-retirement-temporary-create)
                             (ok (zerop (length (pg::read-bounded-regular-file temporary 1 :minimum 0)))))
                            ((eq point :after-retirement-write-chunk)
                             (ok (equalp (subseq bytes 0 (ceiling (length bytes) 2))
                                         (pg::recovery-read-bytes temporary))))
                            (t (ok (equalp bytes (pg::recovery-read-bytes temporary))))))))
                  (throw 'retirement-publication-cut-checked :checked)))))))))

(deftest reseed-retirement-publication-fences-throw-and-self-interrupt
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (offline root workspace fixture-fd initial check)
       (declare (ignore fixture-fd check))
       (close (pg::physical-adoption-owner-lock offline))
       (setf (pg::physical-adoption-owner-active-p offline) nil)
       (let ((record (getf initial :record))
             (baseline (list (retirement-intent-test-nonjournal-facts root)
                             (reseed-mapped-test-tree-facts workspace))))
         (dolist (mode '(:throw :interrupt))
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
             (let ((captured-owner nil))
               (ok
                (eq :checked
                    (catch 'retirement-nonlocal-checked
                      (call-with-retirement-intent-published-owner
                       root
                       (lambda (owner directory root-fd snapshot)
                         (declare (ignore directory))
                         (setf captured-owner owner)
                         (let* ((candidate
                                  (pg::physical-reseed-follow-retirement-next-record
                                   record
                                   (pg::physical-reseed-follow-retirement-next-reference root-fd record)))
                                (bytes (pg::physical-reseed-follow-image candidate))
                                (pg::*physical-reseed-follow-write-limit* (ceiling (length bytes) 2))
                                (injected nil)
                                (pg::*physical-reseed-follow-test-hook*
                                  (lambda (event path)
                                    (declare (ignore path))
                                    (when (eq event point)
                                      (setf injected t)
                                      (ecase mode
                                        (:throw (throw 'retirement-nonlocal-cut :cut))
                                        (:interrupt
                                         (sb-thread:interrupt-thread
                                          sb-thread:*current-thread*
                                          (lambda () (throw 'retirement-nonlocal-cut :cut)))))))))
                           (ok (eq :cut
                                   (catch 'retirement-nonlocal-cut
                                     (pg::physical-reseed-follow-retirement-publish-initial owner)
                                     :returned)))
                           (ok injected)
                           (ok (not (pg::retirement-startup-busy-p owner)))
                           (ok (pg::retirement-startup-uncertain-p owner))
                           (ok (equal snapshot (getf (pg::retirement-startup-evidence owner) :snapshot)))
                           (ok (handler-case
                                   (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                                 (error (condition)
                                   (search "busy or uncertain" (princ-to-string condition)))))
                           (let ((actual (pg::physical-reseed-follow-snapshot-at root-fd))
                                 (temporary (merge-pathnames "physical-reseed.follow.tmp" root)))
                             (if (member point '(:after-retirement-rename :after-retirement-candidate-fsync
                                                 :after-retirement-directory-fsync :after-retirement-readback))
                                 (progn
                                   (ok (equal candidate (getf actual :record)))
                                   (ok (not (probe-file temporary))))
                                 (progn
                                   (ok (equal snapshot actual))
                                   (cond
                                     ((member point '(:after-retirement-old-final-fsync
                                                      :after-retirement-predecessor-directory-fsync))
                                      (ok (not (probe-file temporary))))
                                     ((eq point :after-retirement-temporary-create)
                                      (ok (zerop (length (pg::read-bounded-regular-file temporary 1 :minimum 0)))))
                                     ((eq point :after-retirement-write-chunk)
                                      (ok (equalp (subseq bytes 0 (ceiling (length bytes) 2))
                                                  (pg::recovery-read-bytes temporary))))
                                     (t (ok (equalp bytes (pg::recovery-read-bytes temporary))))))))
                           (ok (pg::postmaster-pid-owned-p))
                           (ok (reseed-activation-layout-facts-equal-p
                                baseline
                                (list (retirement-intent-test-nonjournal-facts root)
                                      (reseed-mapped-test-tree-facts workspace))))
                           (throw 'retirement-nonlocal-checked :checked)))))))
               (ok (not (pg::retirement-startup-active-p captured-owner))))))
         (retirement-intent-test-reset root record)))))
