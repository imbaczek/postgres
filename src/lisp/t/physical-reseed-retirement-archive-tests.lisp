;;;; physical-reseed-retirement-archive-tests.lisp -- Archive activation, recovery, and process crashes.

(in-package #:pg-physical-tests)

(deftest reseed-retirement-attempt-archive-publishes-progress-under-owned-pid
    (call-with-retirement-intent-test-owner
     (lambda (owner root root-fd snapshot)
       (let* ((before (getf snapshot :record))
              (reference (pg::physical-adoption-attempt-value-copy
                          (getf (getf before :retirement) :attempt-file)))
              (result
                (handler-case
                    (funcall (symbol-function 'pg::physical-reseed-follow-retirement-archive-attempt) owner)
                  (error (condition)
                    (format t "~%RETIREMENT-ARCHIVE-ATTEMPT-REFUSAL ~a~%" condition)
                    nil))))
         (ok result)
         (when result
           (ok (eq :retiring (getf (getf result :retirement) :phase)))
           (ok (= 2 (getf (getf result :retirement) :step)))
           (ok (equal reference (getf (getf result :retirement) :attempt-file)))
           (ng (probe-file (merge-pathnames "physical-reseed.attempt" root)))
           (let* ((workspace (getf (getf result :configuration) :workspace))
                  (saved (merge-pathnames "saved/physical-reseed.attempt" (getf workspace :directory))))
             (ok (= 1 (sb-posix:stat-nlink (sb-posix:lstat (namestring saved)))))))
         (ng (pg::retirement-startup-uncertain-p owner))
         (ng (pg::retirement-startup-busy-p owner))
         (ok (equal result (getf (pg::physical-reseed-follow-snapshot-at root-fd) :record)))
         (when result
           (pg::call-with-physical-reseed-follow-retirement-startup-observation
            owner
            (lambda (descriptors state verify)
              (declare (ignore descriptors))
              (ok (= 2 (getf state :prefix)))
              (ok (funcall verify)))))))
     (lambda (root root-fd snapshot)
       (prepare-retirement-attempt-archive-test root root-fd snapshot :source))))

(defun check-retirement-archive-recovery (step)
  (let ((archive (ecase step
                   (0 #'pg::physical-reseed-follow-retirement-archive-install)
                   (1 #'pg::physical-reseed-follow-retirement-archive-attempt)))
        (prepare (ecase step
                   (0 #'prepare-retirement-install-archive-test)
                   (1 #'prepare-retirement-attempt-archive-test)))
        (name (ecase step (0 "physical-reseed.install") (1 "physical-reseed.attempt"))))
    (dolist (geometry '(:alias :saved :temporary))
      (call-with-retirement-intent-test-owner
       (lambda (owner root root-fd snapshot)
         (let* ((link (symbol-function 'pg::port-linkat))
                (unlink (symbol-function 'pg::port-unlinkat))
                (fsync (symbol-function 'sb-posix:fsync))
                (links 0) (unlinks 0) (syncs 0) (points nil)
                (temporary (merge-pathnames "physical-reseed.follow.tmp" root))
                (install (when (= step 1)
                           (retirement-attempt-test-install-facts root-fd (getf snapshot :record))))
                (temporary-inode (when (probe-file temporary)
                                   (sb-posix:stat-ino (sb-posix:lstat (namestring temporary)))))
                (reference (pg::physical-adoption-attempt-value-copy
                            (getf (getf (getf snapshot :record) :retirement) :attempt-file))))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::port-linkat)
                        (lambda (&rest arguments) (incf links) (apply link arguments))
                        (symbol-function 'pg::port-unlinkat)
                        (lambda (&rest arguments) (incf unlinks) (apply unlink arguments))
                        (symbol-function 'sb-posix:fsync)
                        (lambda (fd) (incf syncs) (funcall fsync fd)))
                  (let* ((pg::*physical-reseed-follow-test-hook*
                           (lambda (event path) (declare (ignore path)) (push event points)))
                         (values
                           (handler-case
                               (multiple-value-list (funcall archive owner))
                             (error (condition)
                               (format t "~%RETIREMENT-ARCHIVE-RECOVERY-REFUSAL ~s ~a~%" geometry condition)
                               nil)))
                         (record (first values))
                         (actual (second values))
                         (ordered (reverse points)))
                    (ok record)
                    (when record
                      (ok (= (1+ step) (getf (getf record :retirement) :step)))
                      (ok (equal reference (getf (getf record :retirement) :attempt-file)))
                      (ok (equal actual (pg::physical-reseed-follow-snapshot-at root-fd)))
                      (when install (ok (equalp install (retirement-attempt-test-install-facts root-fd record))))
                      (ok (zerop links))
                      (ok (= (if (eq geometry :alias) 1 0) unlinks))
                      (ok (< (position :after-retirement-archive-saved-fsync ordered)
                             (position :before-retirement-old-final-fsync ordered)))
                      (when (eq geometry :alias)
                        (ok (< (position :after-retirement-archive-saved-fsync ordered)
                               (position :before-retirement-archive-unlink ordered))))
                      (when temporary-inode
                        (ok (= temporary-inode (second (getf actual :identity))))
                        (ng (member :after-retirement-temporary-create ordered))
                        (ng (member :after-retirement-write-chunk ordered)))
                      (ng (probe-file temporary))
                      (ng (probe-file (merge-pathnames name root)))
                      (ng (pg::retirement-startup-uncertain-p owner))
                      (setf links 0 unlinks 0 syncs 0 points nil)
                      (multiple-value-bind (retry retry-snapshot)
                          (funcall archive owner)
                        (ok (equal record retry))
                        (ok (equal actual retry-snapshot))
                        (when install (ok (equalp install (retirement-attempt-test-install-facts root-fd record)))))
                      (ok (zerop links))
                      (ok (zerop unlinks))
                      (ok (zerop syncs))
                      (ng (intersection points *retirement-archive-test-effect-points*)))))
             (setf (symbol-function 'pg::port-linkat) link
                   (symbol-function 'pg::port-unlinkat) unlink
                   (symbol-function 'sb-posix:fsync) fsync))))
       (lambda (root root-fd snapshot)
         (funcall prepare root root-fd snapshot geometry))))))

(deftest reseed-retirement-attempt-archive-recovers-alias-saved-and-complete-temporary
    (check-retirement-archive-recovery 1))

(defun retirement-attempt-test-install-facts (root-fd record)
  (let* ((workspace (getf (getf record :configuration) :workspace))
         (saved (pg::physical-backup-open-directory
                 (merge-pathnames "saved/" (getf workspace :directory))))
         (mount (pg::physical-adoption-install-mount-id nil :directory-fd root-fd)))
    (unwind-protect
         (list (pg::physical-reseed-install-old-observe saved "physical-reseed.install" mount)
               (lineage-test-bytes
                (merge-pathnames "physical-reseed.install" (pg::physical-image-fd-path saved))))
      (sb-posix:close saved))))

(deftest reseed-retirement-attempt-archive-completes-every-activation-geometry
    (dolist (kind '(:same-timeline :retained-timeline :before-fork :at-fork :later-writer))
      (call-with-retirement-intent-test-owner
       (lambda (owner root root-fd snapshot)
         (let* ((original (getf snapshot :record))
                (reference (pg::physical-adoption-attempt-value-copy
                            (getf (getf original :retirement) :attempt-file)))
                (install (retirement-attempt-test-install-facts root-fd original)))
           (multiple-value-bind (record actual)
               (pg::physical-reseed-follow-retirement-archive-attempt owner)
             (ok (eq :retiring (getf (getf record :retirement) :phase)))
             (ok (= 2 (getf (getf record :retirement) :step)))
             (ok (equal reference (getf (getf record :retirement) :attempt-file)))
             (ok (equal actual (pg::physical-reseed-follow-snapshot-at root-fd)))
             (ng (probe-file (merge-pathnames "physical-reseed.attempt" root)))
             (ng (probe-file (merge-pathnames "physical-reseed.install" root)))
             (let* ((workspace (getf (getf record :configuration) :workspace))
                    (saved (merge-pathnames "saved/physical-reseed.attempt" (getf workspace :directory)))
                    (stat (sb-posix:lstat (namestring saved))))
               (ok (= (second (getf reference :identity)) (sb-posix:stat-ino stat)))
               (ok (= 1 (sb-posix:stat-nlink stat))))
             (ok (equalp install (retirement-attempt-test-install-facts root-fd record)))
             (ng (pg::retirement-startup-uncertain-p owner))
             (ng (pg::retirement-startup-busy-p owner))
             (pg::call-with-physical-reseed-follow-retirement-startup-observation
              owner
              (lambda (descriptors state verify)
                (declare (ignore descriptors))
                (ok (= 2 (getf state :prefix)))
                (ok (funcall verify)))))))
       (lambda (root root-fd snapshot)
         (prepare-retirement-attempt-archive-test root root-fd snapshot :source))
       kind)))

(deftest reseed-retirement-attempt-archive-refuses-a-terminal-temporary-on-completed-retry
    (ok
     (eq :checked
         (catch 'retirement-attempt-retry-checked
           (call-with-retirement-intent-test-owner
            (lambda (owner root root-fd snapshot)
              (let* ((record (getf snapshot :record))
                     (terminal (pg::physical-reseed-follow-retirement-next-record
                                record (getf (getf record :retirement) :attempt-file)))
                     (temporary (merge-pathnames "physical-reseed.follow.tmp" root))
                     (bytes (pg::physical-reseed-follow-image terminal))
                     (points nil))
                (let ((row (nth-value 1 (pg::physical-reseed-follow-entry
                                         root-fd "physical-reseed.follow.tmp" t)))
                      (pg::*physical-reseed-follow-test-hook*
                        (lambda (point path) (declare (ignore path)) (push point points))))
                  (ok (handler-case
                          (progn (pg::physical-reseed-follow-retirement-archive-attempt owner) nil)
                        (error (condition)
                          (format t "~%RETIREMENT-ATTEMPT-TERMINAL-RETRY-REFUSAL ~a~%" condition)
                          (search "attempt archive retry requires stable Retiring2" (princ-to-string condition)))))
                  (ng (intersection points *retirement-archive-test-effect-points*))
                  (ok (equal row (nth-value 1 (pg::physical-reseed-follow-entry
                                               root-fd "physical-reseed.follow.tmp" t))))
                  (ok (equalp bytes (lineage-test-bytes temporary)))
                  (ok (equal snapshot (pg::physical-reseed-follow-snapshot-at root-fd)))
                  (ng (pg::retirement-startup-uncertain-p owner))
                  (ng (pg::retirement-startup-busy-p owner)))
                (throw 'retirement-attempt-retry-checked :checked)))
            (lambda (root root-fd snapshot)
              (let* ((before (prepare-retirement-attempt-archive-test root root-fd snapshot :saved))
                     (record (pg::physical-reseed-follow-retirement-next-record
                              before (getf (getf before :retirement) :attempt-file))))
                (reseed-retirement-layout-write root record)
                (reseed-follow-owner-test-write
                 (merge-pathnames "physical-reseed.follow.tmp" root)
                 (pg::physical-reseed-follow-image
                  (pg::physical-reseed-follow-retirement-next-record
                   record (getf (getf record :retirement) :attempt-file)))))))))))

(deftest reseed-retirement-attempt-archive-preserves-invalid-temporaries-before-ownership
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (offline root workspace root-fd initial check)
       (declare (ignore workspace check))
       (close (pg::physical-adoption-owner-lock offline))
       (setf (pg::physical-adoption-owner-active-p offline) nil)
       (let* ((record (prepare-retirement-attempt-archive-test root root-fd initial :saved))
              (candidate (pg::physical-reseed-follow-retirement-next-record
                          record (getf (getf record :retirement) :attempt-file)))
              (terminal (pg::physical-reseed-follow-retirement-next-record
                         candidate (getf (getf candidate :retirement) :attempt-file)))
              (image (pg::physical-reseed-follow-image candidate))
              (temporary (merge-pathnames "physical-reseed.follow.tmp" root))
              (snapshot (pg::physical-reseed-follow-snapshot-at root-fd))
              (install (retirement-attempt-test-install-facts root-fd record))
              (entered nil))
         (call-with-retirement-intent-published-owner
          root (lambda (&rest arguments) (declare (ignore arguments)) (setf entered t)))
         (ok entered)
         (dolist (bytes (list (make-array 0 :element-type '(unsigned-byte 8))
                              (subseq image 0 (floor (length image) 2))
                              (pg::physical-reseed-follow-image terminal)))
           (reseed-follow-owner-test-write temporary bytes)
           (let ((row (nth-value 1 (pg::physical-reseed-follow-entry
                                    root-fd "physical-reseed.follow.tmp" t)))
                 (entered nil) (points nil) (phases nil)
                 (pid-before (pg::physical-reseed-read-pid root)))
             (let ((pg::*physical-reseed-follow-test-hook*
                     (lambda (point path) (declare (ignore path)) (push point points))))
               (ok (handler-case
                       (progn
                         (call-with-retirement-intent-published-owner
                          root (lambda (&rest arguments) (declare (ignore arguments)) (setf entered t))
                          (lambda (stage phase) (push (list stage phase) phases)))
                         nil)
                     (error (condition)
                       (format t "~%RETIREMENT-ATTEMPT-INVALID-TEMPORARY-REFUSAL ~a~%" condition)
                       t))))
             (ng entered)
             (ok (equal '((:enter :before-pid)) (reverse phases)))
             (ng (intersection points *retirement-archive-test-effect-points*))
             (ok (equal row (nth-value 1 (pg::physical-reseed-follow-entry
                                          root-fd "physical-reseed.follow.tmp" t))))
             (ok (equalp bytes (lineage-test-bytes temporary)))
             (ok (equal snapshot (pg::physical-reseed-follow-snapshot-at root-fd)))
             (ok (equalp pid-before (pg::physical-reseed-read-pid root)))
             (ok (equalp install (retirement-attempt-test-install-facts root-fd record))))
           (delete-file temporary))))))

(deftest reseed-retirement-attempt-archive-preserves-changed-attempts-before-ownership
    (dolist (kind '(:same-bytes :replacement :bytes))
      (call-with-reseed-retirement-observation-fixture
       :same-timeline
       (lambda (offline root workspace root-fd initial check)
         (declare (ignore workspace check))
         (close (pg::physical-adoption-owner-lock offline))
         (setf (pg::physical-adoption-owner-active-p offline) nil)
         (let* ((record (prepare-retirement-attempt-archive-test root root-fd initial :source))
                (path (merge-pathnames "physical-reseed.attempt" root))
                (bytes (lineage-test-bytes path))
                (snapshot (pg::physical-reseed-follow-snapshot-at root-fd))
                (install (retirement-attempt-test-install-facts root-fd record))
                (mount (pg::physical-adoption-install-mount-id nil :directory-fd root-fd))
                (entered nil))
           (call-with-retirement-intent-published-owner
            root (lambda (&rest arguments) (declare (ignore arguments)) (setf entered t)))
           (ok entered)
           (ecase kind
             (:same-bytes (check-retirement-test-same-byte-write root-fd "physical-reseed.attempt"))
             (:replacement
              (let ((replacement (merge-pathnames ".replacement-attempt" root)))
                (reseed-follow-owner-test-write replacement bytes)
                (sb-posix:rename (namestring replacement) (namestring path))))
             (:bytes
              (let ((changed (copy-seq bytes)))
                (setf (aref changed 0) (logxor 1 (aref changed 0)))
                (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                             :if-exists :overwrite :if-does-not-exist :error)
                  (write-sequence changed stream)))))
           (let ((row (pg::physical-reseed-install-old-observe root-fd "physical-reseed.attempt" mount))
                 (changed (lineage-test-bytes path))
                 (pid-before (pg::physical-reseed-read-pid root))
                 (entered nil) (points nil) (phases nil))
             (let ((pg::*physical-reseed-follow-test-hook*
                     (lambda (point path) (declare (ignore path)) (push point points))))
               (ok (handler-case
                       (progn
                         (call-with-retirement-intent-published-owner
                          root (lambda (&rest arguments) (declare (ignore arguments)) (setf entered t))
                          (lambda (stage phase) (push (list stage phase) phases)))
                         nil)
                     (error (condition)
                       (format t "~%RETIREMENT-ATTEMPT-CHANGED-INPUT-REFUSAL ~s ~a~%" kind condition)
                       t))))
             (ng entered)
             (ok (equal '((:enter :before-pid)) (reverse phases)))
             (ng (intersection points *retirement-archive-test-effect-points*))
             (ok (equal row (pg::physical-reseed-install-old-observe root-fd "physical-reseed.attempt" mount)))
             (ok (equalp changed (lineage-test-bytes path)))
             (ok (equal snapshot (pg::physical-reseed-follow-snapshot-at root-fd)))
             (ok (equalp pid-before (pg::physical-reseed-read-pid root)))
             (ok (equalp install (retirement-attempt-test-install-facts root-fd record)))
             (ng (probe-file (merge-pathnames "physical-reseed.follow.tmp" root)))))))))

(deftest reseed-retirement-attempt-archive-rejects-late-mutation-of-the-saved-install
    (dolist (point '(:after-retirement-archive-link :after-retirement-rename))
      (ok
       (eq :checked
           (catch 'retirement-attempt-install-mutation-checked
             (call-with-retirement-intent-test-owner
              (lambda (owner root root-fd snapshot)
                (let* ((record (getf snapshot :record))
                       (workspace (getf (getf record :configuration) :workspace))
                       (saved (pg::physical-backup-open-directory
                               (merge-pathnames "saved/" (getf workspace :directory))))
                       (changed nil))
                  (unwind-protect
                       (let ((pg::*physical-reseed-follow-test-hook*
                               (lambda (event path)
                                 (declare (ignore path))
                                 (when (and (eq event point) (null changed))
                                   (check-retirement-test-ctime-change saved "physical-reseed.install")
                                   (setf changed (retirement-attempt-test-install-facts root-fd record))))))
                         (ok (handler-case
                                 (progn (pg::physical-reseed-follow-retirement-archive-attempt owner) nil)
                               (error (condition)
                                 (format t "~%RETIREMENT-ATTEMPT-OTHER-JOURNAL-REFUSAL ~a~%" condition)
                                 (or (search "install" (princ-to-string condition))
                                     (search "frozen" (princ-to-string condition))))))
                         (ok changed)
                         (ok (equalp changed (retirement-attempt-test-install-facts root-fd record)))
                         (ok (pg::retirement-startup-uncertain-p owner))
                         (ng (pg::retirement-startup-busy-p owner))
                         (let ((expected (if (eq point :after-retirement-rename)
                                             (pg::physical-reseed-follow-retirement-next-record
                                              record (getf (getf record :retirement) :attempt-file))
                                             record)))
                           (ok (equal expected (getf (pg::physical-reseed-follow-snapshot-at root-fd) :record))))
                         (ng (probe-file (merge-pathnames "physical-reseed.follow.tmp" root)))
                         (ok (handler-case
                                 (progn (pg::physical-reseed-follow-retirement-archive-attempt owner) nil)
                               (error (condition) (search "busy or uncertain" (princ-to-string condition)))))
                         (throw 'retirement-attempt-install-mutation-checked :checked))
                    (sb-posix:close saved))))
              (lambda (root root-fd snapshot)
                (prepare-retirement-attempt-archive-test root root-fd snapshot :source))))))))

(deftest reseed-retirement-install-archive-recovers-alias-saved-and-complete-temporary
    (check-retirement-archive-recovery 0))

(deftest reseed-retirement-install-archive-completes-every-activation-geometry
    (dolist (kind '(:same-timeline :retained-timeline :before-fork :at-fork :later-writer))
      (call-with-retirement-intent-test-owner
       (lambda (owner root root-fd snapshot)
         (let* ((original (getf snapshot :record))
                (reference (pg::physical-adoption-attempt-value-copy
                            (getf (getf original :retirement) :attempt-file))))
           (multiple-value-bind (record actual)
               (pg::physical-reseed-follow-retirement-archive-install owner)
             (ok (= 1 (getf (getf record :retirement) :step)))
             (ok (equal reference (getf (getf record :retirement) :attempt-file)))
             (ok (equal actual (pg::physical-reseed-follow-snapshot-at root-fd)))
             (ng (probe-file (merge-pathnames "physical-reseed.install" root)))
             (let* ((workspace (getf (getf record :configuration) :workspace))
                    (saved (merge-pathnames "saved/physical-reseed.install" (getf workspace :directory)))
                    (stat (sb-posix:lstat (namestring saved))))
               (ok (= (second (getf (getf original :install) :identity)) (sb-posix:stat-ino stat)))
               (ok (= 1 (sb-posix:stat-nlink stat))))
             (ng (pg::retirement-startup-uncertain-p owner))
             (ng (pg::retirement-startup-busy-p owner))
             (pg::call-with-physical-reseed-follow-retirement-startup-observation
              owner
              (lambda (descriptors state verify)
                (declare (ignore descriptors))
                (ok (= 1 (getf state :prefix)))
                (ok (funcall verify)))))))
       (lambda (root root-fd snapshot)
         (prepare-retirement-install-archive-test root root-fd snapshot :source))
       kind)))

(defun retirement-archive-test-reset (root record &optional (name "physical-reseed.install"))
  (let* ((workspace (getf (getf record :configuration) :workspace))
         (source (merge-pathnames name root))
         (saved (merge-pathnames (concatenate 'string "saved/" name) (getf workspace :directory))))
    (unless (probe-file source)
      (sb-posix:link (namestring saved) (namestring source)))
    (when (probe-file saved) (delete-file saved))
    (retirement-intent-test-reset root record)))

(defun retirement-archive-test-invariants
    (root workspace auxiliaries &optional (name "physical-reseed.install"))
  (let ((root-names (list "physical-reseed.follow" "physical-reseed.follow.tmp" "postmaster.pid" name))
        (saved-name (concatenate 'string "saved/" name)))
    (loop for directory in (append (list root workspace) auxiliaries)
          collect
          (let ((facts (reseed-mapped-test-tree-facts directory)))
            (loop for entry in facts
                  for file = (second entry)
                  for leaf = (first file)
                  for root-p = (equal directory root)
                  for workspace-p = (equal directory workspace)
                  for excluded = (cond (root-p root-names)
                                       (workspace-p (list saved-name)))
                  unless (and (eq :file (first entry)) (member leaf excluded :test #'equal))
                    collect
                    (progn
                      (when (and (eq :directory (first entry))
                                 (or (and root-p (eq entry (first facts)))
                                     (and workspace-p (equal leaf "saved/"))))
                        (setf (second entry) (subseq file 0 7)
                              (third entry)
                              (remove-if (lambda (leaf)
                                           (member leaf (if root-p root-names (list name)) :test #'equal))
                                         (third entry))))
                      (when (and root-p (eq :file (first entry)) (equal leaf ".pg_lisp.lock"))
                        (setf (second entry) (butlast (second entry))))
                      entry))))))

(defun check-retirement-archive-test-location (root-fd record geometry original-row bytes &optional (name "physical-reseed.install"))
  (let* ((workspace (getf (getf record :configuration) :workspace))
         (saved (pg::physical-backup-open-directory
                 (merge-pathnames "saved/" (getf workspace :directory))))
         (mount (pg::physical-adoption-install-mount-id nil :directory-fd root-fd)))
    (unwind-protect
         (loop for role in '(:root :saved)
               for fd in (list root-fd saved)
               for expected = (or (eq geometry :alias) (eq role (if (eq geometry :source) :root :saved)))
               for path = (merge-pathnames name (pg::physical-image-fd-path fd))
               for present = (not (null (pg::physical-adoption-path-present-p path)))
               do (ok (eql expected present))
                  (when present
                    (let ((row (pg::physical-reseed-install-old-observe fd name mount)))
                      (ok (= (if (eq geometry :alias) 2 1) (fifth row)))
                      (ok (equal (subseq original-row 0 4) (subseq row 0 4)))
                      (ok (equal (subseq original-row 5 8) (subseq row 5 8)))
                      (ok (equalp bytes (lineage-test-bytes path))))))
      (sb-posix:close saved))))

(defun check-retirement-archive-native-cuts (points &optional (step 0))
  (call-with-reseed-retirement-observation-fixture
   :same-timeline
   (lambda (offline root workspace root-fd initial check)
     (declare (ignore check))
     (close (pg::physical-adoption-owner-lock offline))
     (setf (pg::physical-adoption-owner-active-p offline) nil)
     (let* ((name (ecase step (0 "physical-reseed.install") (1 "physical-reseed.attempt")))
            (operation (if (zerop step) :archive :attempt))
            (archive (if (zerop step)
                         #'pg::physical-reseed-follow-retirement-archive-install
                         #'pg::physical-reseed-follow-retirement-archive-attempt))
            (plan (getf (pg::physical-reseed-install-read-at root-fd "physical-reseed.install") :plan))
            (record (funcall (if (zerop step) #'prepare-retirement-install-archive-test
                                 #'prepare-retirement-attempt-archive-test)
                             root root-fd initial :source))
            (candidate (pg::physical-reseed-follow-retirement-next-record
                        record (getf (getf record :retirement) :attempt-file)))
            (auxiliaries (mapcar (lambda (key) (pathname (getf (getf plan key) :directory)))
                                 '(:incoming :quarantine)))
            (original-row (pg::physical-reseed-install-old-observe
                           root-fd name
                           (pg::physical-adoption-install-mount-id nil :directory-fd root-fd)))
            (original-bytes (lineage-test-bytes (merge-pathnames name root)))
            (baseline (retirement-archive-test-invariants root workspace auxiliaries name)))
       (with-physical-store-directory (driver)
         (let ((cache (merge-pathnames "cache/" driver)))
           (dolist (point points)
             (retirement-archive-test-reset root record name)
             (ok (reseed-activation-layout-facts-equal-p
                  baseline (retirement-archive-test-invariants root workspace auxiliaries name)))
             (let* ((marker (merge-pathnames (format nil "~(~a~).marker" point) driver))
                    (pid (run-retirement-intent-test-crash-child
                          root point cache marker :operation operation :timeout 600))
                    (stale (pg::physical-reseed-read-pid root))
                    (temporary (merge-pathnames "physical-reseed.follow.tmp" root))
                    (partial (member point '(:after-retirement-temporary-create :after-retirement-write-chunk)))
                    (renamed (member point '(:after-retirement-rename :after-retirement-candidate-fsync
                                             :after-retirement-directory-fsync :after-retirement-readback))))
               (ok (= pid (getf stale :pid)))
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
               (ok (reseed-activation-layout-facts-equal-p
                    baseline (retirement-archive-test-invariants root workspace auxiliaries name)))
               (if partial
                   (let ((entered nil) (bytes (lineage-test-bytes temporary))
                                       (temporary-row (nth-value 1 (pg::physical-reseed-follow-entry
                                                                    root-fd "physical-reseed.follow.tmp" t))))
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
                     (ng entered)
                     (let ((after (pg::physical-reseed-read-pid root)))
                       (ok (= (getf stale :pid) (getf after :pid)))
                       (ok (equal (getf stale :identity) (getf after :identity)))
                       (ok (equalp (getf stale :bytes) (getf after :bytes))))
                     (ok (equalp bytes (lineage-test-bytes temporary)))
                     (ok (equal temporary-row
                                (nth-value 1 (pg::physical-reseed-follow-entry
                                              root-fd "physical-reseed.follow.tmp" t))))
                     (ok (equal record (getf (pg::physical-reseed-follow-snapshot-at root-fd) :record))))
                   (call-with-retirement-intent-published-owner
                    root
                    (lambda (owner directory fd snapshot)
                      (declare (ignore directory))
                      (when renamed (ok (equal candidate (getf snapshot :record))))
                      (multiple-value-bind (published actual)
                          (funcall archive owner)
                        (ok (equal candidate published))
                        (ok (equal actual (pg::physical-reseed-follow-snapshot-at fd))))
                      (ng (probe-file temporary))
                      (ng (probe-file (merge-pathnames name root)))
                      (ok (pg::postmaster-pid-owned-p)))))
               (check-retirement-archive-test-location root-fd record :saved original-row original-bytes name)
               (ok (reseed-activation-layout-facts-equal-p
                    baseline (retirement-archive-test-invariants root workspace auxiliaries name)))))
           (retirement-archive-test-reset root record name)))))))

(deftest reseed-retirement-attempt-archive-survives-native-process-crashes
    (check-retirement-archive-native-cuts
     '(:after-retirement-archive-link
       :after-retirement-archive-saved-fsync
       :after-retirement-archive-unlink
       :after-retirement-archive-root-fsync
       :after-retirement-temporary-create
       :after-retirement-write-chunk
       :after-retirement-temporary-fsync
       :after-retirement-rename
       :after-retirement-readback)
     1))

(deftest reseed-retirement-install-archive-survives-native-process-crashes
    (check-retirement-archive-native-cuts '(:after-retirement-archive-old-final-fsync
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
                                            :after-retirement-readback)))

(deftest reseed-retirement-install-archive-preserves-partial-temporary-metadata-before-pid
    (check-retirement-archive-native-cuts
     '(:after-retirement-temporary-create :after-retirement-write-chunk)))
