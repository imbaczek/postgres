;;;; physical-reseed-follow-startup-tests.lisp -- Reseed startup admission and retired receipt ownership tests.

(in-package #:pg-physical-tests)

(defun retired-receipt-test-rows (mode inode size)
  (let* ((geometry (nth mode '(:follow :alias :receipt)))
         (row (list (copy-seq "physical-reseed.follow") 17 inode #o100600
                    (if (= mode 1) 2 1) 1000 size 100 200))
         (receipt (cons (copy-seq "physical-reseed.retired") (copy-tree (rest row)))))
    (values (unless (= mode 2) row) (unless (= mode 0) receipt) geometry)))

(cl-spec:defproperty reseed-retired-geometry-binds-exact-names-and-link-counts
    ((mode (range integer 0 2)) (inode (range integer 1 1000000)) (size (range integer 1 4096)))
  (:about pg::physical-reseed-follow-retired-geometry)
  (:trials (:normal 100))
  (multiple-value-bind (follow receipt geometry) (retired-receipt-test-rows mode inode size)
    (let ((before (copy-tree (list follow receipt))))
      (and (eq geometry
               (funcall (symbol-function 'pg::physical-reseed-follow-retired-geometry) follow receipt))
           (equal before (list follow receipt))))))

(deftest generated-reseed-retired-geometry-contract
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'reseed-retired-geometry-binds-exact-names-and-link-counts
                                       :seed 172 :profile :normal))))
      (ok (eq :passed (getf data :status)))))

(deftest reseed-retired-geometry-refuses-inconsistent-observations
    (dolist (case '(:absent :follow-name :receipt-name :follow-extra-link :receipt-extra-link
                    :follow-single-link :receipt-single-link :third-link :inode :device :mode
                    :owner :size :mtime :ctime :row-length))
      (multiple-value-bind (follow receipt geometry)
          (retired-receipt-test-rows
           (case case ((:follow-name :follow-extra-link) 0)
                 ((:receipt-name :receipt-extra-link) 2) (otherwise 1))
           11 128)
        (declare (ignore geometry))
        (ecase case
          (:absent (setf follow nil receipt nil))
          (:follow-name (setf (first follow) "foreign"))
          (:receipt-name (setf (first receipt) "foreign"))
          (:follow-extra-link (setf (fifth follow) 2))
          (:receipt-extra-link (setf (fifth receipt) 2))
          (:follow-single-link (setf (fifth follow) 1))
          (:receipt-single-link (setf (fifth receipt) 1))
          (:third-link (setf (fifth follow) 3 (fifth receipt) 3))
          (:inode (incf (third receipt)))
          (:device (incf (second receipt)))
          (:mode (setf (fourth receipt) #o100644))
          (:owner (incf (sixth receipt)))
          (:size (incf (seventh receipt)))
          (:mtime (incf (eighth receipt)))
          (:ctime (incf (ninth receipt)))
          (:row-length (setf receipt (append receipt (list :unexpected)))))
        (ok (handler-case
                (progn
                  (funcall (symbol-function 'pg::physical-reseed-follow-retired-geometry) follow receipt)
                  nil)
              (error () t))))))

(defun call-with-retired-reader-test-fixture (kind function)
  (call-with-reseed-retirement-observation-fixture
   kind
   (lambda (owner root workspace root-fd snapshot check)
     (declare (ignore owner workspace))
     (let* ((before (prepare-retirement-terminal-test root root-fd snapshot nil))
            (record (pg::physical-reseed-follow-retirement-next-record
                     before (getf (getf before :retirement) :attempt-file))))
       (reseed-retirement-layout-write root record)
       (funcall function root root-fd record check)))))

(defun call-with-retired-startup-test-context (root function &optional observer)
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
            (when observer (funcall observer :enter phase before after))
            (if (eq phase :before-pid)
                (setf before (pg::physical-reseed-follow-startup-observation lock phase))
                (setf after (pg::physical-reseed-follow-startup-observation lock phase before)))
            (when observer (funcall observer :leave phase before after)))
          :startup-reconcile (lambda () (funcall function before after)))
      (unwind-protect
           (when pg::*postmaster-pid-stream* (pg::postmaster-remove-pid-file))
        (when pg::*postmaster-data-lock* (close pg::*postmaster-data-lock*))
        (setf sb-ext:*exit-hooks* hooks)))))

(defun call-with-retired-startup-test-fixture (kind function)
  (call-with-reseed-retirement-observation-fixture
   kind
   (lambda (owner root workspace root-fd snapshot check)
     (declare (ignore check))
     (let* ((before (prepare-retirement-terminal-test root root-fd snapshot nil))
            (record (pg::physical-reseed-follow-retirement-next-record
                     before (getf (getf before :retirement) :attempt-file))))
       (reseed-retirement-layout-write root record)
       (close (pg::physical-adoption-owner-lock owner))
       (setf (pg::physical-adoption-owner-active-p owner) nil)
       (funcall function root workspace root-fd record)))))

(defun terminal-startup-test-observation (mode bad nonce)
  (let* ((record (list :activation (list :phase :active :step 2)
                       :retirement (list :phase :retired :step 2)
                       :opaque (list nonce "KeepCase")))
         (evidence (list :prefix 2 :snapshot (list :record record)
                         :location nil :temporary nil :temporary-file nil))
         (observation (list :branch (if (zerop mode) :retirement :retired) :evidence evidence)))
    (unless (zerop mode)
      (setf (getf evidence :journal) (list :geometry (if (= mode 1) :alias :receipt))))
    (ecase bad
      (0 nil)
      (1 (setf (getf (getf record :retirement) :phase) :retiring))
      (2 (setf (getf (getf record :retirement) :step) 1))
      (3 (setf (getf evidence :prefix) 1))
      (4 (setf (getf evidence :location) :install))
      (5 (setf (getf evidence :temporary) t))
      (6 (setf (getf evidence :temporary-file) '(:partial t)))
      (7 (setf (getf (getf record :activation) :phase) :activating))
      (8 (setf (getf (getf record :activation) :step) 1))
      (9 (setf (getf observation :branch) :unknown)))
    observation))

(cl-spec:defproperty reseed-main-terminal-gate-preserves-input-and-rejects-pending
    ((mode (range integer 0 2)) (bad (range integer 0 9)) (nonce (range integer 0 1000000)))
  (:about pg::physical-reseed-follow-check-terminal-startup)
  (:trials (:normal 100))
  (let* ((observation (terminal-startup-test-observation mode bad nonce))
         (before (copy-tree observation))
         (result (handler-case
                     (pg::physical-reseed-follow-check-terminal-startup observation)
                   (error () :rejected))))
    (and (if (zerop bad) (eq observation result) (eq :rejected result))
         (equal before observation))))

(deftest generated-reseed-main-terminal-gate-contract
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'reseed-main-terminal-gate-preserves-input-and-rejects-pending
                                       :seed 182 :profile :normal))))
      (ok (eq :passed (getf data :status)))))

(deftest reseed-main-terminal-gate-requires-exact-terminal-evidence
    (dolist (mode '(0 1 2))
      (dotimes (bad 10)
        (let* ((observation (terminal-startup-test-observation mode bad 42))
               (before (copy-tree observation)))
          (if (zerop bad)
              (ok (eq observation (pg::physical-reseed-follow-check-terminal-startup observation)))
              (ok (handler-case
                      (progn (pg::physical-reseed-follow-check-terminal-startup observation) nil)
                    (error (condition)
                      (search "postmaster startup requires" (princ-to-string condition))))))
          (ok (equal before observation)))))
  (let ((ordinary '(:branch :ordinary)))
    (ok (eq ordinary (pg::physical-reseed-follow-check-terminal-startup ordinary)))
    (ok (equal '(:branch :ordinary) ordinary)))
  (ok (handler-case
          (progn (pg::physical-reseed-follow-check-terminal-startup nil) nil)
        (error (condition)
          (search "recognized reseed observation" (princ-to-string condition))))))

(deftest reseed-main-startup-consumes-each-terminal-receipt-geometry
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (dolist (geometry '(:follow :alias :receipt))
         (reset-retired-reader-test-files root record geometry)
         (let ((baseline (list (retirement-intent-test-nonjournal-facts root '("physical-reseed.retired"))
                               (reseed-mapped-test-tree-facts workspace)))
               (consume (symbol-function 'pg::physical-reseed-follow-retirement-consume-receipt))
               (captured nil) (entry-geometry nil))
           (unwind-protect
                (call-with-adoption-postmaster-fixture
                 root
                 (lambda ()
                   (setf (symbol-function 'pg::physical-reseed-follow-retirement-consume-receipt)
                         (lambda (owner)
                           (setf captured owner
                                 entry-geometry (getf (getf (pg::retirement-startup-evidence owner) :journal) :geometry))
                           (funcall consume owner)))
                   (ok (equal (truename root) (pg::physical-reseed-follow-own-startup "127.0.0.1" 5439)))
                   (ok (eq :receipt entry-geometry))
                   (ok captured)
                   (ok (not (pg::retirement-startup-active-p captured)))
                   (ok (null (pg::retirement-startup-evidence captured)))
                   (ok (not (pg::retirement-startup-uncertain-p captured)))
                   (ok (not (pg::retirement-startup-busy-p captured)))
                   (ok (pg::postmaster-pid-owned-p))
                   (ok (not pg::*wal-ready*))
                   (ok (null pg::*physical-receive-store*))
                   (ok (null (pg::physical-reseed-follow-check-ordinary-startup)))))
             (setf (symbol-function 'pg::physical-reseed-follow-retirement-consume-receipt) consume))
           (ok (not (probe-file (merge-pathnames "postmaster.pid" root))))
           (ok (not (probe-file (merge-pathnames "physical-reseed.follow" root))))
           (ok (not (probe-file (merge-pathnames "physical-reseed.retired" root))))
           (ok (reseed-activation-layout-facts-equal-p
                baseline
                (list (retirement-intent-test-nonjournal-facts root '("physical-reseed.retired"))
                      (reseed-mapped-test-tree-facts workspace))))
           (ok (sb-posix:fstat root-fd)))))))

(deftest reseed-main-startup-preserves-ordinary-and-legacy-adoption-reconciliation
    (with-physical-store-directory (root)
      (call-with-adoption-postmaster-fixture
       root
       (lambda ()
         (let ((reconcile (symbol-function 'pg::physical-adoption-reconcile-startup))
               (calls 0))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-adoption-reconcile-startup)
                        (lambda () (incf calls) (funcall reconcile)))
                  (ok (equal (truename root) (pg::physical-reseed-follow-own-startup "127.0.0.1" 5439)))
                  (ok (= 1 calls))
                  (ok (pg::postmaster-pid-owned-p)))
             (setf (symbol-function 'pg::physical-adoption-reconcile-startup) reconcile))))))
  (dolist (distance '(0 64))
    (call-with-adoption-follow-transaction-fixture
     (lambda (root owner handoff directory)
       (declare (ignore handoff))
       (pg::physical-adoption-follow-start owner directory)
       (setf (pg::physical-adoption-owner-active-p owner) nil)
       (close (pg::physical-adoption-owner-lock owner))
       (sb-posix:chmod (namestring (merge-pathnames ".pg_lisp.lock" root)) #o600)
       (let ((before (remove "postmaster.pid" (adoption-retire-test-protected-image root)
                             :key #'first :test #'equal))
             (workspace (pg::physical-adoption-install-snapshot directory)))
         (call-with-adoption-postmaster-fixture
          root
          (lambda ()
            (ok (equal (truename root) (pg::physical-reseed-follow-own-startup "127.0.0.1" 5439)))
            (ok (pg::postmaster-pid-owned-p))
            (ok (null (pg::physical-reseed-follow-check-ordinary-startup)))
            (ok (equal before (remove "postmaster.pid" (adoption-retire-test-protected-image root)
                                      :key #'first :test #'equal)))
            (ok (equal workspace (pg::physical-adoption-install-snapshot directory)))))
         (ok (not (probe-file (merge-pathnames "postmaster.pid" root))))))
     :fork-distance distance)))

(deftest reseed-main-startup-rejects-readable-nonterminal-state-before-pid-mutation
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace))
       (let ((pending (pg::physical-adoption-attempt-value-copy record)))
         (setf (getf (getf pending :retirement) :phase) :retiring)
         (reset-retired-reader-test-files root pending :follow))
       (reseed-follow-owner-test-write
        (merge-pathnames "postmaster.pid" root)
        (sb-ext:string-to-octets (format nil "-~D~%preserve old PID bytes~%" (sb-posix:getpid))
                                 :external-format :utf-8))
       (let* ((pid (merge-pathnames "postmaster.pid" root))
              (bytes (lineage-test-bytes pid))
              (facts (pg::physical-reseed-file-facts (sb-posix:lstat (namestring pid))))
              (create (symbol-function 'pg::postmaster-create-pid-file))
              (gate (symbol-function 'pg::physical-reseed-follow-check-terminal-startup))
              (open-lock (symbol-function 'pg::postmaster-open-data-lock))
              (creates 0) (observed nil) (lock nil))
         (unwind-protect
              (call-with-adoption-postmaster-fixture
               root
               (lambda ()
                 (setf (symbol-function 'pg::postmaster-create-pid-file)
                       (lambda () (incf creates) (funcall create))
                       (symbol-function 'pg::physical-reseed-follow-check-terminal-startup)
                       (lambda (observation) (setf observed observation) (funcall gate observation))
                       (symbol-function 'pg::postmaster-open-data-lock)
                       (lambda (&rest arguments) (setf lock (apply open-lock arguments))))
                 (ok (handler-case
                         (progn (pg::physical-reseed-follow-own-startup "127.0.0.1" 5439) nil)
                       (error (condition)
                         (search "requires terminal reseed retirement" (princ-to-string condition)))))
                 (ok (zerop creates))
                 (ok (eq :retirement (getf observed :branch)))
                 (ok (eq :retiring
                         (getf (getf (getf (getf (getf observed :evidence) :snapshot) :record) :retirement) :phase)))
                 (ok (null pg::*postmaster-start-timestamp*))
                 (ok (null pg::*postmaster-pid-stream*))
                 (ok (null pg::*postmaster-data-lock*))
                 (ok (not (open-stream-p lock)))))
           (setf (symbol-function 'pg::postmaster-create-pid-file) create
                 (symbol-function 'pg::physical-reseed-follow-check-terminal-startup) gate
                 (symbol-function 'pg::postmaster-open-data-lock) open-lock))
         (ok (equalp bytes (lineage-test-bytes pid)))
         (ok (equal facts (pg::physical-reseed-file-facts (sb-posix:lstat (namestring pid)))))
         (ok (sb-posix:fstat root-fd))))))

(deftest reseed-main-startup-rechecks-all-fences-after-the-outer-owner-guard
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace))
       (dolist (name '("physical-reseed.attempt" "physical-adoption.follow"))
         (reset-retired-reader-test-files root record :receipt)
         (let* ((path (merge-pathnames name root))
                (bytes (sb-ext:string-to-octets "late startup fence" :external-format :utf-8))
                (consume (symbol-function 'pg::physical-reseed-follow-retirement-consume-receipt))
                (read-pid (symbol-function 'pg::physical-reseed-read-pid))
                (open-lock (symbol-function 'pg::postmaster-open-data-lock))
                (captured nil) (consumed nil) (fired nil) (lock nil))
           (unwind-protect
                (progn
                  (call-with-adoption-postmaster-fixture
                   root
                   (lambda ()
                     (setf (symbol-function 'pg::physical-reseed-follow-retirement-consume-receipt)
                           (lambda (owner)
                             (setf captured owner)
                             (multiple-value-prog1 (funcall consume owner)
                               (setf consumed t)))
                           (symbol-function 'pg::physical-reseed-read-pid)
                           (lambda (directory)
                             (multiple-value-prog1 (funcall read-pid directory)
                               (when (and consumed (not fired)
                                          (pg::retirement-startup-active-p captured)
                                          (null (pg::retirement-startup-evidence captured))
                                          (not (pg::retirement-startup-busy-p captured)))
                                 (setf fired t)
                                 (reseed-follow-owner-test-write path bytes))))
                           (symbol-function 'pg::postmaster-open-data-lock)
                           (lambda (&rest arguments) (setf lock (apply open-lock arguments))))
                     (ok (handler-case
                             (progn (pg::physical-reseed-follow-own-startup "127.0.0.1" 5439) nil)
                           (error (condition)
                             (search (if (string= name "physical-reseed.attempt")
                                         "pending offline reseed requires reconciliation before PID changes"
                                         "offline adoption follow publication")
                                     (princ-to-string condition)))))
                     (ok consumed)
                     (ok fired)
                     (ok (equalp bytes (lineage-test-bytes path)))
                     (ok (not (pg::retirement-startup-active-p captured)))
                     (ok (null (pg::retirement-startup-evidence captured)))
                     (ok (not (pg::retirement-startup-uncertain-p captured)))
                     (ok (null pg::*postmaster-start-timestamp*))
                     (ok (null pg::*postmaster-pid-stream*))
                     (ok (null pg::*postmaster-data-lock*))
                     (ok (not (open-stream-p lock)))
                     (ok (not (probe-file (merge-pathnames "postmaster.pid" root))))
                     (ok (not (probe-file (merge-pathnames "physical-reseed.retired" root)))))))
             (setf (symbol-function 'pg::physical-reseed-follow-retirement-consume-receipt) consume
                   (symbol-function 'pg::physical-reseed-read-pid) read-pid
                   (symbol-function 'pg::postmaster-open-data-lock) open-lock)
             (when (probe-file path) (delete-file path)))
           (call-with-adoption-postmaster-fixture
            root
            (lambda ()
              (ok (equal (truename root) (pg::physical-reseed-follow-own-startup "127.0.0.1" 5439)))
              (ok (pg::postmaster-pid-owned-p))
              (ok (null (pg::physical-reseed-follow-check-ordinary-startup)))))
           (ok (sb-posix:fstat root-fd)))))))

(defun check-reseed-main-storage-admission (cut recovery)
  (with-physical-store-directory (root)
    (call-with-adoption-postmaster-fixture
     root
     (lambda ()
       (let* ((pg::*query-temp-file-limit-bytes* pg::*query-temp-file-limit-bytes*)
              (pg::*query-sort-arena-limit-bytes* pg::*query-sort-arena-limit-bytes*)
              (pg::*max-slot-wal-keep-bytes* pg::*max-slot-wal-keep-bytes*)
              (noops '(pg::startup-handle-meta-request pg::authentication-preflight-startup
                       pg::startup-install-initial-settings pg::startup-install-resource-capacity
                       pg::initialize-statement-statistics
                       pg::physical-backup-cleanup-stages pg::startup-complete-authentication
                       pg::physical-promotion-initialize-requests pg::call-with-query-sort-arena
                       pg::capture-server-streams))
              (names (append noops '(pg::parse-args pg::physical-promotion-test-point
                                     pg::physical-bootstrap-check-startup pg::initialize-query-temp-storage
                                     pg::recovery-in-progress-p pg::physical-recovery-open-storage
                                     pg::initialize-primary-storage sb-sys:enable-interrupt
                                     pg::physical-export-origin-load)))
              (originals (mapcar (lambda (name) (cons name (symbol-function name))) names))
              (path (merge-pathnames "physical-reseed.attempt" root))
              (bytes (sb-ext:string-to-octets "main admission fence" :external-format :utf-8))
              (bootstrap-calls 0) (storage-calls 0) (signal-installs 0) (cleanup-owned nil)
              (tag (gensym "MAIN-STORAGE")))
         (sb-ext:without-package-locks
           (unwind-protect
                (progn
                  (dolist (name noops)
                    (let ((target name))
                      (setf (symbol-function target)
                            (lambda (&rest arguments)
                              (declare (ignore arguments))
                              (when (eq target 'pg::physical-backup-cleanup-stages)
                                (setf cleanup-owned (pg::postmaster-pid-owned-p)))))))
                  (setf (symbol-function 'pg::parse-args)
                        (lambda (arguments)
                          (declare (ignore arguments))
                          (values "127.0.0.1" 5439 (namestring root) nil nil nil "127.0.0.1"
                                  -1 -1 -1 nil nil nil))
                        (symbol-function 'pg::physical-promotion-test-point)
                        (lambda (point)
                          (when (and (eq point :after-promotion-request-initialization)
                                     (eq cut :before-bootstrap))
                            (reseed-follow-owner-test-write path bytes)))
                        (symbol-function 'pg::physical-bootstrap-check-startup)
                        (lambda () (incf bootstrap-calls) (when (eq recovery :primary-ready) :primary-ready))
                        (symbol-function 'pg::initialize-query-temp-storage)
                        (lambda ()
                          (when (eq cut :before-storage)
                            (reseed-follow-owner-test-write path bytes)))
                        (symbol-function 'pg::recovery-in-progress-p) (lambda () (eq recovery t))
                        (symbol-function 'sb-sys:enable-interrupt)
                        (lambda (signal handler)
                          (declare (ignore handler))
                          (unless (= signal sb-unix:sigusr1) (error "unexpected main startup signal"))
                          (incf signal-installs))
                        (symbol-function 'pg::physical-export-origin-load)
                        (lambda () (throw tag :primary-ready-admitted))
                        (symbol-function 'pg::physical-recovery-open-storage)
                        (lambda ()
                          (incf storage-calls)
                          (throw tag :standby-storage))
                        (symbol-function 'pg::initialize-primary-storage)
                        (lambda ()
                          (incf storage-calls)
                          (throw tag :primary-storage)))
                  (if cut
                      (ok (handler-case
                              (progn (catch tag (pg::main) nil) nil)
                            (error (condition)
                              (search "pending offline reseed requires reconciliation before PID changes"
                                      (princ-to-string condition)))))
                      (ok (eq (cond ((eq recovery :primary-ready) :primary-ready-admitted)
                                    (recovery :standby-storage)
                                    (t :primary-storage))
                              (catch tag (pg::main) nil))))
                  (ok cleanup-owned)
                  (ok (= 1 signal-installs))
                  (ok (= (if (eq cut :before-bootstrap) 0 1) bootstrap-calls))
                  (ok (= (if (or cut (eq recovery :primary-ready)) 0 1) storage-calls))
                  (when cut (ok (equalp bytes (lineage-test-bytes path))))
                  (ok (pg::postmaster-pid-owned-p)))
             (dolist (entry originals) (setf (symbol-function (car entry)) (cdr entry))))))))))

(deftest reseed-main-entry-rechecks-fences-before-bootstrap-and-storage
    (dolist (recovery '(nil t :primary-ready))
      (dolist (cut (if (eq recovery :primary-ready)
                       '(nil :before-bootstrap)
                       '(nil :before-bootstrap :before-storage)))
        (check-reseed-main-storage-admission cut recovery))))

(deftest reseed-retired-startup-dispatch-and-owner-bind-every-receipt-geometry
    (dolist (kind '(:same-timeline :retained-timeline :before-fork :at-fork :later-writer))
      (call-with-retired-startup-test-fixture
       kind
       (lambda (root workspace root-fd record)
         (declare (ignore workspace))
         (dolist (geometry '(:follow :alias :receipt))
           (reset-retired-reader-test-files root record geometry)
           (let ((escaped nil))
             (call-with-retired-startup-test-context
              root
              (lambda (before after)
                (ok (eq (if (eq geometry :follow) :retirement :retired) (getf before :branch)))
                (ok (equal before after))
                (ok (if (eq geometry :follow)
                        (null (getf (getf after :evidence) :journal))
                        (eq geometry (getf (getf (getf after :evidence) :journal) :geometry))))
                (pg::call-with-physical-reseed-follow-retirement-startup-owner
                 after
                 (lambda (owner)
                   (setf escaped owner)
                   (ok (pg::physical-reseed-follow-retirement-check-startup-owner owner))
                   (ok (open-stream-p pg::*postmaster-data-lock*))
                   (ok (pg::postmaster-pid-owned-p))
                   (pg::call-with-physical-reseed-follow-retirement-startup-observation
                    owner
                    (lambda (descriptors state verify)
                      (ok (= 10 (length descriptors)))
                      (ok (equal record (getf (getf state :snapshot) :record)))
                      (ok (equal (getf after :evidence)
                                 (if (eq geometry :follow)
                                     (pg::physical-reseed-follow-startup-projection descriptors state)
                                     (pg::physical-reseed-follow-retired-startup-projection descriptors state))))
                      (ok (funcall verify))))))))
             (ok (handler-case
                     (progn (pg::physical-reseed-follow-retirement-check-startup-owner escaped) nil)
                   (error () t)))
             (ng (probe-file (merge-pathnames "postmaster.pid" root)))
             (ok (sb-posix:fstat root-fd))))))))

(deftest reseed-retired-startup-rejects-journal-changes-across-pid-creation
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace))
       (dolist (case '((:alias :receipt) (:receipt :alias) (:alias :replacement) (:receipt :replacement)))
         (let* ((geometry (first case)) (change (second case))
                                        (follow (merge-pathnames "physical-reseed.follow" root))
                                        (receipt (merge-pathnames "physical-reseed.retired" root))
                                        (entered nil) (changed nil) (facts nil) (original-inode nil))
           (reset-retired-reader-test-files root record geometry)
           (setf original-inode (sb-posix:stat-ino (sb-posix:lstat (namestring receipt))))
           (ok
            (handler-case
                (progn
                  (call-with-retired-startup-test-context
                   root
                   (lambda (before after)
                     (declare (ignore before after))
                     (setf entered t))
                   (lambda (edge phase before after)
                     (declare (ignore before after))
                     (when (and (eq edge :leave) (eq phase :before-pid))
                       (ecase change
                         (:receipt (delete-file follow))
                         (:alias (sb-posix:link (namestring receipt) (namestring follow)))
                         (:replacement
                          (let ((replacement (merge-pathnames "replacement" root)))
                            (reseed-follow-owner-test-write replacement (pg::physical-reseed-follow-image record))
                            (when (eq geometry :alias) (delete-file follow))
                            (sb-posix:rename (namestring replacement) (namestring receipt))
                            (when (eq geometry :alias)
                              (sb-posix:link (namestring receipt) (namestring follow))))))
                       (setf facts (pg::physical-reseed-file-facts (sb-posix:lstat (namestring receipt))))
                       (setf changed t))))
                  nil)
              (error (condition) (search "retirement evidence changed across PID creation"
                                         (princ-to-string condition)))))
           (ok changed)
           (ng entered)
           (ok (equal facts (pg::physical-reseed-file-facts (sb-posix:lstat (namestring receipt)))))
           (ok (equalp (pg::physical-reseed-follow-image record) (lineage-test-bytes receipt)))
           (ok (if (eq change :replacement)
                   (/= original-inode (sb-posix:stat-ino (sb-posix:lstat (namestring receipt))))
                   (= original-inode (sb-posix:stat-ino (sb-posix:lstat (namestring receipt))))))
           (ok (= (case change (:alias 2) (:receipt 1) (otherwise (if (eq geometry :alias) 2 1)))
                  (sb-posix:stat-nlink (sb-posix:lstat (namestring receipt)))))
           (ng (probe-file (merge-pathnames "postmaster.pid" root)))
           (ok (sb-posix:fstat root-fd)))))))

(deftest reseed-retired-startup-refuses-a-receipt-that-vanishes-during-recognition
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace))
       (reset-retired-reader-test-files root record :alias)
       (let* ((receipt (merge-pathnames "physical-reseed.retired" root))
              (follow (merge-pathnames "physical-reseed.follow" root))
              (pid (merge-pathnames "postmaster.pid" root))
              (original (symbol-function 'pg::physical-adoption-path-present-p))
              (fired nil) (entered nil))
         (reseed-follow-owner-test-write
          pid (sb-ext:string-to-octets (format nil "2147483647~%") :external-format :utf-8))
         (let ((pid-bytes (lineage-test-bytes pid))
               (pid-inode (sb-posix:stat-ino (sb-posix:lstat (namestring pid)))))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::physical-adoption-path-present-p)
                        (lambda (path)
                          (let ((present (funcall original path)))
                            (when (and present (not fired)
                                       (equal "physical-reseed.retired" (file-namestring path)))
                              (delete-file receipt)
                              (setf fired t))
                            present)))
                  (ok (handler-case
                          (progn
                            (call-with-retired-startup-test-context
                             root (lambda (before after) (declare (ignore before after)) (setf entered t)))
                            nil)
                        (error (condition) (search "retired startup requires a named receipt"
                                                   (princ-to-string condition))))))
             (setf (symbol-function 'pg::physical-adoption-path-present-p) original))
           (ok fired)
           (ng entered)
           (ng (pg::physical-adoption-path-present-p receipt))
           (ok (= 1 (sb-posix:stat-nlink (sb-posix:lstat (namestring follow)))))
           (ok (equalp pid-bytes (lineage-test-bytes pid)))
           (ok (= pid-inode (sb-posix:stat-ino (sb-posix:lstat (namestring pid)))))
           (ok (sb-posix:fstat root-fd))
           (delete-file pid))))))

(defun check-retired-startup-rejected-evidence (expected)
  (dolist (fault '(:branch :missing-journal :geometry :receipt-row))
    (let* ((changed (pg::physical-adoption-attempt-value-copy expected))
           (evidence (getf changed :evidence)) (journal (getf evidence :journal))
           (entered nil) (lock pg::*postmaster-data-lock*) (pid pg::*postmaster-pid-stream*)
           (position (file-position pid)))
      (ecase fault
        (:branch (setf (getf changed :branch) :retirement))
        (:missing-journal (setf (getf evidence :journal) nil))
        (:geometry (setf (getf journal :geometry)
                         (if (eq :alias (getf journal :geometry)) :receipt :alias)))
        (:receipt-row (incf (third (getf journal :receipt)))))
      (ok (handler-case
              (progn
                (pg::call-with-physical-reseed-follow-retirement-startup-owner
                 changed (lambda (owner) (declare (ignore owner)) (setf entered t)))
                nil)
            (error (condition)
              (search (if (member fault '(:branch :missing-journal))
                          "requires published postmaster ownership and handover evidence"
                          "differs from its PID handover evidence")
                      (princ-to-string condition)))))
      (ng entered)
      (ok (and (eq lock pg::*postmaster-data-lock*) (open-stream-p lock)))
      (ok (and (eq pid pg::*postmaster-pid-stream*) (open-stream-p pid)))
      (ok (eql position (file-position pid))))))

(deftest reseed-retired-startup-owner-refuses-forged-evidence-and-preserves-borrowed-resources
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace))
       (dolist (geometry '(:alias :receipt))
         (reset-retired-reader-test-files root record geometry)
         (call-with-retired-startup-test-context
          root
          (lambda (before after)
            (declare (ignore before))
            (check-retired-startup-rejected-evidence after)
            (when (eq geometry :receipt)
              (pg::call-with-physical-reseed-follow-retirement-startup-owner
               after #'check-retirement-startup-root-lifetimes)
              (check-retirement-startup-owner-exits after))))
         (ng (probe-file (merge-pathnames "postmaster.pid" root)))
         (ok (sb-posix:fstat root-fd))))))

(deftest reseed-retired-startup-owner-rechecks-a-replaced-receipt
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace))
       (reset-retired-reader-test-files root record :receipt)
       (let ((receipt (merge-pathnames "physical-reseed.retired" root)) (replacement-inode nil))
         (call-with-retired-startup-test-context
          root
          (lambda (before after)
            (declare (ignore before))
            (pg::call-with-physical-reseed-follow-retirement-startup-owner
             after
             (lambda (owner)
               (let ((original-inode (sb-posix:stat-ino (sb-posix:lstat (namestring receipt))))
                     (entered nil))
                 (replace-retired-reader-test-file root receipt record)
                 (setf replacement-inode (sb-posix:stat-ino (sb-posix:lstat (namestring receipt))))
                 (ok (/= original-inode replacement-inode))
                 (ok (handler-case
                         (progn
                           (pg::call-with-physical-reseed-follow-retirement-startup-observation
                            owner (lambda (descriptors state verify)
                                    (declare (ignore descriptors state verify)) (setf entered t)))
                           nil)
                       (error (condition) (search "differs from its PID handover evidence"
                                                  (princ-to-string condition)))))
                 (ng entered))))
            (let ((entered nil) (pid pg::*postmaster-pid-stream*) (lock pg::*postmaster-data-lock*))
              (ok (handler-case
                      (progn
                        (pg::call-with-physical-reseed-follow-retirement-startup-owner
                         after (lambda (owner) (declare (ignore owner)) (setf entered t)))
                        nil)
                    (error (condition) (search "differs from its PID handover evidence"
                                               (princ-to-string condition)))))
              (ng entered)
              (ok (and (open-stream-p lock) (open-stream-p pid))))))
         (ok (= replacement-inode (sb-posix:stat-ino (sb-posix:lstat (namestring receipt)))))
         (ok (equalp (pg::physical-reseed-follow-image record) (lineage-test-bytes receipt)))
         (ng (probe-file (merge-pathnames "postmaster.pid" root)))
         (ok (sb-posix:fstat root-fd))))))

(deftest reseed-retired-startup-owner-keeps-publication-apis-phase-gated
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace root-fd))
       (dolist (geometry '(:alias :receipt))
         (reset-retired-reader-test-files root record geometry)
         (call-with-retired-startup-test-context
          root
          (lambda (before after)
            (declare (ignore before))
            (pg::call-with-physical-reseed-follow-retirement-startup-owner
             after
             (lambda (owner)
               (let ((originals
                       (loop for name in '(pg::physical-reseed-follow-retirement-intent-publish-held
                                           pg::physical-reseed-follow-retirement-archive-run
                                           pg::physical-reseed-follow-retirement-terminal-run)
                             collect (cons name (symbol-function name))))
                     (effects 0))
                 (unwind-protect
                      (progn
                        (dolist (entry originals)
                          (setf (symbol-function (car entry))
                                (lambda (&rest arguments)
                                  (declare (ignore arguments))
                                  (incf effects)
                                  (error "unexpected retirement effect entry"))))
                        (ok (handler-case
                                (progn (pg::physical-reseed-follow-retirement-publish-initial owner) nil)
                              (error (condition)
                                (search "initial retirement publication requires" (princ-to-string condition)))))
                        (dolist (step '(0 1))
                          (ok (handler-case
                                  (progn (pg::physical-reseed-follow-retirement-archive-step owner step) nil)
                                (error (condition) (search "archive requires Retiring" (princ-to-string condition))))))
                        (multiple-value-bind (actual snapshot)
                            (pg::physical-reseed-follow-retirement-publish-terminal owner)
                          (ok (equal record actual))
                          (ok (equal (getf (getf after :evidence) :snapshot) snapshot)))
                        (ok (zerop effects))
                        (ok (pg::physical-reseed-follow-retirement-check-startup-idle owner))
                        (ok (pg::postmaster-pid-owned-p)))
                   (dolist (entry originals)
                     (setf (symbol-function (car entry)) (cdr entry)))))))))))))

(deftest reseed-retirement-operation-final-check-keeps-admission-closed
    (call-with-retired-startup-test-fixture
     :same-timeline
     (lambda (root workspace root-fd record)
       (declare (ignore workspace root-fd record))
       (call-with-retired-startup-test-context
        root
        (lambda (before after)
          (declare (ignore before))
          (pg::call-with-physical-reseed-follow-retirement-startup-owner
           after
           (lambda (owner)
             (let ((original (symbol-function 'pg::physical-reseed-follow-retirement-check-startup-owner))
                   (body-ended nil)
                   (guard-ended nil))
               (unwind-protect
                    (progn
                      (setf (symbol-function 'pg::physical-reseed-follow-retirement-check-startup-owner)
                            (lambda (current)
                              (multiple-value-prog1 (funcall original current)
                                (when body-ended (setf guard-ended t)))))
                      (dolist (exit '(:values :error :throw))
                        (setf body-ended nil guard-ended nil)
                        (let ((checked nil))
                          (flet ((finish ()
                                   (setf checked t)
                                   (ok guard-ended)
                                   (ok (pg::retirement-startup-busy-p owner))
                                   (ok (handler-case
                                           (progn
                                             (pg::call-with-physical-reseed-follow-retirement-operation
                                              owner (lambda () (error "unexpected reentry")))
                                             nil)
                                         (error (condition)
                                           (search "busy or uncertain" (princ-to-string condition)))))
                                   (ecase exit
                                     (:values (values :ignored :audit))
                                     (:error (error "final check cut"))
                                     (:throw (throw 'operation-final-check-cut :cut)))))
                            (case exit
                              (:values
                               (ok (equal '(:body :second)
                                          (multiple-value-list
                                           (pg::call-with-physical-reseed-follow-retirement-operation
                                            owner (lambda () (setf body-ended t) (values :body :second))
                                            #'finish)))))
                              (:error
                               (ok (handler-case
                                       (pg::call-with-physical-reseed-follow-retirement-operation
                                        owner (lambda () (setf body-ended t)) #'finish)
                                     (error (condition)
                                       (search "final check cut" (princ-to-string condition))))))
                              (:throw
                                  (ok (eq :cut
                                          (catch 'operation-final-check-cut
                                            (pg::call-with-physical-reseed-follow-retirement-operation
                                             owner (lambda () (setf body-ended t)) #'finish)))))))
                          (ok checked)
                          (ok (not (pg::retirement-startup-busy-p owner)))
                          (ok (pg::physical-reseed-follow-retirement-check-startup-idle owner)))))
                 (setf (symbol-function 'pg::physical-reseed-follow-retirement-check-startup-owner)
                       original))))))))))

(deftest reseed-retirement-operation-latches-failure-before-releasing-admission
    (let* ((owner (pg::make-physical-reseed-follow-retirement-startup-owner
                   :directory (uiop:temporary-directory)))
           (original (symbol-function 'pg::physical-reseed-follow-retirement-check-startup-owner))
           (body-ended nil)
           (mode nil)
           (audit-called nil)
           (failure-called nil)
           (interrupt-delivered nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::physical-reseed-follow-retirement-check-startup-owner)
                   (lambda (current)
                     (when (and body-ended (eq mode :guard)) (error "guard cut"))
                     current))
             (dolist (exit '(:body :guard :audit :throw :interrupt :cleanup-interrupt))
               (setf mode exit body-ended nil audit-called nil failure-called nil interrupt-delivered nil
                     (pg::retirement-startup-uncertain-p owner) nil)
               (flet ((body ()
                        (when (eq mode :body) (error "body cut"))
                        (setf body-ended t))
                      (audit ()
                        (setf audit-called t)
                        (case mode
                          (:throw (throw 'operation-failure-cut :cut))
                          (:interrupt
                           (sb-thread:interrupt-thread sb-thread:*current-thread*
                                                       (lambda () (error "audit interrupt"))))
                          (otherwise (error "audit cut"))))
                      (failure ()
                        (setf failure-called t)
                        (ok (pg::retirement-startup-busy-p owner))
                        (when (eq mode :cleanup-interrupt)
                          (sb-thread:interrupt-thread
                           sb-thread:*current-thread*
                           (lambda ()
                             (setf interrupt-delivered t)
                             (ok (pg::retirement-startup-uncertain-p owner))
                             (ok (not (pg::retirement-startup-busy-p owner))))))
                        (setf (pg::retirement-startup-uncertain-p owner) t)))
                 (ok (eq :cut
                         (catch 'operation-failure-cut
                           (handler-case
                               (pg::call-with-physical-reseed-follow-retirement-operation
                                owner #'body #'audit #'failure)
                             (error () :cut)))))
                 (ok failure-called)
                 (ok (eq (not (member mode '(:body :guard))) audit-called))
                 (ok (pg::retirement-startup-uncertain-p owner))
                 (ok (not (pg::retirement-startup-busy-p owner)))
                 (ok (eq (eq mode :cleanup-interrupt) interrupt-delivered)))))
        (setf (symbol-function 'pg::physical-reseed-follow-retirement-check-startup-owner) original))))

(deftest reseed-receipt-effects-require-one-use-durable-phase-claims
    (let* ((owner (pg::make-physical-reseed-follow-retirement-startup-owner))
           (witness (pg::make-physical-reseed-follow-receipt-witness :owner owner))
           (names '(pg::port-linkat pg::port-unlinkat sb-posix:fsync
                    pg::physical-reseed-follow-receipt-check-scope))
           (originals (mapcar (lambda (name) (cons name (symbol-function name))) names))
           (calls 0))
      (unwind-protect
           (progn
             (dolist (entry originals)
               (setf (symbol-function (car entry))
                     (lambda (&rest arguments)
                       (declare (ignore arguments))
                       (incf calls)
                       (error "unexpected effect or parent callback"))))
             (dolist (case '((:link :follow :follow t t t t)
                             (:unlink :alias :alias t t t t)
                             (:link :linking :follow t t t t)
                             (:unlink :unlinking :alias t t t t)
                             (:link :follow-durable :follow nil t t t)
                             (:unlink :alias-durable :alias nil t t t)
                             (:sync :follow :follow nil t t t)
                             (:link :follow-durable :receipt t t t t)
                             (:link :follow-durable :follow t nil t t)
                             (:link :follow-durable :follow t t nil t)
                             (:link :follow-durable :follow t t t nil)))
               (destructuring-bind (operation phase geometry uncertain active busy same-thread) case
                 (setf (pg::retirement-startup-uncertain-p owner) uncertain
                       (pg::retirement-startup-busy-p owner) busy
                       (pg::receipt-witness-active-p witness) active
                       (pg::receipt-witness-thread witness) (when same-thread sb-thread:*current-thread*)
                       (pg::receipt-witness-phase witness) phase
                       (pg::receipt-witness-journal witness) (list :geometry geometry))
                 (ok (handler-case
                         (progn
                           (if (eq operation :sync)
                               (pg::physical-reseed-follow-receipt-sync witness :inode :root :after-inode :after-root)
                               (pg::physical-reseed-follow-receipt-transition witness operation))
                           nil)
                       (error (condition)
                         (search "cannot claim" (princ-to-string condition))))))
               (ok (zerop calls)))
             (setf (pg::retirement-startup-uncertain-p owner) t
                   (pg::retirement-startup-busy-p owner) t
                   (pg::receipt-witness-active-p witness) t
                   (pg::receipt-witness-thread witness) sb-thread:*current-thread*
                   (pg::receipt-witness-phase witness) :alias-durable
                   (pg::receipt-witness-journal witness) '(:geometry :alias))
             (ok (eq :unlinking
                     (pg::physical-reseed-follow-receipt-claim witness :alias-durable :unlinking)))
             (ok (handler-case
                     (progn (pg::physical-reseed-follow-receipt-claim witness :alias-durable :unlinking) nil)
                   (error () t)))
             (ok (zerop calls)))
        (dolist (entry originals) (setf (symbol-function (car entry)) (cdr entry))))))
