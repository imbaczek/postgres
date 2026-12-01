;;;; physical-reseed-follow-retirement-intent-tests.lisp -- Retirement intent layout and proof validation tests.

(in-package #:pg-physical-tests)

(cl-spec:defproperty reseed-retirement-intent-layout-preserves-nonjournal-facts
    ((offset (range integer 10 1000)) (delta (range integer 1 1000)))
  (:about pg::physical-reseed-follow-retirement-intent-layout)
  (:trials (:normal 100))
  (multiple-value-bind (before-fds before) (reseed-startup-projection-fixture offset)
    (multiple-value-bind (after-fds after) (reseed-startup-projection-fixture (+ offset delta))
      (let* ((layout (getf after :layout))
             (root (cdr (assoc :root (getf layout :directories)))))
        (incf (seventh root) delta)
        (incf (eighth root) delta)
        (incf (ninth root) delta)
        (push "physical-reseed.follow.tmp" (getf (getf layout :names) :root))
        (let ((expected (funcall (symbol-function 'pg::physical-reseed-follow-retirement-intent-layout)
                                 before-fds (getf before :layout))))
          (and
           (equal expected
                  (funcall (symbol-function 'pg::physical-reseed-follow-retirement-intent-layout)
                           after-fds layout))
           (progn
             (push "foreign" (getf (getf layout :names) :root))
             (not (equal expected
                         (funcall (symbol-function 'pg::physical-reseed-follow-retirement-intent-layout)
                                  after-fds layout))))))))))

(deftest generated-reseed-retirement-intent-layout-contract
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'reseed-retirement-intent-layout-preserves-nonjournal-facts
                                       :seed 150 :profile :normal))))
      (ok (eq :passed (getf data :status)))))

(deftest reseed-retirement-intent-layout-preserves-case-roles-and-copies
    (multiple-value-bind (descriptors state) (reseed-startup-projection-fixture 20)
      (let* ((layout (getf state :layout))
             (expected (funcall (symbol-function 'pg::physical-reseed-follow-retirement-intent-layout)
                                descriptors layout)))
        (dolist (entry '((:root "Physical-reseed.follow.tmp")
                         (:saved "physical-reseed.follow.tmp")))
          (let ((copy (pg::physical-adoption-attempt-value-copy layout)))
            (push (second entry) (getf (getf copy :names) (first entry)))
            (ok (not (equal expected
                            (funcall (symbol-function 'pg::physical-reseed-follow-retirement-intent-layout)
                                     descriptors copy))))))
        (let ((copy (funcall (symbol-function 'pg::physical-reseed-follow-retirement-intent-layout)
                             descriptors layout)))
          (setf (char (first (getf (getf copy :names) :root)) 0) #\X)
          (ok (equal expected
                     (funcall (symbol-function 'pg::physical-reseed-follow-retirement-intent-layout)
                              descriptors layout)))))))

(deftest reseed-retirement-intent-proof-preserves-state-during-a-partial-temporary
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (owner root workspace root-fd snapshot check)
       (declare (ignore owner workspace))
       (let ((stream nil) (fixed nil) (before nil)
                          (path (merge-pathnames "physical-reseed.follow.tmp" root))
                          (bytes (sb-ext:string-to-octets "partial" :external-format :utf-8)))
         (unwind-protect
              (pg::call-with-physical-reseed-follow-retirement-resources
               root-fd (getf snapshot :record) check
               (lambda (descriptors store base binding verify)
                 (declare (ignore base binding))
                 (flet ((extra (fd)
                          (funcall verify)
                          (append
                           (pg::physical-reseed-follow-retirement-final-extra-at fd snapshot)
                           (when stream
                             (pg::physical-reseed-follow-store-fd-check
                              fd (sb-sys:fd-stream-fd stream) "physical-reseed.follow.tmp" fixed)
                             (list (cons "physical-reseed.follow.tmp"
                                         (nth-value 1 (pg::physical-reseed-follow-entry
                                                       fd "physical-reseed.follow.tmp" t))))))))
                   (setf before
                         (pg::physical-reseed-follow-retirement-intent-proof-at
                          descriptors store (getf snapshot :record) verify #'extra))
                   (sb-sys:without-interrupts
                     (setf stream (open path :direction :io :element-type '(unsigned-byte 8)
                                             :if-exists :error :if-does-not-exist :create)))
                   (sb-posix:fchmod (sb-sys:fd-stream-fd stream) #o600)
                   (setf fixed (subseq (pg::physical-reseed-follow-file-identity
                                        (sb-posix:fstat (sb-sys:fd-stream-fd stream)) t) 0 5))
                   (ok (equal before
                              (pg::physical-reseed-follow-retirement-intent-proof-at
                               descriptors store (getf snapshot :record) verify #'extra)))
                   (write-sequence bytes stream)
                   (finish-output stream)
                   (ok (equal before
                              (pg::physical-reseed-follow-retirement-intent-proof-at
                               descriptors store (getf snapshot :record) verify #'extra)))
                   (ok (funcall verify)))))
           (when stream (close stream)))
         (ok (equalp bytes (lineage-test-bytes path)))
         (ok (equal snapshot (pg::physical-reseed-follow-snapshot-at root-fd)))))))

(deftest reseed-retirement-intent-proof-checks-parent-before-descriptor-use
    (ok (eq :refused
            (catch 'retirement-intent-parent-refused
              (pg::physical-reseed-follow-retirement-intent-proof-at
               nil nil nil
               (lambda () (throw 'retirement-intent-parent-refused :refused))
               (lambda (root)
                 (declare (ignore root))
                 (error "extra reader must stay unreachable")))))))

(deftest reseed-retirement-prefix-proof-checks-parent-before-descriptor-use
    (ok (eq :refused
            (catch 'retirement-prefix-parent-refused
              (pg::physical-reseed-follow-retirement-prefix-proof-at
               nil nil nil 1
               (lambda () (throw 'retirement-prefix-parent-refused :refused))
               (lambda (root)
                 (declare (ignore root))
                 (error "extra reader must stay unreachable")))))))

(defun check-retirement-prefix-test-proof (root workspace root-fd record snapshot prefix check &optional alias)
  (pg::call-with-physical-reseed-follow-retirement-resources
   root-fd record check
   (lambda (descriptors store base binding verify)
     (declare (ignore base binding))
     (let ((before (mapcar #'reseed-mapped-test-tree-facts (list root workspace))))
       (flet ((extra (fd) (pg::physical-reseed-follow-retirement-extra-at fd snapshot)))
         (let* ((observed
                  (pg::physical-reseed-follow-retirement-layout-state descriptors snapshot verify))
                (proof
                  (pg::physical-reseed-follow-retirement-prefix-proof-at
                   descriptors store record prefix verify #'extra alias)))
           (ok (= prefix (getf proof :prefix)))
           (ok (equal (getf proof :layout)
                      (pg::physical-reseed-follow-retirement-intent-layout
                       descriptors (getf observed :layout))))
           (ok (equal (getf proof :install) (getf observed :install)))
           (ok (equal (getf proof :attempt) (getf observed :attempt)))
           (ok (equal (getf proof :receive) (pg::physical-store-control-tuple store)))
           (if (and (zerop prefix) (not alias))
               (ok (equal proof
                          (pg::physical-reseed-follow-retirement-intent-proof-at
                           descriptors store record verify #'extra)))
               (ok (handler-case
                       (progn
                         (pg::physical-reseed-follow-retirement-intent-proof-at
                          descriptors store record verify #'extra)
                         nil)
                     (error () t))))
           (ok (funcall verify))
           (ok (reseed-activation-layout-facts-equal-p
                before (mapcar #'reseed-mapped-test-tree-facts (list root workspace))))
           proof))))))

(deftest reseed-retirement-prefix-proof-binds-each-observed-archive-position
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (owner root workspace root-fd snapshot check)
       (declare (ignore owner))
       (let* ((record (pg::physical-reseed-follow-copy (getf snapshot :record)))
              (attempt (pg::physical-reseed-follow-retirement-attempt-at root-fd root-fd record 0))
              (reference (list :identity (getf attempt :identity) :digest (getf attempt :digest)))
              (saved (pg::physical-backup-open-directory (merge-pathnames "saved/" workspace))))
         (unwind-protect
              (progn
                (check-retirement-prefix-test-proof root workspace root-fd record snapshot 0 check)
                (loop for prefix from 1 to 2
                      for name in '("physical-reseed.install" "physical-reseed.attempt")
                      do
                         (setf (getf record :retirement)
                               (list :phase :retiring :step (1- prefix) :attempt-file reference))
                         (reseed-retirement-layout-write root record)
                         (pg::call-with-physical-reseed-follow-retirement-journal
                          root-fd "physical-reseed.follow" (pg::physical-reseed-follow-snapshot-at root-fd)
                          (lambda (stream held)
                            (let ((bytes
                                    (nth-value 1
                                               (pg::physical-reseed-follow-retirement-journal-state-at
                                                root-fd stream "physical-reseed.follow")))
                                  (before
                                    (check-retirement-prefix-test-proof
                                     root workspace root-fd record held (1- prefix) check)))
                              (unless (zerop (pg::physical-adoption-renameat2
                                              root-fd name saved name pg::+physical-adoption-rename-noreplace+))
                                (error "retirement prefix proof fixture move failed"))
                              (multiple-value-bind (actual actual-bytes)
                                  (pg::physical-reseed-follow-retirement-journal-state-at
                                   root-fd stream "physical-reseed.follow")
                                (ok (equal held actual))
                                (ok (equalp bytes actual-bytes)))
                              (let ((after (check-retirement-prefix-test-proof
                                            root workspace root-fd record held prefix check)))
                                (ok (pg::physical-reseed-follow-retirement-check-move-proof
                                     before after (1- prefix)))
                                (ok (pg::physical-reseed-follow-retirement-check-move-proof
                                     after
                                     (check-retirement-prefix-test-proof
                                      root workspace root-fd record held prefix check)
                                     (1- prefix))))))
                          check)
                         (setf (getf (getf record :retirement) :step) prefix)
                         (reseed-retirement-layout-write root record)
                         (check-retirement-prefix-test-proof
                          root workspace root-fd record
                          (pg::physical-reseed-follow-snapshot-at root-fd) prefix check)))
           (sb-posix:close saved))))))

(defun retirement-move-proof-test-pair (step delta)
  (multiple-value-bind (descriptors state) (reseed-startup-projection-fixture 20)
    (let* ((name (if (zerop step) "physical-reseed.install" "physical-reseed.attempt"))
           (key (if (zerop step) :install :attempt))
           (before
             (list :prefix step
                   :layout (pg::physical-reseed-follow-retirement-intent-layout descriptors (getf state :layout))
                   :install (list :identity (list 1 2 #o100600 1 1000 40 50 60)
                                  :row (list "physical-reseed.install" 1 2 #o100600 1 1000 40 50 60)
                                  :digest 12)
                   :attempt (list :identity (list 1 3 #o100600 1 1000 41 51 61)
                                  :row (list "physical-reseed.attempt" 1 3 #o100600 1 1000 41 51 61)
                                  :digest 13)
                   :receive (list 1 2 3))))
      (push name (getf (getf (getf before :layout) :names) :root))
      (let* ((after (pg::physical-adoption-attempt-value-copy before))
             (layout (getf after :layout))
             (names (getf layout :names))
             (file (getf after key)))
        (setf (getf after :prefix) (1+ step)
              (getf names :root) (remove name (getf names :root) :test #'equal))
        (push name (getf names :saved))
        (dolist (role '(:root :saved))
          (let ((row (cdr (assoc role (getf layout :directories)))))
            (when (eq role :saved)
              (incf (seventh row) delta)
              (incf (eighth row) delta)
              (incf (ninth row) delta))))
        (incf (car (last (getf file :identity))) delta)
        (incf (car (last (getf file :row))) delta)
        (values before after)))))

(cl-spec:defproperty reseed-retirement-move-proof-preserves-every-unmoved-fact
    ((second-move boolean) (delta (range integer 1 1000)))
  (:about pg::physical-reseed-follow-retirement-check-move-proof)
  (:trials (:normal 100))
  (let ((step (if second-move 1 0)))
    (multiple-value-bind (before after) (retirement-move-proof-test-pair step delta)
      (let ((saved-before (pg::physical-adoption-attempt-value-copy before))
            (saved-after (pg::physical-adoption-attempt-value-copy after)))
        (and (funcall (symbol-function 'pg::physical-reseed-follow-retirement-check-move-proof)
                      before after step)
             (equal saved-before before)
             (equal saved-after after)
             (progn
               (push "foreign" (getf (getf (getf after :layout) :names) :saved))
               (handler-case
                   (progn
                     (funcall (symbol-function 'pg::physical-reseed-follow-retirement-check-move-proof)
                              before after step)
                     nil)
                 (error () t))))))))

(deftest generated-reseed-retirement-move-proof-contract
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'reseed-retirement-move-proof-preserves-every-unmoved-fact
                                       :seed 152 :profile :normal))))
      (ok (eq :passed (getf data :status)))))

(defun retirement-archive-test-proofs (step delta)
  (multiple-value-bind (source ignored) (retirement-move-proof-test-pair step delta)
    (declare (ignore ignored))
    (let* ((key (if (zerop step) :install :attempt))
           (name (if (zerop step) "physical-reseed.install" "physical-reseed.attempt"))
           (alias (pg::physical-adoption-attempt-value-copy source))
           (file (getf alias key))
           (row (getf file :row)))
      (when (= step 1)
        (setf (getf (getf source :attempt) :identity)
              (pg::physical-reseed-follow-retirement-attempt-row-identity
               (getf (getf source :attempt) :row))
              (getf file :identity) (copy-list (getf (getf source :attempt) :identity))))
      (setf (getf alias :location) :alias
            (getf file :location) :alias
            (fifth row) 2
            (nth (if (zerop step) 3 4) (getf file :identity)) 2)
      (incf (car (last row)) delta)
      (incf (car (last (getf file :identity))) delta)
      (setf (getf file :alias-row) (copy-list row)
            (getf alias key) file)
      (push name (getf (getf (getf alias :layout) :names) :saved))
      (let ((saved-directory (cdr (assoc :saved (getf (getf alias :layout) :directories)))))
        (incf (seventh saved-directory) delta)
        (incf (eighth saved-directory) delta)
        (incf (ninth saved-directory) delta))
      (let* ((saved (pg::physical-adoption-attempt-value-copy alias))
             (saved-file (getf saved key))
             (names (getf (getf saved :layout) :names)))
        (remf saved :location)
        (remf saved-file :location)
        (remf saved-file :alias-row)
        (setf (getf saved :prefix) (1+ step)
              (getf names :root) (remove name (getf names :root) :test #'equal)
              (fifth (getf saved-file :row)) 1
              (nth (if (zerop step) 3 4) (getf saved-file :identity)) 1
              (getf saved key) saved-file)
        (incf (car (last (getf saved-file :row))) delta)
        (incf (car (last (getf saved-file :identity))) delta)
        (values source alias saved)))))

(cl-spec:defproperty reseed-retirement-archive-bridges-preserve-unmoved-facts
    ((second-move boolean) (delta (range integer 1 1000)))
  (:about pg::physical-reseed-follow-retirement-check-archive-bridge)
  (:trials (:normal 100))
  (let ((step (if second-move 1 0)))
    (multiple-value-bind (source alias saved) (retirement-archive-test-proofs step delta)
      (let ((original (pg::physical-adoption-attempt-value-copy (list source alias saved))))
        (and (funcall (symbol-function 'pg::physical-reseed-follow-retirement-check-archive-bridge)
                      source alias step :link)
             (funcall (symbol-function 'pg::physical-reseed-follow-retirement-check-archive-bridge)
                      alias saved step :unlink)
             (equal original (list source alias saved))
             (progn
               (incf (getf (getf saved (if (zerop step) :attempt :install)) :digest))
               (handler-case
                   (progn
                     (funcall (symbol-function 'pg::physical-reseed-follow-retirement-check-archive-bridge)
                              alias saved step :unlink)
                     nil)
                 (error () t))))))))

(deftest generated-reseed-retirement-archive-bridge-contract
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'reseed-retirement-archive-bridges-preserve-unmoved-facts
                                       :seed 158 :profile :normal))))
      (ok (eq :passed (getf data :status)))))

(deftest reseed-retirement-archive-bridge-rejects-nonowned-changes
    (dolist (step '(0 1))
      (dolist (operation '(:link :unlink))
        (dolist (change '(:uid :mtime :other-journal :inventory :root-uid :prefix :link-count :extra-field :saved-time))
          (unless (and (eq change :saved-time) (eq operation :link))
            (multiple-value-bind (source alias saved) (retirement-archive-test-proofs step 10)
              (let* ((before (if (eq operation :link) source alias))
                     (after (if (eq operation :link) alias saved))
                     (key (if (zerop step) :install :attempt))
                     (file (getf after key))
                     (layout (getf after :layout)))
                (ecase change
                  (:uid (incf (nth (if (zerop step) 4 3) (getf file :identity))))
                  (:mtime
                   (incf (eighth (getf file :row)))
                   (when (getf file :alias-row)
                     (setf (getf file :alias-row) (copy-list (getf file :row)))))
                  (:other-journal (incf (getf (getf after (if (zerop step) :attempt :install)) :digest)))
                  (:inventory (push "foreign" (getf (getf layout :names) :saved)))
                  (:root-uid (incf (sixth (cdr (assoc :root (getf layout :directories))))))
                  (:prefix (incf (getf after :prefix)))
                  (:link-count (incf (fifth (getf file :row))))
                  (:extra-field (setf (getf file :unexpected) t (getf after key) file))
                  (:saved-time (incf (ninth (cdr (assoc :saved (getf layout :directories)))))))
                (ok (handler-case
                        (progn
                          (pg::physical-reseed-follow-retirement-check-archive-bridge before after step operation)
                          nil)
                      (error (condition)
                        (search "archive bridge" (princ-to-string condition))))))))))))

(deftest reseed-retirement-move-proof-rejects-changes-beyond-the-single-rename
    (dolist (step '(0 1))
      (multiple-value-bind (before after) (retirement-move-proof-test-pair step 7)
        (ok (pg::physical-reseed-follow-retirement-check-move-proof before after step))
        (dolist (change
                 (list
                  (lambda (value) (incf (first (getf value :receive))))
                  (lambda (value) (incf (getf (getf value :install) :digest)))
                  (lambda (value) (incf (getf (getf value :attempt) :digest)))
                  (lambda (value)
                    (incf (third (cdr (assoc :saved (getf (getf value :layout) :directories))))))
                  (lambda (value)
                    (incf (third (cdr (assoc :root (getf (getf value :layout) :directories))))))
                  (lambda (value)
                    (incf (sixth (cdr (assoc :root (getf (getf value :layout) :directories))))))
                  (lambda (value)
                    (incf (sixth (cdr (assoc :saved (getf (getf value :layout) :directories))))))
                  (lambda (value)
                    (push "foreign" (getf (getf (getf value :layout) :names) :root)))
                  (lambda (value)
                    (incf (second (getf (getf value (if (zerop step) :install :attempt)) :identity))))
                  (lambda (value)
                    (incf (eighth (getf (getf value (if (zerop step) :install :attempt)) :row))))
                  (lambda (value)
                    (incf (car (last (getf (getf value (if (zerop step) :attempt :install)) :identity)))))))
          (let ((changed (pg::physical-adoption-attempt-value-copy after)))
            (funcall change changed)
            (ok (handler-case
                    (progn (pg::physical-reseed-follow-retirement-check-move-proof before changed step) nil)
                  (error (condition) (search "archive move changed frozen" (princ-to-string condition)))))))
        (let ((changed (pg::physical-adoption-attempt-value-copy after)))
          (incf (ninth (cdr (assoc :saved (getf (getf changed :layout) :directories)))))
          (ok (pg::physical-reseed-follow-retirement-check-move-proof after after step))
          (ok (handler-case
                  (progn (pg::physical-reseed-follow-retirement-check-move-proof after changed step) nil)
                (error (condition) (search "archive move changed frozen" (princ-to-string condition)))))))))

(defun check-retirement-test-ctime-change (parent name)
  (pg::call-with-physical-image-input-at
   parent name
   (lambda (stream)
     (let* ((fd (sb-sys:fd-stream-fd stream))
            (before (pg::physical-reseed-file-facts (sb-posix:fstat fd))))
       (sleep 1.1)
       (sb-posix:fchmod fd #o600)
       (let ((after (pg::physical-reseed-file-facts (sb-posix:fstat fd))))
         (ok (equal (butlast before) (butlast after)))
         (ok (/= (car (last before)) (car (last after)))))))
   :element-type '(unsigned-byte 8)))

(defun check-retirement-test-same-byte-write (parent name)
  (let* ((path (merge-pathnames name (pg::physical-image-fd-path parent)))
         (bytes (pg::recovery-read-bytes path))
         (before (pg::physical-reseed-file-facts (sb-posix:stat (namestring path)))))
    (sleep 1.1)
    (with-open-file (stream path :direction :io :element-type '(unsigned-byte 8)
                                 :if-exists :overwrite :if-does-not-exist :error)
      (write-sequence bytes stream)
      (finish-output stream)
      (sb-posix:fsync (sb-sys:fd-stream-fd stream)))
    (let ((after (pg::physical-reseed-file-facts (sb-posix:stat (namestring path)))))
      (ok (equal (subseq before 0 6) (subseq after 0 6)))
      (ok (/= (seventh before) (seventh after))))
    (ok (equalp bytes (pg::recovery-read-bytes path)))))

(deftest reseed-retirement-admits-pending-source-ctime-only-after-its-final-intent
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (owner root workspace root-fd initial check)
       (declare (ignore owner))
       (let* ((record (pg::physical-reseed-follow-copy (getf initial :record)))
              (attempt (pg::physical-reseed-follow-retirement-attempt-at root-fd root-fd record 0))
              (reference (list :identity (getf attempt :identity) :digest (getf attempt :digest)))
              (saved (pg::physical-backup-open-directory (merge-pathnames "saved/" workspace)))
              (observed 0))
         (unwind-protect
              (flet ((observe ()
                       (handler-case
                           (pg::call-with-physical-reseed-follow-retirement-observation
                            root-fd (pg::physical-reseed-follow-snapshot-at root-fd) check
                            (lambda (descriptors state verify)
                              (declare (ignore descriptors))
                              (incf observed)
                              (ok (equal record (getf (getf state :snapshot) :record)))
                              (ok (funcall verify))
                              :observed))
                         (error (condition)
                           (format t "~%RETIREMENT-CTIME-OBSERVATION-REFUSAL ~a~%" condition)
                           :refused))))
                (check-retirement-test-ctime-change root-fd "physical-reseed.install")
                (ok (handler-case
                        (progn
                          (pg::physical-reseed-follow-retirement-install-at
                           (list (cons :root root-fd) (cons :saved saved)) record 0)
                          nil)
                      (error (condition) (search "frozen reference" (princ-to-string condition)))))
                (setf record (pg::physical-reseed-follow-retirement-next-record record reference))
                (reseed-retirement-layout-write root record)
                (ok (eq :observed (observe)))
                (ok (= 1 observed))
                (unless (zerop (pg::physical-adoption-renameat2
                                root-fd "physical-reseed.install" saved "physical-reseed.install"
                                pg::+physical-adoption-rename-noreplace+))
                  (error "retirement ctime fixture move failed"))
                (check-retirement-test-ctime-change root-fd "physical-reseed.attempt")
                (ok (handler-case
                        (progn
                          (pg::physical-reseed-follow-retirement-attempt-at root-fd root-fd record 1)
                          nil)
                      (error (condition) (search "frozen attempt file reference" (princ-to-string condition)))))
                (setf record (pg::physical-reseed-follow-retirement-next-record record reference))
                (reseed-retirement-layout-write root record)
                (ok (eq :observed (observe)))
                (ok (= 2 observed))
                (ok (equal reference (getf (getf record :retirement) :attempt-file)))
                (check-retirement-test-same-byte-write root-fd "physical-reseed.attempt")
                (ok (handler-case
                        (progn
                          (pg::physical-reseed-follow-retirement-attempt-at root-fd root-fd record 1)
                          nil)
                      (error (condition) (search "frozen attempt file reference" (princ-to-string condition)))))
                (check-retirement-test-same-byte-write saved "physical-reseed.install")
                (ok (handler-case
                        (progn
                          (pg::physical-reseed-follow-retirement-install-at
                           (list (cons :root root-fd) (cons :saved saved)) record 1)
                          nil)
                      (error (condition) (search "frozen reference" (princ-to-string condition))))))
           (sb-posix:close saved))))))

(deftest reseed-retirement-pending-root-install-still-rejects-a-same-byte-write
    (call-with-reseed-retirement-observation-fixture
     :same-timeline
     (lambda (owner root workspace root-fd snapshot check)
       (declare (ignore owner workspace))
       (let* ((before (getf snapshot :record))
              (attempt (pg::physical-reseed-follow-retirement-attempt-at root-fd root-fd before 0))
              (reference (list :identity (getf attempt :identity) :digest (getf attempt :digest)))
              (record (pg::physical-reseed-follow-retirement-next-record before reference))
              (entered nil))
         (reseed-retirement-layout-write root record)
         (check-retirement-test-same-byte-write root-fd "physical-reseed.install")
         (ok (handler-case
                 (progn
                   (pg::call-with-physical-reseed-follow-retirement-observation
                    root-fd (pg::physical-reseed-follow-snapshot-at root-fd) check
                    (lambda (descriptors state verify)
                      (declare (ignore descriptors state verify))
                      (setf entered t)))
                   nil)
               (error (condition) (search "frozen reference" (princ-to-string condition)))))
         (ok (not entered))))))

(deftest reseed-retirement-alias-holder-checks-parent-before-descriptor-use
    (ok (eq :refused
            (catch 'retirement-alias-parent-refused
              (pg::call-with-physical-reseed-follow-retirement-alias-file
               nil nil nil
               (lambda (&rest arguments)
                 (declare (ignore arguments))
                 (error "alias callback must stay unreachable"))
               (lambda () (throw 'retirement-alias-parent-refused :refused)))))))

(cl-spec:defproperty reseed-retirement-alias-reference-preserves-all-other-facts
    ((attempt boolean) (delta (range integer 1 1000)))
  (:about pg::physical-reseed-follow-retirement-alias-reference-p)
  (:trials (:normal 100))
  (let* ((index (if attempt 4 3))
         (expected (if attempt
                       (list 1 2 #o100600 1000 1 40 50 60)
                       (list 1 2 #o100600 1 1000 40 50 60)))
         (actual (copy-list expected)))
    (setf (nth index actual) 2)
    (incf (car (last actual)) delta)
    (let ((saved-expected (copy-list expected)) (saved-actual (copy-list actual)))
      (and (funcall (symbol-function 'pg::physical-reseed-follow-retirement-alias-reference-p)
                    expected actual index)
           (equal expected saved-expected)
           (equal actual saved-actual)
           (progn
             (incf (first actual) delta)
             (not (funcall (symbol-function 'pg::physical-reseed-follow-retirement-alias-reference-p)
                           expected actual index)))))))

(deftest generated-reseed-retirement-alias-reference-contract
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'reseed-retirement-alias-reference-preserves-all-other-facts
                                       :seed 154 :profile :normal))))
      (ok (eq :passed (getf data :status)))))
