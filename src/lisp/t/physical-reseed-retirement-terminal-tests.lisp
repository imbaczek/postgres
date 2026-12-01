;;;; physical-reseed-retirement-terminal-tests.lisp -- Archive progress and terminal receipt recovery.

(in-package #:pg-physical-tests)

(deftest reseed-retirement-install-archive-publishes-progress-under-owned-pid
    (call-with-retirement-intent-test-owner
     (lambda (owner root root-fd snapshot)
       (let* ((before (getf snapshot :record))
              (reference (pg::physical-adoption-attempt-value-copy
                          (getf (getf before :retirement) :attempt-file)))
              (points nil)
              (pg::*physical-reseed-follow-test-hook*
                (lambda (point path)
                  (declare (ignore path))
                  (push point points)))
              (result
                (handler-case
                    (funcall (symbol-function 'pg::physical-reseed-follow-retirement-archive-install) owner)
                  (error (condition)
                    (format t "~%RETIREMENT-ARCHIVE-INSTALL-REFUSAL ~a~%" condition)
                    nil))))
         (ok result)
         (when result
           (ok (eq :retiring (getf (getf result :retirement) :phase)))
           (ok (= 1 (getf (getf result :retirement) :step)))
           (ok (equal reference (getf (getf result :retirement) :attempt-file)))
           (ng (probe-file (merge-pathnames "physical-reseed.install" root)))
           (let* ((workspace (getf (getf result :configuration) :workspace))
                  (saved (merge-pathnames "saved/physical-reseed.install" (getf workspace :directory))))
             (ok (= 1 (sb-posix:stat-nlink (sb-posix:lstat (namestring saved)))))))
         (ng (pg::retirement-startup-uncertain-p owner))
         (ng (pg::retirement-startup-busy-p owner))
         (ok (equal result (getf (pg::physical-reseed-follow-snapshot-at root-fd) :record)))
         (when result
           (let ((ordered (reverse points)))
             (ok (< (position :after-retirement-archive-saved-fsync ordered)
                    (position :before-retirement-archive-unlink ordered)
                    (position :after-retirement-archive-root-fsync ordered)
                    (position :before-retirement-old-final-fsync ordered))))
           (pg::call-with-physical-reseed-follow-retirement-startup-observation
            owner
            (lambda (descriptors state verify)
              (declare (ignore descriptors))
              (ok (= 1 (getf state :prefix)))
              (ok (funcall verify)))))))
     (lambda (root root-fd snapshot)
       (reseed-retirement-layout-write
        root (reseed-retirement-test-initial-candidate root-fd snapshot)))))

(defun prepare-retirement-install-archive-test (root root-fd snapshot geometry)
  (let* ((record (reseed-retirement-test-initial-candidate root-fd snapshot))
         (workspace (getf (getf record :configuration) :workspace))
         (saved (merge-pathnames "saved/" (getf workspace :directory)))
         (source (merge-pathnames "physical-reseed.install" root))
         (target (merge-pathnames "physical-reseed.install" saved)))
    (reseed-retirement-layout-write root record)
    (ecase geometry
      (:source)
      ((:alias :saved :temporary)
       (sb-posix:link (namestring source) (namestring target))
       (unless (eq geometry :alias) (delete-file source))))
    (when (eq geometry :temporary)
      (reseed-follow-owner-test-write
       (merge-pathnames "physical-reseed.follow.tmp" root)
       (pg::physical-reseed-follow-image
        (pg::physical-reseed-follow-retirement-next-record
         record (getf (getf record :retirement) :attempt-file)))))
    record))

(defun prepare-retirement-attempt-archive-test (root root-fd snapshot geometry)
  (let* ((initial (prepare-retirement-install-archive-test root root-fd snapshot :saved))
         (record (pg::physical-reseed-follow-retirement-next-record
                  initial (getf (getf initial :retirement) :attempt-file)))
         (workspace (getf (getf record :configuration) :workspace))
         (source (merge-pathnames "physical-reseed.attempt" root))
         (saved (merge-pathnames "saved/physical-reseed.attempt" (getf workspace :directory))))
    (reseed-retirement-layout-write root record)
    (ecase geometry
      (:source)
      ((:alias :saved :temporary)
       (sb-posix:link (namestring source) (namestring saved))
       (unless (eq geometry :alias) (delete-file source))))
    (when (eq geometry :temporary)
      (reseed-follow-owner-test-write
       (merge-pathnames "physical-reseed.follow.tmp" root)
       (pg::physical-reseed-follow-image
        (pg::physical-reseed-follow-retirement-next-record
         record (getf (getf record :retirement) :attempt-file)))))
    record))

(deftest reseed-retirement-startup-expected-verifies-and-detaches-the-projection
    (let* ((observe (symbol-function 'pg::call-with-physical-reseed-follow-retirement-startup-observation))
           (project (symbol-function 'pg::physical-reseed-follow-retirement-intent-layout))
           (owner (list :owner))
           (descriptors (list :descriptors))
           (state (list :layout (list :old t) :items (list (list 1 2)) :verified nil))
           (events nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::call-with-physical-reseed-follow-retirement-startup-observation)
                   (lambda (current function)
                     (assert (eq owner current))
                     (funcall function descriptors state
                              (lambda ()
                                (push :verify events)
                                (setf (getf state :verified) t))))
                   (symbol-function 'pg::physical-reseed-follow-retirement-intent-layout)
                   (lambda (current layout)
                     (assert (eq descriptors current))
                     (assert (eq layout (getf state :layout)))
                     (push :project events)
                     (list :projected t)))
             (let ((result (pg::physical-reseed-follow-retirement-intent-startup-expected owner)))
               (ok (equal '(:verify :project) (reverse events)))
               (ok (getf result :verified))
               (ok (equal '(:projected t) (getf result :layout)))
               (ng (eq state result))
               (setf (caar (getf result :items)) 9)
               (ok (= 1 (caar (getf state :items))))))
        (setf (symbol-function 'pg::call-with-physical-reseed-follow-retirement-startup-observation) observe
              (symbol-function 'pg::physical-reseed-follow-retirement-intent-layout) project))))

(defun retirement-terminal-test-authority ()
  (let* ((owner (pg::make-physical-reseed-follow-retirement-startup-owner))
         (proof (list :prefix 2))
         (intent (pg::make-physical-reseed-follow-retirement-intent-witness
                  :owner owner :thread sb-thread:*current-thread* :active-p t
                  :phase :predecessor :publication-claimed-p t :proof proof
                  :snapshot (list :record (list :retirement (list :phase :retiring :step 2)))
                  :candidate (list :retirement (list :phase :retired :step 2)))))
    (pg::make-physical-reseed-follow-retirement-terminal-witness
     :intent intent :thread sb-thread:*current-thread* :active-p t :phase :ready
     :binding (pg::physical-reseed-follow-retirement-intent-binding intent)
     :proof proof)))

(deftest reseed-retirement-terminal-refuses-invalid-authority-before-effects
    (dolist (case '(:inactive :thread :binding :predecessor-phase :predecessor-step
                    :candidate-phase :candidate-step :prefix :alias :phase :publisher :claim))
      (let* ((authority (retirement-terminal-test-authority))
             (intent (pg::retirement-terminal-intent authority))
             (owner (pg::retirement-intent-owner intent))
             (publisher intent))
        (ecase case
          (:inactive (setf (pg::retirement-terminal-active-p authority) nil))
          (:thread (setf (pg::retirement-terminal-thread authority) nil))
          (:binding (setf (pg::retirement-terminal-binding authority) nil))
          (:predecessor-phase
           (setf (getf (getf (getf (pg::retirement-intent-snapshot intent) :record) :retirement) :phase) :retired))
          (:predecessor-step
           (setf (getf (getf (getf (pg::retirement-intent-snapshot intent) :record) :retirement) :step) 1))
          (:candidate-phase
           (setf (getf (getf (pg::retirement-intent-candidate intent) :retirement) :phase) :retiring))
          (:candidate-step
           (setf (getf (getf (pg::retirement-intent-candidate intent) :retirement) :step) 1))
          (:prefix (setf (getf (pg::retirement-terminal-proof authority) :prefix) 1))
          (:alias (setf (getf (pg::retirement-terminal-proof authority) :location) :install))
          (:phase (setf (pg::retirement-terminal-phase authority) :checking))
          (:publisher (setf publisher (pg::make-physical-reseed-follow-retirement-intent-witness)))
          (:claim (setf (pg::retirement-intent-publication-claimed-p intent) nil)))
        (ok (handler-case
                (progn (pg::physical-reseed-follow-retirement-authorize-progress authority publisher) nil)
              (error () t)))
        (ng (pg::retirement-intent-effect-p intent))
        (ng (pg::retirement-startup-uncertain-p owner)))))

(deftest reseed-retirement-terminal-consumes-authority-before-proof-callbacks
    (let* ((authority (retirement-terminal-test-authority))
           (intent (pg::retirement-terminal-intent authority))
           (next (symbol-function 'pg::physical-reseed-follow-retirement-next-record))
           (check (symbol-function 'pg::physical-reseed-follow-retirement-terminal-check))
           (checks 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-reseed-follow-retirement-next-record)
                   (lambda (&rest arguments)
                     (declare (ignore arguments))
                     (pg::retirement-intent-candidate intent))
                   (symbol-function 'pg::physical-reseed-follow-retirement-terminal-check)
                   (lambda (current)
                     (declare (ignore current))
                     (incf checks)
                     (throw 'terminal-claim-cut :cut)))
             (ok (eq :cut
                     (catch 'terminal-claim-cut
                       (pg::physical-reseed-follow-retirement-authorize-progress authority intent))))
             (ok (eq :checking (pg::retirement-terminal-phase authority)))
             (ok (handler-case
                     (progn (pg::physical-reseed-follow-retirement-authorize-progress authority intent) nil)
                   (error () t)))
             (ok (= 1 checks))
             (ng (pg::retirement-intent-effect-p intent))
             (ng (pg::retirement-startup-uncertain-p (pg::retirement-intent-owner intent))))
        (setf (symbol-function 'pg::physical-reseed-follow-retirement-next-record) next
              (symbol-function 'pg::physical-reseed-follow-retirement-terminal-check) check))))

(deftest reseed-retirement-terminal-latches-uncertainty-between-proof-checks
    (dolist (cut '(1 2))
      (let* ((authority (retirement-terminal-test-authority))
             (intent (pg::retirement-terminal-intent authority))
             (owner (pg::retirement-intent-owner intent))
             (next (symbol-function 'pg::physical-reseed-follow-retirement-next-record))
             (check (symbol-function 'pg::physical-reseed-follow-retirement-terminal-check))
             (checks 0) (states nil))
        (unwind-protect
             (progn
               (setf (symbol-function 'pg::physical-reseed-follow-retirement-next-record)
                     (lambda (&rest arguments)
                       (declare (ignore arguments))
                       (pg::retirement-intent-candidate intent))
                     (symbol-function 'pg::physical-reseed-follow-retirement-terminal-check)
                     (lambda (current)
                       (declare (ignore current))
                       (incf checks)
                       (push (list (pg::retirement-terminal-phase authority)
                                   (pg::retirement-intent-effect-p intent)
                                   (pg::retirement-startup-uncertain-p owner))
                             states)
                       (when (= checks cut)
                         (throw 'terminal-latch-cut :cut))))
               (ok (eq :cut
                       (catch 'terminal-latch-cut
                         (pg::physical-reseed-follow-retirement-authorize-progress authority intent))))
               (ok (= cut checks))
               (ok (equal (reverse states)
                          (if (= cut 1) '((:checking nil nil))
                              '((:checking nil nil) (:publishing t t)))))
               (ok (eql (= cut 2) (not (null (pg::retirement-intent-effect-p intent))))))
          (setf (symbol-function 'pg::physical-reseed-follow-retirement-next-record) next
                (symbol-function 'pg::physical-reseed-follow-retirement-terminal-check) check)))))

(deftest reseed-retirement-terminal-refuses-unknown-phases-before-proof
    (let ((authority (retirement-terminal-test-authority)))
      (setf (pg::retirement-terminal-phase authority) :unknown)
      (ok (handler-case
              (progn (pg::physical-reseed-follow-retirement-terminal-check authority) nil)
            (error (condition) (search "requires phase" (princ-to-string condition)))))
      (ng (pg::retirement-intent-effect-p (pg::retirement-terminal-intent authority)))))

(deftest reseed-retirement-terminal-context-refuses-normal-return-without-publication
    (let* ((authority (retirement-terminal-test-authority))
           (intent (pg::retirement-terminal-intent authority))
           (proof (pg::retirement-terminal-proof authority))
           (base (symbol-function 'pg::call-with-physical-reseed-follow-retirement-intent-base-context))
           (observe (symbol-function 'pg::physical-reseed-follow-retirement-prefix-proof-at))
           (check (symbol-function 'pg::physical-reseed-follow-retirement-intent-check))
           (captured nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::call-with-physical-reseed-follow-retirement-intent-base-context)
                   (lambda (owner expected make-candidate function)
                     (declare (ignore owner expected make-candidate))
                     (funcall function intent))
                   (symbol-function 'pg::physical-reseed-follow-retirement-prefix-proof-at)
                   (lambda (&rest arguments) (declare (ignore arguments)) proof)
                   (symbol-function 'pg::physical-reseed-follow-retirement-intent-check)
                   (lambda (current) (declare (ignore current)) t))
             (ok (handler-case
                     (progn
                       (pg::call-with-physical-reseed-follow-retirement-terminal-context
                        (pg::retirement-intent-owner intent) proof
                        (lambda (current) (setf captured current) :returned))
                       nil)
                   (error (condition) (search "requires phase" (princ-to-string condition)))))
             (ok captured)
             (when captured
               (ng (pg::retirement-terminal-active-p captured))
               (ok (eq :ready (pg::retirement-terminal-phase captured))))
             (ng (pg::retirement-intent-effect-p intent))
             (ng (pg::retirement-startup-uncertain-p (pg::retirement-intent-owner intent))))
        (setf (symbol-function 'pg::call-with-physical-reseed-follow-retirement-intent-base-context) base
              (symbol-function 'pg::physical-reseed-follow-retirement-prefix-proof-at) observe
              (symbol-function 'pg::physical-reseed-follow-retirement-intent-check) check))))

(deftest reseed-retirement-terminal-refuses-invalid-observations-before-publication
    (let ((operation (symbol-function 'pg::call-with-physical-reseed-follow-retirement-operation))
          (observe (symbol-function 'pg::call-with-physical-reseed-follow-retirement-startup-observation))
          (publish (symbol-function 'pg::call-with-physical-reseed-follow-retirement-terminal-context))
          (state nil) (publications 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::call-with-physical-reseed-follow-retirement-operation)
                   (lambda (owner function) (declare (ignore owner)) (funcall function))
                   (symbol-function 'pg::call-with-physical-reseed-follow-retirement-startup-observation)
                   (lambda (owner function) (declare (ignore owner function)) state)
                   (symbol-function 'pg::call-with-physical-reseed-follow-retirement-terminal-context)
                   (lambda (&rest arguments) (declare (ignore arguments)) (incf publications)))
             (dolist (case '((:retiring 1 2 nil nil "requires Retiring2")
                             (:retiring 2 1 nil nil "requires Retiring2")
                             (:retiring 2 2 :attempt nil "requires Retiring2")
                             (:active 2 2 nil nil "requires Retiring2")
                             (:retired 2 2 nil t "retry requires stable Retired2")))
               (destructuring-bind (phase step prefix alias temporary message) case
                 (let ((owner (pg::make-physical-reseed-follow-retirement-startup-owner)))
                   (setf state (list :snapshot (list :record (list :retirement (list :phase phase :step step)))
                                     :prefix prefix :location alias :temporary-file temporary))
                   (ok (handler-case
                           (progn (pg::physical-reseed-follow-retirement-publish-terminal owner) nil)
                         (error (condition) (search message (princ-to-string condition)))))
                   (ng (pg::retirement-startup-uncertain-p owner))
                   (ng (pg::retirement-startup-busy-p owner)))))
             (ok (zerop publications)))
        (setf (symbol-function 'pg::call-with-physical-reseed-follow-retirement-operation) operation
              (symbol-function 'pg::call-with-physical-reseed-follow-retirement-startup-observation) observe
              (symbol-function 'pg::call-with-physical-reseed-follow-retirement-terminal-context) publish))))

(defun prepare-retirement-terminal-test (root root-fd snapshot temporary-p)
  (let* ((before (prepare-retirement-attempt-archive-test root root-fd snapshot :saved))
         (record (pg::physical-reseed-follow-retirement-next-record
                  before (getf (getf before :retirement) :attempt-file))))
    (reseed-retirement-layout-write root record)
    (when temporary-p
      (reseed-follow-owner-test-write
       (merge-pathnames "physical-reseed.follow.tmp" root)
       (pg::physical-reseed-follow-image
        (pg::physical-reseed-follow-retirement-next-record
         record (getf (getf record :retirement) :attempt-file)))))
    record))

(defun check-retirement-terminal-publication-geometries (kinds)
  (dolist (kind kinds)
    (dolist (temporary-p '(nil t))
      (call-with-retirement-intent-test-owner
       (lambda (owner root root-fd snapshot)
         (let* ((before (getf snapshot :record))
                (candidate (pg::physical-reseed-follow-retirement-next-record
                            before (getf (getf before :retirement) :attempt-file)))
                (facts (retirement-intent-test-nonjournal-facts root))
                (temporary (merge-pathnames "physical-reseed.follow.tmp" root))
                (inode (when temporary-p
                         (sb-posix:stat-ino (sb-posix:lstat (namestring temporary)))))
                (fsync (symbol-function 'sb-posix:fsync))
                (link (symbol-function 'pg::port-linkat))
                (unlink (symbol-function 'pg::port-unlinkat))
                (syncs 0) (links 0) (unlinks 0) (points nil))
           (unwind-protect
                (progn
                  (setf (symbol-function 'sb-posix:fsync)
                        (lambda (fd) (incf syncs) (funcall fsync fd))
                        (symbol-function 'pg::port-linkat)
                        (lambda (&rest arguments) (incf links) (apply link arguments))
                        (symbol-function 'pg::port-unlinkat)
                        (lambda (&rest arguments) (incf unlinks) (apply unlink arguments)))
                  (let ((pg::*physical-reseed-follow-test-hook*
                          (lambda (event path) (declare (ignore path)) (push event points))))
                    (multiple-value-bind (record final)
                        (pg::physical-reseed-follow-retirement-publish-terminal owner)
                      (ok (eq :retired (getf (getf record :retirement) :phase)))
                      (ok (= 2 (getf (getf record :retirement) :step)))
                      (ok (equal candidate record))
                      (ok (equal final (pg::physical-reseed-follow-snapshot-at root-fd)))
                      (ok (equalp facts (retirement-intent-test-nonjournal-facts root)))
                      (ok (zerop links))
                      (ok (zerop unlinks))
                      (ok (plusp syncs))
                      (let ((order '(:after-retirement-old-final-fsync
                                     :after-retirement-predecessor-directory-fsync
                                     :after-retirement-temporary-fsync :after-retirement-rename
                                     :after-retirement-candidate-fsync :after-retirement-directory-fsync
                                     :after-retirement-readback)))
                        (ok (equal order
                                   (remove-if-not (lambda (event) (member event order))
                                                  (reverse points)))))
                      (unless inode
                        (ok (member :after-retirement-temporary-create points))
                        (ok (member :after-retirement-write-chunk points)))
                      (when inode
                        (ok (= inode (second (getf final :identity))))
                        (ng (member :after-retirement-temporary-create points))
                        (ng (member :after-retirement-write-chunk points)))
                      (ng (probe-file temporary))
                      (ng (pg::retirement-startup-uncertain-p owner))
                      (ng (pg::retirement-startup-busy-p owner))
                      (setf syncs 0 links 0 unlinks 0 points nil)
                      (multiple-value-bind (again again-snapshot)
                          (pg::physical-reseed-follow-retirement-publish-terminal owner)
                        (ok (equal record again))
                        (ok (equal final again-snapshot)))
                      (ok (equalp facts (retirement-intent-test-nonjournal-facts root)))
                      (ok (zerop syncs))
                      (ok (zerop links))
                      (ok (zerop unlinks))
                      (ng (intersection points *retirement-archive-test-effect-points*)))))
             (setf (symbol-function 'sb-posix:fsync) fsync
                   (symbol-function 'pg::port-linkat) link
                   (symbol-function 'pg::port-unlinkat) unlink))))
       (lambda (root root-fd snapshot)
         (prepare-retirement-terminal-test root root-fd snapshot temporary-p))
       kind))))

(deftest reseed-retirement-terminal-publishes-and-recovers-every-geometry
    (check-retirement-terminal-publication-geometries
     '(:same-timeline :retained-timeline :before-fork :at-fork :later-writer)))

(deftest reseed-retirement-terminal-shared-startup-projection-preserves-publication-and-retry
    (check-retirement-terminal-publication-geometries '(:same-timeline)))

(defun check-retirement-terminal-test-cut (root record point mode)
  (retirement-intent-test-reset root record)
  (catch 'terminal-cut-checked
    (call-with-retirement-intent-published-owner
     root
     (lambda (owner directory root-fd snapshot)
       (declare (ignore directory))
       (let* ((baseline (retirement-intent-test-nonjournal-facts root))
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
                      (:error (error "injected terminal publication cut"))
                      (:throw (throw 'terminal-injected-cut :cut))
                      (:interrupt
                       (sb-thread:interrupt-thread
                        sb-thread:*current-thread*
                        (lambda () (error "injected terminal publication cut")))))))))
         (let ((outcome
                 (catch 'terminal-injected-cut
                   (handler-case
                       (progn (pg::physical-reseed-follow-retirement-publish-terminal owner) :returned)
                     (error (condition)
                       (if (search "injected terminal publication cut" (princ-to-string condition))
                           :error
                           (progn (format t "~%TERMINAL-UNEXPECTED-CUT ~s ~s ~a~%" point mode condition)
                                  :wrong-error)))))))
           (ok (eq (if (eq mode :throw) :cut :error) outcome)))
         (ok injected)
         (ng (pg::retirement-startup-busy-p owner))
         (ok (pg::retirement-startup-uncertain-p owner))
         (ok (handler-case
                 (progn (pg::physical-reseed-follow-retirement-publish-terminal owner) nil)
               (error (condition) (search "busy or uncertain" (princ-to-string condition)))))
         (ok (equal snapshot (getf (pg::retirement-startup-evidence owner) :snapshot)))
         (ok (pg::postmaster-pid-owned-p))
         (let ((actual (pg::physical-reseed-follow-snapshot-at root-fd))
               (temporary (merge-pathnames "physical-reseed.follow.tmp" root)))
           (if (member point '(:after-retirement-rename :after-retirement-candidate-fsync
                               :after-retirement-directory-fsync :after-retirement-readback))
               (progn (ok (equal candidate (getf actual :record))) (ng (probe-file temporary)))
               (progn
                 (ok (equal snapshot actual))
                 (case point
                   (:after-retirement-temporary-create
                    (ok (zerop (length (pg::read-bounded-regular-file temporary 1 :minimum 0)))))
                   (:after-retirement-write-chunk
                    (ok (equalp (subseq bytes 0 (ceiling (length bytes) 2))
                                (lineage-test-bytes temporary))))
                   (:after-retirement-temporary-fsync
                    (ok (equalp bytes (lineage-test-bytes temporary))))
                   (otherwise (ng (probe-file temporary)))))))
         (ok (equalp baseline (retirement-intent-test-nonjournal-facts root)))
         (throw 'terminal-cut-checked :checked))))))

(deftest reseed-retirement-terminal-fences-error-throw-and-self-interrupt-cuts
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (offline root workspace root-fd snapshot check)
       (declare (ignore workspace check))
       (let ((record (prepare-retirement-terminal-test root root-fd snapshot nil)))
         (close (pg::physical-adoption-owner-lock offline))
         (setf (pg::physical-adoption-owner-active-p offline) nil)
         (dolist (mode '(:error :throw :interrupt))
           (dolist (point '(:after-retirement-old-final-fsync
                            :after-retirement-predecessor-directory-fsync
                            :after-retirement-temporary-create :after-retirement-write-chunk
                            :after-retirement-temporary-fsync :after-retirement-rename
                            :after-retirement-candidate-fsync :after-retirement-directory-fsync
                            :after-retirement-readback))
             (ok (eq :checked (check-retirement-terminal-test-cut root record point mode)))))))))
