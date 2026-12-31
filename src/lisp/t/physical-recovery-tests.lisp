;;;; Recovery admission is cluster-owned, independent of mutable backend flags.
(in-package #:pg-physical-tests)

(defun recovery-state-of (function)
  (handler-case (progn (funcall function) nil)
    (pg::pg-error (condition) (pg::pg-error-sqlstate condition))))

(defclass smgr-close-interrupt-test-stream (sb-gray:fundamental-binary-input-stream)
  ((file :initarg :file :reader smgr-close-interrupt-test-file)
   (hook :initarg :hook :reader smgr-close-interrupt-test-hook)))

(defmethod close ((stream smgr-close-interrupt-test-stream) &key abort)
  (unwind-protect
       (funcall (smgr-close-interrupt-test-hook stream))
    (close (smgr-close-interrupt-test-file stream) :abort abort)
    (call-next-method)))

(deftest btree-buffer-rejects-the-retired-type-byte
    (with-physical-store-directory (root)
      (let ((pg::*pgdata* root)
            (pg::*relation-streams* (make-hash-table :test #'equal))
            (pg::*wal-page-cache* (make-hash-table :test #'equal))
            (pg::*wal-ready* nil)
            (pg::*backend* (pg::make-backend))
            (pg::*wal-control-metadata* nil))
        (ensure-directories-exist (pg::relation-file-path 900))
        (unwind-protect
             (progn
               (pg::btree-init 900)
               (let ((page (pg::buf-read 900 0)))
                 (ok (= pg::+btree-page-meta+ (pg::btree-page-type page)))
                 (pg::page-set-u16 page pg::+pd-checksum-off+ (pg::btree-page-type page))
                 (pg::page-set-u16 page pg::+pd-flags-off+ 0)
                 (pg::smgr-write 900 0 page)
                 (ok (equal "XX001" (recovery-state-of (lambda () (pg::btree-read-meta 900)))))
                 (ok (equalp page (pg::smgr-read 900 0)))))
          (pg::smgr-close-all)))))

(deftest relation-cache-registers-an-open-before-delivering-a-queued-interrupt
    (dolist (fork '(:main :visibility))
      (with-physical-store-directory (root)
        (let* ((pg::*pgdata* root)
               (pg::*relation-streams* (make-hash-table :test #'equal))
               (original (symbol-function 'pg::open-relation-file))
               (opened nil) (calls 0)
               (path (pg::relation-file-path 900 fork))
               (bytes (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(1 2 3))))
          (pg::wal-atomic-write-bytes path bytes)
          (unwind-protect
               (progn
                 (setf (symbol-function 'pg::open-relation-file)
                       (lambda (pathname &rest options)
                         (setf opened (apply original pathname options))
                         (incf calls)
                         (sb-thread:interrupt-thread
                          sb-thread:*current-thread*
                          (lambda () (error "injected relation-cache handoff")))
                         opened))
                 (ok (eq :cut
                         (handler-case
                             (pg::with-smgr-fork (file 900 fork)
                               (pg::smgr-open-fork file)
                               :unexpected)
                           (error (condition)
                             (when (search "injected relation-cache handoff" (princ-to-string condition))
                               :cut)))))
                 (setf (symbol-function 'pg::open-relation-file) original)
                 (ok (= calls 1))
                 (ok (eq opened (pg::smgr-fork-stream (gethash (list 900 fork) pg::*relation-streams*))))
                 (ok (= 1 (hash-table-count pg::*relation-streams*)))
                 (ok (and opened (open-stream-p opened)))
                 (ok (eq opened
                         (pg::with-smgr-fork (file 900 fork) (pg::smgr-open-fork file))))
                 (ok (equalp bytes (lineage-test-bytes path)))
                 (pg::smgr-close-all)
                 (ok (not (open-stream-p opened)))
                 (ok (zerop (hash-table-count pg::*relation-streams*)))
                 (let ((fresh (pg::with-smgr-fork (file 900 fork) (pg::smgr-open-fork file))))
                   (ok (not (eq opened fresh)))
                   (pg::smgr-close-all)
                   (ok (not (open-stream-p fresh))))
                 (ok (equalp bytes (lineage-test-bytes path))))
            (setf (symbol-function 'pg::open-relation-file) original)
            (pg::smgr-close-all)
            (when opened (close opened)))))))

(deftest relation-cache-cleanup-finishes-before-delivering-a-queued-interrupt
    (dolist (kind '(:interrupt :error :normal))
      (testing (symbol-name kind)
               (with-physical-store-directory (root)
                 (let ((pg::*relation-streams* (make-hash-table :test #'equal))
                       (streams nil) (files nil) (calls 0) (tag (gensym "RELATION-CACHE-CLOSE")))
                   (unwind-protect
                        (progn
                          (dotimes (index 3)
                            (let* ((file (open (merge-pathnames (format nil "relation-~d" index) root)
                                               :direction :io :element-type '(unsigned-byte 8)
                                               :if-exists :error :if-does-not-exist :create))
                                   (stream
                                     (make-instance
                                      'smgr-close-interrupt-test-stream :file file
                                      :hook (lambda ()
                                              (when (= 1 (incf calls))
                                                (case kind
                                                  (:interrupt
                                                   (sb-thread:interrupt-thread
                                                    sb-thread:*current-thread* (lambda () (throw tag :cut))))
                                                  (:error (error "injected ordinary close error"))))))))
                              (push file files)
                              (push stream streams)
                              (let ((key (list index :main)))
                                (setf (gethash key pg::*relation-streams*)
                                      (pg::make-smgr-fork :key key :stream stream)))))
                          (ok (eq (if (eq kind :interrupt) :cut :complete)
                                  (catch tag (pg::smgr-close-all) :complete)))
                          (ok (= calls 3))
                          (ok (every (lambda (stream) (not (open-stream-p stream))) streams))
                          (ok (every (lambda (file) (not (open-stream-p file))) files))
                          (ok (zerop (hash-table-count pg::*relation-streams*)))
                          (ok (not (sb-thread:holding-mutex-p pg::*smgr-lock*))))
                     (dolist (file files) (when (open-stream-p file) (close file)))))))))

(defun call-with-streaming-setup-fixture (function)
  (call-with-physical-store-directory
   (lambda (root)
     (let* ((pg::*pgdata* root)
            (pg::*physical-recovery-state*
              (list :phase 1 :system-id 123 :timeline 1 :manifest-digest 77
                    :checkpoint 32 :end 32 :next-xid 50 :required-applied 32 :observed-next-xid 50))
            (pg::*physical-receive-store* nil)
            (pg::*physical-recovery-failed-p* nil)
            (pg::*physical-restartpoint-worker* nil)
            (pg::*physical-follow-runtime* nil)
            (pg::*physical-shutdown-state* nil)
            (pg::*physical-promotion-stopping-p* nil)
            (pg::*shutdown* pg::+no-shutdown+)
            (pg::*swank-listener-enabled-p* nil)
            (pg::*active-snapshots* 0)
            (pg::*backend-registry* (make-hash-table))
            (pg::*last-replay-lsn* 32) (pg::*next-xid* 50)
            (pg::*physical-replay-seen-relfilenodes* (make-hash-table :test #'eql))
            (pg::*physical-recovery-control-test-hook* nil)
            (pg::*clog-stream* nil))
       (pg::wal-atomic-write-bytes (pg::clog-path) (empty-octets))
       (pg::wal-atomic-write-bytes
        (pg::physical-recovery-control-path)
        (pg::physical-recovery-control-image 1 123 1 77 32 32 50))
       (let ((previous (open (pg::clog-path) :element-type '(unsigned-byte 8))))
         (setf pg::*clog-stream* previous)
         (unwind-protect (funcall function root previous)
           (when pg::*physical-receive-store* (pg::physical-store-close pg::*physical-receive-store*))
           (when pg::*clog-stream* (close pg::*clog-stream*))
           (when (open-stream-p previous) (close previous))))))))

(deftest streaming-setup-closes-interrupted-receive-store-handoffs
    (dolist (boundary '(pg::physical-store-open pg::physical-recovery-open-receive-store))
      (dolist (kind '(:error :throw :interrupt))
        (testing (format nil "~s ~s" boundary kind)
                 (call-with-streaming-setup-fixture
                  (lambda (root previous)
                    (let ((original (symbol-function boundary))
                          (start (symbol-function 'pg::physical-restartpoint-start-worker))
                          (opened nil) (calls 0) (workers 0)
                          (before (lineage-test-bytes (pg::physical-recovery-control-path root)))
                          (tag (gensym "STREAMING-HANDOFF")))
                      (unwind-protect
                           (progn
                             (setf (symbol-function boundary)
                                   (lambda (&rest arguments)
                                     (setf opened (apply original arguments))
                                     (incf calls)
                                     (ecase kind
                                       (:error (error "injected streaming handoff"))
                                       (:throw (throw tag :cut))
                                       (:interrupt
                                        (sb-thread:interrupt-thread
                                         sb-thread:*current-thread*
                                         (lambda () (error "injected streaming handoff"))))))
                                   (symbol-function 'pg::physical-restartpoint-start-worker)
                                   (lambda ()
                                     (incf workers)
                                     (assert (sb-thread:holding-mutex-p pg::*reload-run-lock*))
                                     (assert (eq pg::*live-operation-quiescence-owner-thread* sb-thread:*current-thread*))
                                     (assert (= 2 (getf pg::*physical-recovery-state* :phase)))
                                     (assert (pg::physical-store-check-held-lock pg::*physical-receive-store*))))
                             (ok (eq :cut
                                     (catch tag
                                       (handler-case (pg::physical-recovery-enable-streaming)
                                         (error (condition)
                                           (when (search "injected streaming handoff" (princ-to-string condition))
                                             :cut))))))
                             (setf (symbol-function boundary) original)
                             (ok (= calls 1))
                             (ok (zerop workers))
                             (ok (and opened (pg::physical-store-closed-p opened)))
                             (ok (and opened (not (open-stream-p (pg::physical-store-lock-stream opened)))))
                             (ok (null pg::*physical-receive-store*))
                             (ok (not pg::*physical-recovery-failed-p*))
                             (ok (and (eq previous pg::*clog-stream*) (open-stream-p previous)))
                             (ok (= 1 (getf pg::*physical-recovery-state* :phase)))
                             (ok (equalp before (lineage-test-bytes (pg::physical-recovery-control-path root))))
                             (ok (handler-case
                                     (let ((fresh (pg::physical-recovery-open-receive-store)))
                                       (unwind-protect (pg::physical-store-check-held-lock fresh)
                                         (pg::physical-store-close fresh)))
                                   (error () nil)))
                             (when opened (pg::physical-store-close opened))
                             (ok (= 2 (pg::physical-recovery-enable-streaming)))
                             (ok (= workers 1))
                             (ok (and pg::*physical-receive-store*
                                      (pg::physical-store-check-held-lock pg::*physical-receive-store*)))
                             (ok (and (not (eq previous pg::*clog-stream*))
                                      (open-stream-p pg::*clog-stream*) (not (open-stream-p previous)))))
                        (setf (symbol-function boundary) original
                              (symbol-function 'pg::physical-restartpoint-start-worker) start)
                        (when opened (pg::physical-store-close opened))))))))))

(defun check-streaming-setup-transition-cut (boundary kind)
  (call-with-streaming-setup-fixture
   (lambda (root previous)
     (let ((original-open (symbol-function 'pg::physical-store-open))
           (original-clog (symbol-function 'pg::physical-recovery-open-clog-redo))
           (original-reset (symbol-function 'pg::physical-recovery-reset-replay-history))
           (original-close (symbol-function 'pg::physical-store-close))
           (original-start (symbol-function 'pg::physical-restartpoint-start-worker))
           (opened nil) (replacement nil) (cuts 0) (workers 0)
           (tag (gensym "STREAMING-TRANSITION")))
       (labels ((inject ()
                  (incf cuts)
                  (ecase kind
                    (:error (error "injected streaming transition"))
                    (:throw (throw tag :cut))
                    (:interrupt
                     (sb-thread:interrupt-thread
                      sb-thread:*current-thread*
                      (lambda () (error "injected streaming transition")))))))
         (unwind-protect
              (let ((pg::*physical-recovery-control-test-hook*
                      (lambda (point state)
                        (declare (ignore state))
                        (when (or (and (eq boundary :save-before) (eq point :before-write))
                                  (and (eq boundary :save-after) (eq point :after-write)))
                          (inject)))))
                (setf (symbol-function 'pg::physical-store-open)
                      (lambda (&rest arguments) (setf opened (apply original-open arguments)))
                      (symbol-function 'pg::physical-recovery-open-clog-redo)
                      (lambda ()
                        (funcall original-clog)
                        (setf replacement pg::*clog-stream*)
                        (case boundary
                          (:clog-return (inject))
                          (:cleanup (error "injected streaming transition"))))
                      (symbol-function 'pg::physical-recovery-reset-replay-history)
                      (lambda ()
                        (funcall original-reset)
                        (when (eq boundary :reset) (inject)))
                      (symbol-function 'pg::physical-store-close)
                      (lambda (store)
                        (funcall original-close store)
                        (when (and (eq boundary :cleanup) (eq store opened)) (inject)))
                      (symbol-function 'pg::physical-restartpoint-start-worker)
                      (lambda ()
                        (incf workers)
                        (assert (sb-thread:holding-mutex-p pg::*reload-run-lock*))
                        (assert (eq pg::*live-operation-quiescence-owner-thread* sb-thread:*current-thread*))
                        (assert (= 2 (getf pg::*physical-recovery-state* :phase)))
                        (assert (eq opened pg::*physical-receive-store*))
                        (assert (pg::physical-store-check-held-lock opened))
                        (when (eq boundary :worker) (inject))))
                (ok (eq (if (eq boundary :success) 2 :cut)
                        (catch tag
                          (handler-case (pg::physical-recovery-enable-streaming)
                            (error (condition)
                              (when (search "injected streaming transition" (princ-to-string condition))
                                :cut))))))
                (ok (= cuts (if (eq boundary :success) 0 1)))
                (ok (and opened replacement))
                (ok (not (open-stream-p previous)))
                (if (member boundary '(:worker :success))
                    (progn
                      (ok (= workers 1))
                      (ok (not pg::*physical-recovery-failed-p*))
                      (ok (eq opened pg::*physical-receive-store*))
                      (ok (pg::physical-store-check-held-lock opened))
                      (ok (eq replacement pg::*clog-stream*))
                      (ok (open-stream-p replacement))
                      (ok (= 2 (getf pg::*physical-recovery-state* :phase)))
                      (ok (= 2 (getf (pg::physical-recovery-read-control root) :phase))))
                    (progn
                      (ok (zerop workers))
                      (ok pg::*physical-recovery-failed-p*)
                      (ok (pg::physical-store-closed-p opened))
                      (ok (not (open-stream-p (pg::physical-store-lock-stream opened))))
                      (ok (not (open-stream-p replacement)))
                      (ok (null pg::*physical-receive-store*))
                      (ok (null pg::*clog-stream*))
                      (ok (pg::recovery-in-progress-p))
                      (ok (equal "57P03" (recovery-state-of #'pg::check-recovery-available)))
                      (ok (= (if (member boundary '(:save-after :reset)) 2 1)
                             (getf (pg::physical-recovery-read-control root) :phase))))))
           (setf (symbol-function 'pg::physical-store-open) original-open
                 (symbol-function 'pg::physical-recovery-open-clog-redo) original-clog
                 (symbol-function 'pg::physical-recovery-reset-replay-history) original-reset
                 (symbol-function 'pg::physical-store-close) original-close
                 (symbol-function 'pg::physical-restartpoint-start-worker) original-start)
           (when opened (funcall original-close opened))
           (when (and replacement (open-stream-p replacement)) (close replacement))))))))

(deftest streaming-setup-fences-partial-clog-transitions-and-cleans-resources
    (dolist (boundary '(:clog-return :save-before :save-after :reset :cleanup))
      (dolist (kind '(:error :throw :interrupt))
        (testing (format nil "~s ~s" boundary kind)
                 (check-streaming-setup-transition-cut boundary kind)))))

(deftest streaming-setup-retains-published-resources-after-worker-start-failure
    (dolist (kind '(:error :throw :interrupt))
      (testing (symbol-name kind)
               (check-streaming-setup-transition-cut :worker kind)))
  (check-streaming-setup-transition-cut :success :error))

(defun sample-recovery-manifest ()
  (list :version 3 :system-id 123 :cluster-identity "fixture#identity" :timeline 1
        :checkpoint 32 :checkpoint-start 0 :end 32 :next-xid 3 :source-pin "copy"
        :files (list (list "PG_VERSION" 3 9)) :auth-policy-required 1 :checksum-intent 0))

(defun write-recovery-manifest-text (root text)
  (pg::wal-atomic-write-bytes
   (merge-pathnames "physical-backup.manifest" root)
   (pg::string->bytes
    (format nil "PGPHYSICALBACKUP1 ~8,'0X~%~a~%" (pg::wal-crc32 (pg::string->bytes text)) text))))

(defun pglz-corruption-rejected-p (function)
  (handler-case (progn (funcall function) nil)
    (pg::pg-error (condition) (string= (pg::pg-error-sqlstate condition) "XX001"))))

(cl-spec:defproperty pglz-compressed-roundtrip-and-streamed-slices
    ((size (range integer 32 8192))
     (period (range integer 1 4))
     (seed-byte (range integer 0 255))
     (start-seed (range integer 0 8192))
     (length-seed (range integer 0 8192)))
  (:about pg::pglz-compress pg::pglz-decompress pg::pglz-decompress-slice)
  (:trials (:normal 200))
  (let* ((data (make-array size :element-type '(unsigned-byte 8)))
         (start (mod start-seed (1+ size)))
         (length (mod length-seed (1+ (- size start)))))
    (dotimes (i size)
      (setf (aref data i) (mod (+ seed-byte (mod i period)) 256)))
    (let* ((compressed (pg::pglz-compress data))
           (decode (lambda (stream)
                     (pg::pglz-decompress-slice size start length (length stream)
                                                (lambda (consume)
                                                  (loop for byte across stream do (funcall consume byte)))))))
      (and compressed
           (equalp data (pg::pglz-decompress compressed size))
           (equalp (subseq data start (+ start length)) (funcall decode compressed))
           (pglz-corruption-rejected-p (lambda () (funcall decode (subseq compressed 0 (1- (length compressed))))))
           (pglz-corruption-rejected-p (lambda () (funcall decode
                                                           (concatenate '(vector (unsigned-byte 8)) compressed #(0)))))))))

(deftest generated-pglz-roundtrip-and-slices
    (let ((result (cl-spec:result-data
                   (cl-spec:run-property 'pglz-compressed-roundtrip-and-streamed-slices :seed 42))))
      (ok (eq :passed (getf result :status)) (format nil "~s" result))))

(deftest recovery-manifest-is-literal-and-checksummed
    (with-physical-store-directory (root)
      (let* ((manifest (sample-recovery-manifest))
             (text (with-standard-io-syntax (prin1-to-string manifest))))
        (write-recovery-manifest-text root text)
        (ok (equal manifest (pg::recovery-read-manifest root)))
        (ok (equal manifest (pg::recovery-check-manifest-schema manifest))))
      (dolist (text '("#.(error \"reader evaluation\")" "#1=(#1#)" "'(:version 1)"
                      "(A . B)" "(((((((((((((((((1)))))))))))))))))"))
        (write-recovery-manifest-text root text)
        (ok (intake-fails-p (lambda () (pg::recovery-read-manifest root)))))
      (write-recovery-manifest-text root "(:version 1)")
      (with-open-file (stream (merge-pathnames "physical-backup.manifest" root)
                              :direction :io :if-exists :overwrite :element-type '(unsigned-byte 8))
        (file-position stream 18)
        (write-byte (char-code #\Z) stream))
      (ok (intake-fails-p (lambda () (pg::recovery-read-manifest root))))))

(deftest recovery-manifest-v3-preserves-exhausted-actual-next-xid
    (with-physical-store-directory (root)
      (let* ((manifest (list :version 3 :system-id 123 :cluster-identity "fixture#identity"
                             :timeline 1 :checkpoint 152 :checkpoint-start 32 :end 152
                             :next-xid 18446744073709551616 :source-pin "copy"
                             :files '(("PG_VERSION" 3 9)) :auth-policy-required 1 :checksum-intent 0))
             (text (pg::physical-bootstrap-manifest-text manifest)))
        (write-recovery-manifest-text root text)
        (ok (equal manifest (pg::recovery-check-manifest-schema
                             (pg::recovery-read-manifest root))))
        (setf (getf manifest :files) '(("pg_wal/0000000000000000.wal" 152 9)))
        (write-recovery-manifest-text root (pg::physical-bootstrap-manifest-text manifest))
        (ok (handler-case
                (progn
                  (pg::recovery-check-manifest-schema (pg::recovery-read-manifest root))
                  nil)
              (error (condition)
                (search "invalid or duplicate physical recovery file entry"
                        (princ-to-string condition)))))
        (setf (getf manifest :files) '(("PG_VERSION" 3 9))
              (getf manifest :version) 2)
        (ok (intake-fails-p (lambda () (pg::recovery-check-manifest-schema manifest)))))))

(cl-spec:defproperty recovery-manifest-dynamic-strings-roundtrip
    ((value (range integer 0 1000000)) (kind (range integer 0 3)))
  (:about pg::physical-bootstrap-manifest-text pg::recovery-parse-manifest-text)
  (:trials (:normal 200))
  (let ((manifest (sample-recovery-manifest)))
    (setf (getf manifest :cluster-identity)
          (format nil "~a-~d" (nth kind '("identity" "ą€😀" "quoted\"identity" "#.literal")) value))
    (equal manifest
           (pg::recovery-parse-manifest-text
            (pg::physical-bootstrap-manifest-text manifest)))))

(deftest generated-recovery-manifest-roundtrip
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'recovery-manifest-dynamic-strings-roundtrip :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest recovery-file-entries-reject-traversal-and-duplicates
    (dolist (name '("../pg_control" "/tmp/file" "base/../pg_control" "base/1.tmp"
                    "base/*" "global/unknown" "pg_wal/../../file" "pg_wal/0000000000000000.wal"))
      (ok (not (pg::recovery-manifest-path-p name))))
  (dolist (name '("base/16384" "base/16384.vm" "PG_VERSION" "pg_wal/000000010000000000000000.wal"))
    (ok (pg::recovery-manifest-path-p name)))
  (let ((manifest (sample-recovery-manifest)))
    (setf (getf manifest :files) '(("PG_VERSION" 3 9) ("PG_VERSION" 3 9)))
    (ok (intake-fails-p (lambda () (pg::recovery-check-manifest-schema manifest)))))
  (let ((manifest (sample-recovery-manifest)))
    (setf (getf manifest :end) 64)
    (ok (intake-fails-p (lambda () (pg::recovery-check-manifest-schema manifest))))))

(deftest recovery-write-guards-ignore-session-read-write
    (let* ((pg::*physical-recovery-state* (sample-recovery-manifest))
           (pg::*backend* (pg::make-backend)))
      (setf (pg::backend-read-only pg::*backend*) nil)
      (dolist (function (list (lambda () (pg::assign-xid))
                              (lambda () (pg::save-catalog))
                              (lambda () (pg::sequence-nextval "s"))
                              (lambda () (pg::sequence-setval "s" 5))))
        (ok (equal "25006" (recovery-state-of function))))
      (dolist (type '(:insert :update :delete :truncate :create-table :create-sequence
                      :alter-sequence :drop-sequence :create-publication :alter-publication
                      :drop-publication :vacuum :analyze :apply-logical-event))
        (ok (equal "25006"
                   (recovery-state-of (lambda () (pg::recovery-check-statement (list :type type)))))))
      (ok (null (recovery-state-of
                 (lambda () (pg::recovery-check-statement (list :type :select))))))
      (ok (equal "0A000"
                 (recovery-state-of (lambda () (pg::command-begin nil '(:type :begin :read-only nil))))))))

(deftest recovery-failed-transactions-keep-error-precedence
    (let* ((pg::*physical-recovery-state* (sample-recovery-manifest))
           (pg::*backend* (pg::make-backend :state :aborted)))
      (ok (equal "25P02" (recovery-state-of
                          (lambda () (pg::execute-statement nil '(:type :insert))))))
      (ok (equal "25P02"
                 (recovery-state-of
                  (lambda () (pg::validate-replication-command-context
                              (pg::make-logical-replication-command :type :create))))))))

(deftest recovery-wal-functions-distinguish-base-and-receiver
    (let ((pg::*physical-recovery-state* (sample-recovery-manifest))
          (pg::*last-replay-lsn* 32)
          (pg::*last-replay-xact-timestamp* 0))
      (ok (pg::eval-func "pg_is_in_recovery" nil))
      (ok (= 32 (pg::eval-func "pg_last_wal_replay_lsn" nil)))
      (ok (eq pg::+null+ (pg::eval-func "pg_last_wal_receive_lsn" nil)))
      (ok (eq pg::+null+ (pg::eval-func "pg_last_xact_replay_timestamp" nil)))
      (setf pg::*last-replay-xact-timestamp* 123)
      (ok (= 123 (pg::eval-func "pg_last_xact_replay_timestamp" nil)))
      (dolist (name '("pg_current_wal_lsn" "pg_current_wal_insert_lsn" "pg_current_wal_flush_lsn"))
        (ok (equal "55000" (recovery-state-of (lambda () (pg::eval-func name nil)))))))
  (let ((pg::*physical-recovery-state* nil)
        (pg::*wal-end-lsn* 64)
        (pg::*wal-output-stream* nil)
        (pg::*wal-explicit-write-frontier* nil)
        (pg::*wal-durable-lsn* 32))
    (ok (= 64 (pg::eval-func "pg_current_wal_insert_lsn" nil)))
    (ok (= 32 (pg::eval-func "pg_current_wal_lsn" nil)))
    (ok (= 32 (pg::eval-func "pg_current_wal_flush_lsn" nil)))))

(deftest wal-lsn-difference-preserves-unsigned-range-and-numeric-type
    (let* ((expression (pg::analyze-function-expression
                        '(:func "pg_wal_lsn_diff"
                          ((:const "FFFFFFFF/FFFFFFFF" :type :text :typmod -1)
                           (:const "0/0" :type :text :typmod -1))) nil))
           (value (pg::eval-expr expression nil)))
      (ok (eq :numeric (pg::expr-type expression)))
      (ok (= 1700 (pg::type-oid :numeric)))
      (ok (equal "numeric" (pg::typed-arg-name expression)))
      (ok (equal "pg_lsn" (pg::typed-arg-name '(:const 0 :type :pg-lsn))))
      (ok (= #xffffffffffffffff value))
      (ok (equal "18446744073709551615" (pg::value->text value :numeric)))
      (ok (equal "22003" (recovery-state-of
                          (lambda () (pg::sql-cast-value value :numeric :int8 -1)))))
      (ok (= pg::+int8-max+ (pg::sql-cast-value pg::+int8-max+ :numeric :int8 -1)))
      (ok (= pg::+int8-min+ (pg::sql-cast-value pg::+int8-min+ :numeric :int8 -1)))
      (ok (equal "22003" (recovery-state-of
                          (lambda () (pg::sql-cast-value (1- pg::+int8-min+) :numeric :int8 -1)))))
      (ok (eq pg::+null+ (pg::eval-func "pg_wal_lsn_diff" (list pg::+null+ 1))))))

(cl-spec:defproperty wal-lsn-difference-is-exact-and-antisymmetric
    ((left (range integer 0 18446744073709551615))
     (right (range integer 0 18446744073709551615)))
  (:about pg::sql-wal-lsn-diff)
  (:trials (:normal 200))
  (let ((difference (pg::sql-wal-lsn-diff left right)))
    (and (= left (+ right difference))
         (= difference (- (pg::sql-wal-lsn-diff right left))))))

(deftest generated-wal-lsn-difference
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'wal-lsn-difference-is-exact-and-antisymmetric :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest replay-pause-controls-require-recovery
    (let ((pg::*physical-recovery-state* nil)
          (pg::*physical-recovery-failed-p* nil))
      (dolist (name '("pg_wal_replay_pause" "pg_wal_replay_resume"
                      "pg_is_wal_replay_paused" "pg_get_wal_replay_pause_state"))
        (ok (equal "55000" (recovery-state-of
                            (lambda () (pg::eval-func name nil))))))))

(deftest replay-pause-controls-preserve-progress-and-void-type
    (let ((pg::*physical-recovery-state* (sample-recovery-manifest))
          (pg::*physical-recovery-failed-p* nil)
          (pg::*physical-replay-paused-p* nil)
          (pg::*last-replay-lsn* 32))
      (ok (equal "not paused" (pg::eval-func "pg_get_wal_replay_pause_state" nil)))
      (ok (equal "" (pg::eval-func "pg_wal_replay_pause" nil)))
      (ok (pg::eval-func "pg_is_wal_replay_paused" nil))
      (ok (equal "paused" (pg::eval-func "pg_get_wal_replay_pause_state" nil)))
      (ok (= 32 pg::*last-replay-lsn*))
      (ok (equal "" (pg::eval-func "pg_wal_replay_pause" nil)))
      (ok (equal "" (pg::eval-func "pg_wal_replay_resume" nil)))
      (ok (not (pg::eval-func "pg_is_wal_replay_paused" nil)))
      (ok (= 2278 (pg::type-oid :void)))
      (ok (equal "" (pg::value->text "" :void)))
      (dolist (name '("pg_wal_replay_pause" "pg_wal_replay_resume"))
        (ok (eq :void (pg::expr-type
                       (pg::analyze-function-expression (list :func name nil) nil)))))
      (setf pg::*physical-recovery-failed-p* t)
      (ok (equal "57P03" (recovery-state-of
                          (lambda () (pg::eval-func "pg_wal_replay_resume" nil)))))))

(deftest recovery-control-persists-role-and-detects-corruption
    (with-physical-store-directory (root)
      (let ((bytes (pg::physical-recovery-control-image 1 123 1 456 32 32 1003))
            (pg::*pgdata* root)
            (pg::*physical-recovery-state* nil))
        (pg::wal-atomic-write-bytes (pg::physical-recovery-control-path root) bytes)
        (let ((control (pg::physical-recovery-read-control root)))
          (ok (= 1 (getf control :phase)))
          (ok (= 456 (getf control :manifest-digest)))
          (ok (= 1003 (getf control :next-xid))))
        ;; The durable role alone must prevent fallback to writable startup.
        (ok (intake-fails-p #'pg::physical-bootstrap-check-startup))
        (setf (aref bytes 16) (logxor 1 (aref bytes 16)))
        (pg::wal-atomic-write-bytes (pg::physical-recovery-control-path root) bytes)
        (ok (intake-fails-p (lambda () (pg::physical-recovery-read-control root)))))))

(deftest streaming-recovery-control-keeps-base-and-applied-distinct
    (with-physical-store-directory (root)
      (pg::wal-atomic-write-bytes
       (pg::physical-recovery-control-path root)
       (pg::physical-recovery-control-image 2 123 1 456 32 96 1004))
      (let ((control (pg::physical-recovery-read-control root)))
        (ok (= 2 (getf control :phase)))
        (ok (= 32 (getf control :checkpoint)))
        (ok (= 96 (getf control :applied)))
        (ok (= 1004 (getf control :next-xid))))
      (ok (intake-fails-p
           (lambda () (pg::physical-recovery-control-image 1 123 1 456 32 96 1004))))
      (ok (intake-fails-p
           (lambda () (pg::physical-recovery-control-image 2 123 1 456 96 32 1004))))))

(deftest failed-streaming-recovery-does-not-admit-sql
    (let ((pg::*physical-recovery-state* (sample-recovery-manifest))
          (pg::*physical-recovery-failed-p* t))
      (ok (equal "57P03" (recovery-state-of
                          (lambda () (pg::recovery-check-statement '(:type :select))))))))

(deftest streaming-recovery-defers-for-idle-transactions
    (let ((pg::*active-snapshots* 0)
          (pg::*backend-registry* (make-hash-table)))
      (let ((backend (pg::make-backend :state :in-progress)))
        (setf (gethash 1 pg::*backend-registry*) backend)
        (ok (pg::physical-recovery-reader-conflict-p))
        (setf (pg::backend-state backend) :idle)
        (ok (not (pg::physical-recovery-reader-conflict-p)))
        (let ((pg::*active-snapshots* 1))
          (ok (pg::physical-recovery-reader-conflict-p))))))

(deftest streaming-replay-observes-full-xids-and-reset-boundaries
    (let* ((cycle pg::+xid-cycle+)
           (record (pg::make-wal-record :type pg::+wal-record-commit+ :xid (1- cycle))))
      (ok (= (+ cycle 3) (pg::physical-replay-observed-next-xid record 3)))
      (setf (pg::wal-record-xid record) (+ cycle 42))
      (ok (= (+ cycle 43) (pg::physical-replay-observed-next-xid record 3)))
      (ok (= (+ cycle 1003) (pg::physical-replay-observed-next-xid record (+ cycle 1003))))
      (let ((payload (make-array 8 :element-type '(unsigned-byte 8))))
        (pg::wal-set-u64 payload 0 (+ cycle 3))
        (setf (pg::wal-record-type record) pg::+wal-record-clog-reset+
              (pg::wal-record-xid record) 0
              (pg::wal-record-payload record) payload)
        ;; A reset boundary is already NEXT, not an allocated transaction.
        (ok (= (+ cycle 3) (pg::physical-replay-observed-next-xid record 3))))
      (let* ((lsn 16384)
             (image (pg::make-wal-page-image :relfilenode 900 :block 0
                                             :page (pg::page-init (pg::make-page))
                                             :xids (list (+ cycle 42))))
             (payload (pg::wal-encode-page-images (list image) lsn))
             (start (- lsn pg::+wal-header-size+ (length payload)))
             (wire (pg::wal-encode-record pg::+wal-record-pages+ 0 start payload))
             (page-record (pg::wal-decode-record wire start)))
        (ok (= (+ cycle 43) (pg::physical-replay-observed-next-xid page-record 3))))))

(deftest streaming-catalog-creates-new-empty-heaps-without-masking-loss
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*physical-recovery-state* (list :files nil))
             (pg::*physical-replay-seen-relfilenodes* (make-hash-table :test #'eql))
             (pg::*physical-replay-restarting-p* nil)
             (catalog (pg::make-catalog))
             (database (pg::make-database :name "postgres"))
             (table (pg::make-pg-class :oid 900 :relfilenode 900 :name "empty")))
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (setf (gethash "postgres" (pg::catalog-databases catalog)) database
              (gethash "empty" (pg::database-tables database)) table)
        (unwind-protect
             (progn
               (pg::physical-replay-create-heap-forks catalog)
               (ok (probe-file (pg::relation-file-path 900)))
               (with-open-file (stream (pg::relation-file-path 900))
                 (ok (zerop (file-length stream))))
               (pg::smgr-forget 900 :delete t)
               (ok (intake-fails-p
                    (lambda () (pg::physical-replay-create-heap-forks catalog))))
               (ok (not (probe-file (pg::relation-file-path 900)))))
          (pg::smgr-close-all)))))

(deftest streaming-catalog-replays-toast-heap-without-masking-loss
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*physical-recovery-state* (list :files nil))
             (pg::*physical-replay-seen-relfilenodes* (make-hash-table :test #'eql))
             (pg::*physical-replay-restarting-p* nil)
             (catalog (pg::make-catalog))
             (database (pg::make-database :name "postgres"))
             (toast (pg::make-pg-toast :oid 901 :relfilenode 901 :index-oid 902
                                       :index-relfilenode 902 :relfrozenxid 3))
             (table (pg::make-pg-class :oid 900 :relfilenode 900 :name "parent" :toast toast)))
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (setf (gethash "postgres" (pg::catalog-databases catalog)) database
              (gethash "parent" (pg::database-tables database)) table)
        (unwind-protect
             (progn
               (pg::physical-replay-create-heap-forks catalog)
               (ok (probe-file (pg::relation-file-path 900)))
               (ok (probe-file (pg::relation-file-path 901)))
               (ok (not (probe-file (pg::relation-file-path 902))))
               (pg::smgr-forget 901 :delete t)
               (ok (intake-fails-p
                    (lambda () (pg::physical-replay-create-heap-forks catalog))))
               (ok (not (probe-file (pg::relation-file-path 901)))))
          (pg::smgr-close-all)))))

(deftest catalog-orphan-cleanup-retains-toast-storage
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*catalog* (pg::make-catalog))
             (database (pg::make-database :name "postgres"))
             (toast (pg::make-pg-toast :oid 901 :relfilenode 901 :index-oid 902
                                       :index-relfilenode 902 :relfrozenxid 3))
             (table (pg::make-pg-class :oid 900 :relfilenode 900 :name "parent" :toast toast)))
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) database
              (gethash "parent" (pg::database-tables database)) table)
        (unwind-protect
             (progn
               (dolist (node '(900 901 902 903)) (pg::smgr-create node))
               (dolist (node '(901 903))
                 (with-open-file (stream (pg::relation-file-path node :visibility)
                                         :direction :output :if-does-not-exist :create)
                   (declare (ignorable stream))))
               (pg::catalog-remove-orphan-relations)
               (dolist (node '(900 901 902))
                 (ok (probe-file (pg::relation-file-path node))))
               (ok (probe-file (pg::relation-file-path 901 :visibility)))
               (ok (not (probe-file (pg::relation-file-path 903))))
               (ok (not (probe-file (pg::relation-file-path 903 :visibility)))))
          (pg::smgr-close-all)))))

(deftest create-table-initializes-owned-toast-storage
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*wal-page-cache* (make-hash-table :test #'equal))
             (pg::*wal-ready* nil)
             (pg::*catalog* (pg::make-catalog))
             (pg::*backend* (pg::make-backend))
             (database (pg::make-database :name "postgres")))
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) database)
        (ensure-directories-exist (pg::catalog-path))
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (unwind-protect
             (let* ((table (pg::create-table* database "big"
                                              (list (list :name "n" :type :numeric :typmod -1))))
                    (toast (pg::pg-class-toast table))
                    (small (pg::create-table* database "small"
                                              (list (list :name "n" :type :int4 :typmod -1)))))
               (ok toast)
               (ok (not (pg::pg-class-toast small)))
               (ok (probe-file (pg::relation-file-path (pg::pg-toast-relfilenode toast))))
               (ok (= 2 (pg::buf-nblocks (pg::pg-toast-index-relfilenode toast))))
               (pg::save-catalog)
               (let* ((restored (pg::load-catalog))
                      (db (gethash "postgres" (pg::catalog-databases restored)))
                      (saved (gethash "big" (pg::database-tables db))))
                 (ok (equalp toast (pg::pg-class-toast saved)))))
          (pg::smgr-close-all)))))

(deftest toast-fetch-slices-validate-selected-chunks
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*wal-page-cache* (make-hash-table :test #'equal))
             (pg::*wal-ready* nil)
             (pg::*clog-stream* nil)
             (pg::*active-xids* nil)
             (pg::*catalog* (pg::make-catalog))
             (pg::*backend* (pg::make-backend))
             (database (pg::make-database :name "postgres"))
             (snapshot (pg::make-snapshot-struct :xmin 3 :xmax 50 :xip nil :curcid 0))
             (registration (pg::make-snapshot-registration))
             (bytes (make-array 5000 :element-type '(unsigned-byte 8)
                                     :initial-contents (loop for i below 5000 collect (mod i 251))))
             (compressible (make-array 6300 :element-type '(unsigned-byte 8))))
        (let ((state 1))
          (dotimes (i 2100)
            (setf state (logand #xffffffff (+ (* state 1664525) 1013904223))
                  (aref compressible i) (if (< i 200) 42 (ldb (byte 8 24) state))
                  (aref compressible (+ i 2100)) (aref compressible i)
                  (aref compressible (+ i 4200)) (aref compressible i))))
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) database)
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (unwind-protect
             (let* ((table (pg::create-table* database "slices" (list (list :name "v" :type :bytea :typmod -1))))
                    (toast (pg::pg-class-toast table))
                    (pointer nil) (compressed nil))
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (setf pointer (pg::toast-store-value-unlocked toast bytes nil 42 0)
                         compressed (pg::toast-store-value-unlocked toast (pg::toast-compress-datum compressible) nil 42 0))))
               (ok (intake-fails-p (lambda () (pg::toast-fetch-value-slice toast pointer snapshot 0 1))))
               (pg::register-active-snapshot snapshot registration)
               (dolist (bounds '((0 1) (1990 30) (4990 30) (5000 20) (9999 2) (0 0)))
                 (let ((start (min (first bounds) (length bytes))))
                   (ok (equalp (subseq bytes start (min (length bytes) (+ start (second bounds))))
                               (pg::toast-fetch-value-slice toast pointer snapshot (first bounds) (second bounds))))))
               (let ((old (symbol-function 'pg::btree-prefix-entries-unlocked)))
                 (unwind-protect
                      (progn
                        (setf (symbol-function 'pg::btree-prefix-entries-unlocked)
                              (lambda (&rest args) (declare (ignore args))
                                (error "full fetch must use the visitor")))
                        (ok (equalp bytes (pg::toast-fetch-value toast pointer snapshot)))
                        (ok (equalp compressible (pg::toast-fetch-value toast compressed snapshot))))
                   (setf (symbol-function 'pg::btree-prefix-entries-unlocked) old)))
               (let ((old (symbol-function 'pg::btree-map-prefix-entries-unlocked)))
                 (unwind-protect
                      (progn
                        (setf (symbol-function 'pg::btree-map-prefix-entries-unlocked)
                              (lambda (node prefix callback)
                                (funcall old node prefix
                                         (lambda (entry)
                                           (funcall callback entry)
                                           (error "interrupted fetch")))))
                        (ok (intake-fails-p (lambda () (pg::toast-fetch-value toast pointer snapshot)))))
                   (setf (symbol-function 'pg::btree-map-prefix-entries-unlocked) old)))
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (ok t))
               (ok (equalp bytes (pg::toast-fetch-value toast pointer snapshot)))
               (ok (nth-value 2 (pg::toast-pointer-storage-size toast compressed)))
               (ok (> (pg::toast-pointer-storage-size toast compressed) pg::+toast-oid-chunk-size+))
               (let ((old (symbol-function 'pg::toast-fetch-value)))
                 (unwind-protect
                      (progn
                        (setf (symbol-function 'pg::toast-fetch-value)
                              (lambda (&rest args) (declare (ignore args))
                                (error "compressed slice must stream")))
                        (ok (equalp (subseq compressible 1900 2100)
                                    (pg::toast-fetch-value-slice toast compressed snapshot 1900 200))))
                   (setf (symbol-function 'pg::toast-fetch-value) old)))
               ;; Cancellation during decompression must release the index lease.
               (let* ((long (make-array 200000 :element-type '(unsigned-byte 8) :initial-element 42))
                      (long-pointer
                        (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                          (pg::with-write-lock
                            (pg::toast-store-value-unlocked toast (pg::toast-compress-datum long) nil 42 0))))
                      (old (symbol-function 'pg::check-for-interrupts))
                      (polls 0))
                 (unwind-protect
                      (progn
                        (setf (symbol-function 'pg::check-for-interrupts)
                              (lambda () (incf polls) (error "cancel slice")))
                        (ok (intake-fails-p
                             (lambda () (pg::toast-fetch-value-slice toast long-pointer snapshot 0 1))))
                        (ok (= polls 1)))
                   (setf (symbol-function 'pg::check-for-interrupts) old))
                 (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                   (ok t))
                 (ok (equalp #(42) (pg::toast-fetch-value-slice toast long-pointer snapshot 0 1))))
               ;; Even after the selected output is complete, an extra indexed
               ;; chunk is corrupt; an empty slice preserves the old fast path.
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (multiple-value-bind (block offset)
                       (pg::heapam-insert (pg::pg-toast-relfilenode toast) pg::*toast-chunk-columns*
                                          (vector (pg::heap-external-varlena-value-id compressed)
                                                  (ceiling (pg::toast-pointer-storage-size toast compressed) pg::+toast-oid-chunk-size+)
                                                  (make-array 1 :element-type '(unsigned-byte 8) :initial-element 0)) 42 0)
                     (pg::btree-insert-unlocked (pg::pg-toast-index-relfilenode toast)
                                                (pg::toast-chunk-key (pg::heap-external-varlena-value-id compressed)
                                                                     (ceiling (pg::toast-pointer-storage-size toast compressed) pg::+toast-oid-chunk-size+))
                                                block offset))))
               (ok (equal "XX001" (recovery-state-of
                                   (lambda () (pg::toast-fetch-value-slice toast compressed snapshot 0 1)))))
               (ok (equalp #() (pg::toast-fetch-value-slice toast compressed snapshot 0 0)))
               (let ((original (symbol-function 'pg::btree-search-unlocked))
                     (calls 0))
                 (unwind-protect
                      (progn
                        (setf (symbol-function 'pg::btree-search-unlocked)
                              (lambda (&rest args) (incf calls) (apply original args)))
                        (ok (equalp (subseq bytes 2000 2020)
                                    (pg::toast-fetch-value-slice toast pointer snapshot 2000 20)))
                        (ok (= calls 1)))
                   (setf (symbol-function 'pg::btree-search-unlocked) original)))
               (let ((leases 0))
                 (ok (equalp (subseq bytes 1900 2100)
                             (pg::toast-fetch-value-slice
                              toast pointer snapshot 1900 200
                              :index-reader (lambda (node thunk)
                                              (incf leases)
                                              (pg::call-with-btree-relation-read-lock node thunk)))))
                 (ok (= leases 1)))
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock (pg::toast-delete-values-unlocked toast (list pointer) 44 0)))
               (ok (equalp (subseq bytes 1900 2100)
                           (pg::toast-fetch-value-slice toast pointer snapshot 1900 200)))
               (let ((missing (pg::copy-heap-external-varlena pointer)))
                 (setf (pg::heap-external-varlena-value-id missing) 999999)
                 (ok (equal "XX001" (recovery-state-of
                                     (lambda () (pg::toast-fetch-value-slice toast missing snapshot 0 1)))))
                 (ok (equal "XX001" (recovery-state-of
                                     (lambda () (pg::toast-fetch-value toast missing snapshot))))))
               (ok (intake-fails-p (lambda () (pg::toast-fetch-value-slice toast pointer snapshot -1 1))))
               (let ((bad (pg::copy-heap-external-varlena pointer)))
                 (incf (pg::heap-external-varlena-relation-id bad))
                 (ok (equal "XX001" (recovery-state-of (lambda () (pg::toast-fetch-value-slice toast bad snapshot 0 1))))))
               ;; A selected chunk with the right key but wrong length is corrupt.
               (let ((malformed (pg::copy-heap-external-varlena pointer)))
                 (setf (pg::heap-external-varlena-value-id malformed) 999998)
                 (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                   (pg::with-write-lock
                     (multiple-value-bind (block offset)
                         (pg::heapam-insert (pg::pg-toast-relfilenode toast) pg::*toast-chunk-columns*
                                            (vector 999998 0 (subseq bytes 0 1)) 42 0)
                       (pg::btree-insert-unlocked (pg::pg-toast-index-relfilenode toast)
                                                  (pg::toast-chunk-key 999998 0) block offset))))
                 (ok (equal "XX001" (recovery-state-of
                                     (lambda () (pg::toast-fetch-value-slice toast malformed snapshot 0 1)))))
                 (ok (equal "XX001" (recovery-state-of
                                     (lambda () (pg::toast-fetch-value toast malformed snapshot))))))
               ;; A matching index key must point to the same chunk identity.
               (let ((wrong (pg::copy-heap-external-varlena pointer)))
                 (setf (pg::heap-external-varlena-value-id wrong) 999996)
                 (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                   (pg::with-write-lock
                     (multiple-value-bind (block offset)
                         (pg::heapam-insert (pg::pg-toast-relfilenode toast) pg::*toast-chunk-columns*
                                            (vector 999997 0 (subseq bytes 0 pg::+toast-oid-chunk-size+)) 42 0)
                       (pg::btree-insert-unlocked (pg::pg-toast-index-relfilenode toast)
                                                  (pg::toast-chunk-key 999996 0) block offset))))
                 (ok (equal "XX001" (recovery-state-of
                                     (lambda () (pg::toast-fetch-value toast wrong snapshot))))))
               ;; An aborted insertion may leave a stale index entry beside the real chunk.
               (pg::clog-init :initialize t)
               (pg::clog-set 43 pg::+clog-aborted+)
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (multiple-value-bind (block offset)
                       (pg::heapam-insert (pg::pg-toast-relfilenode toast) pg::*toast-chunk-columns*
                                          (vector (pg::heap-external-varlena-value-id pointer) 0
                                                  (subseq bytes 0 pg::+toast-oid-chunk-size+)) 43 0)
                     (pg::btree-insert-unlocked (pg::pg-toast-index-relfilenode toast)
                                                (pg::toast-chunk-key (pg::heap-external-varlena-value-id pointer) 0)
                                                block offset)
                     (pg::with-heap-tuple-edit (page at (pg::pg-toast-relfilenode toast) block offset)
                       (pg::page-set-u16 page (+ at pg::+heap-tuple-infomask-off+)
                                         pg::+heap-xmin-invalid+)))))
               (ok (equalp (subseq bytes 0 1)
                           (pg::toast-fetch-value-slice toast pointer snapshot 0 1)))
               (ok (equalp bytes (pg::toast-fetch-value toast pointer snapshot)))
               ;; Duplicate an indexed selected chunk; exact lookup must reject it.
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (multiple-value-bind (block offset)
                       (pg::heapam-insert (pg::pg-toast-relfilenode toast) pg::*toast-chunk-columns*
                                          (vector (pg::heap-external-varlena-value-id pointer) 0
                                                  (subseq bytes 0 pg::+toast-oid-chunk-size+)) 42 0)
                     (pg::btree-insert-unlocked (pg::pg-toast-index-relfilenode toast)
                                                (pg::toast-chunk-key (pg::heap-external-varlena-value-id pointer) 0)
                                                block offset))))
               (ok (equal "XX001" (recovery-state-of (lambda () (pg::toast-fetch-value-slice toast pointer snapshot 0 1)))))
               (ok (equal "XX001" (recovery-state-of (lambda () (pg::toast-fetch-value toast pointer snapshot)))))
               (ok (equalp (subseq bytes 4500 4510)
                           (pg::toast-fetch-value-slice toast pointer snapshot 4500 10))))
          (pg::release-snapshot-registration registration)
          (when pg::*clog-stream* (close pg::*clog-stream*))
          (pg::smgr-close-all)))))

(defun text-slice-test-rows (plan)
  "Register the TOAST heap and index before executing a directly planned SELECT."
  (let ((rows nil))
    (pg::with-registered-select-relations (relations (getf (pg::query-plan-prepared plan) :relations))
      (pg::map-query-plan-rows plan relations (lambda (row) (push (car row) rows))))
    (nreverse rows)))

(deftest toast-text-slices-stream-utf8-and-validate-suffix
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*wal-page-cache* (make-hash-table :test #'equal))
             (pg::*wal-ready* nil) (pg::*clog-stream* nil) (pg::*active-xids* nil)
             (pg::*catalog* (pg::make-catalog)) (pg::*backend* (pg::make-backend))
             (database (pg::make-database :name "postgres"))
             (snapshot (pg::make-snapshot-struct :xmin 3 :xmax 50 :xip nil :curcid 0))
             (registration (pg::make-snapshot-registration))
             (text (concatenate 'string (make-string 1995 :initial-element #\a)
                                "é🙂é€" (make-string 5000 :initial-element #\z)))
             (raw (pg::string->bytes text)))
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) database)
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (unwind-protect
             (let* ((table (pg::create-table* database "text_slice"
                                              (list (list :name "v" :type :text :typmod -1)
                                                    (list :name "b" :type :bytea :typmod -1))))
                    (toast (pg::pg-class-toast table))
                    (plain nil) (compressed nil) (bad nil))
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (setf plain (pg::toast-store-value-unlocked toast raw nil 42 0)
                         compressed (pg::toast-store-value-unlocked toast (pg::toast-compress-datum raw) nil 42 0)
                         bad (pg::toast-store-value-unlocked
                              toast (concatenate '(vector (unsigned-byte 8)) raw
                                                 (make-array 1 :element-type '(unsigned-byte 8) :initial-element #xff))
                              nil 42 0))))
               (pg::register-active-snapshot snapshot registration)
               (ok (nth-value 2 (pg::toast-pointer-storage-size toast compressed)))
               ;; A full-value projection of the same column must retain the
               ;; ordinary fetch path while its substring still returns SQL text.
               (pg::clog-init :initialize t)
               (pg::clog-set 42 pg::+clog-committed+)
               (pg::with-write-lock
                 (pg::heapam-insert (pg::pg-class-relfilenode table)
                                    (pg::pg-class-columns table) (vector plain plain) 42 0))
               (let ((old (symbol-function 'pg::toast-fetch-value)) (calls 0) (rows nil)
                                                                    (pg::*current-snapshot* snapshot))
                 (unwind-protect
                      (progn
                        (setf (symbol-function 'pg::toast-fetch-value)
                              (lambda (&rest args) (incf calls) (apply old args)))
                        (let* ((ast (first (pg::parse-statements
                                            "SELECT substring(v,1996,3), octet_length(v), v FROM text_slice")))
                               (plan (pg::plan-select-query ast)))
                          (setf rows (text-slice-test-rows plan)))
                        (ok (= calls 1))
                        (ok (and (= (length rows) 1)
                                 (string= (aref (first rows) 0) (subseq text 1995 1998))
                                 (= (aref (first rows) 1) (length raw))
                                 (string= (aref (first rows) 2) text))))
                   (setf (symbol-function 'pg::toast-fetch-value) old)))
               (let ((old (symbol-function 'pg::toast-fetch-value)))
                 (unwind-protect
                      (progn
                        (setf (symbol-function 'pg::toast-fetch-value)
                              (lambda (&rest args) (declare (ignore args))
                                (error "text slice must not fetch full value")))
                        (let* ((pg::*current-snapshot* snapshot)
                               (ast (first (pg::parse-statements "SELECT substring(v,1996,3) FROM text_slice")))
                               (plan (pg::plan-select-query ast))
                               (rows (text-slice-test-rows plan)))
                          (ok (and (= (length rows) 1)
                                   (string= (aref (first rows) 0) (subseq text 1995 1998)))))
                        (let* ((pg::*current-snapshot* snapshot)
                               (ast (first (pg::parse-statements
                                            "SELECT octet_length(v), length(v), char_length(v), character_length(v) FROM text_slice")))
                               (plan (pg::plan-select-query ast)) (rows (text-slice-test-rows plan)))
                          (ok (and (= (length rows) 1)
                                   (= (aref (first rows) 0) (length raw))
                                   (every (lambda (i) (= (aref (first rows) i) (length text))) '(1 2 3)))))
                        (let ((old-map (symbol-function 'pg::toast-map-value-octets)))
                          (unwind-protect
                               (progn
                                 (setf (symbol-function 'pg::toast-map-value-octets)
                                       (lambda (&rest args) (declare (ignore args))
                                         (error "byte count must not scan chunks")))
                                 (ok (= (pg::toast-raw-value-size toast compressed snapshot) (length raw)))
                                 (let* ((pg::*current-snapshot* snapshot)
                                        (ast (first (pg::parse-statements "SELECT octet_length(v), length(b), octet_length(b) FROM text_slice")))
                                        (plan (pg::plan-select-query ast)) (rows (text-slice-test-rows plan)))
                                   (ok (every (lambda (i) (= (aref (first rows) i) (length raw))) '(0 1 2)))))
                            (setf (symbol-function 'pg::toast-map-value-octets) old-map)))
                        (dolist (pointer (list plain compressed))
                          (dolist (bounds '((0 0) (1994 6) (1995 1) (1996 1) (1997 2) (7000 100) (0 nil)))
                            (let* ((start (min (first bounds) (length text)))
                                   (count (second bounds))
                                   (end (if count (min (length text) (+ start count)) (length text))))
                              (ok (string= (subseq text start end)
                                           (pg::toast-fetch-text-slice toast pointer snapshot
                                                                       (first bounds) count))))))
                        (let* ((expression '(:func "substr" ((:col 1 :type :text)
                                                             (:const 1996 :type :int4)
                                                             (:const 3 :type :int4)) :type :text))
                               (environment (vector pg::+null+))
                               (pg::*toast-slice-current*
                                 (list (cons expression (list toast plain snapshot environment)))))
                          (ok (string= (subseq text 1995 1998)
                                       (pg::eval-expr expression environment))))
                        ;; Byte length follows pointer metadata even if contents
                        ;; are corrupt; character count validates the full UTF-8.
                        (ok (= (pg::toast-raw-value-size toast bad snapshot) (1+ (length raw))))
                        ;; An ASCII chunk cannot be skipped between a lead byte
                        ;; and its continuation in the following chunk.
                        (let* ((size pg::+toast-oid-chunk-size+)
                               (bytes (make-array (1+ (* 2 size)) :element-type '(unsigned-byte 8)
                                                                  :initial-element 65)))
                          (setf (aref bytes (1- size)) #xc2 (aref bytes (* 2 size)) #x80)
                          (let ((pointer
                                  (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                                    (pg::with-write-lock
                                      (pg::toast-store-value-unlocked toast bytes nil 42 0)))))
                            (ok (handler-case
                                    (progn (pg::toast-map-text-characters toast pointer snapshot nil) nil)
                                  (simple-error (condition)
                                    (string= "invalid UTF-8 in TOAST text" (princ-to-string condition)))))))
                        (ok (intake-fails-p (lambda () (pg::toast-map-text-characters toast bad snapshot nil))))
                        (ok (intake-fails-p (lambda () (pg::toast-raw-value-size toast bad nil))))
                        (let ((wrong (pg::copy-heap-external-varlena plain)))
                          (incf (pg::heap-external-varlena-relation-id wrong))
                          (ok (equal "XX001" (recovery-state-of
                                              (lambda () (pg::toast-raw-value-size toast wrong snapshot))))))
                        (ok (intake-fails-p (lambda () (pg::toast-fetch-text-slice toast bad snapshot 0 1))))
                        (ok (intake-fails-p (lambda () (pg::toast-fetch-text-slice toast bad snapshot 0 0))))
                        (dolist (suffix '((#x80) (#xc0 #x80) (#xe0 #x80 #x80)
                                          (#xed #xa0 #x80) (#xf4 #x90 #x80 #x80) (#xe2 #x82)))
                          (let ((invalid (concatenate '(vector (unsigned-byte 8)) raw
                                                      (coerce suffix '(vector (unsigned-byte 8))))))
                            (dolist (compression '(nil t))
                              (let ((pointer
                                      (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                                        (pg::with-write-lock
                                          (pg::toast-store-value-unlocked
                                           toast (if compression (pg::toast-compress-datum invalid) invalid) nil 42 0)))))
                                (when compression
                                  (ok (nth-value 2 (pg::toast-pointer-storage-size toast pointer))))
                                (ok (intake-fails-p
                                     (lambda () (pg::toast-fetch-text-slice toast pointer snapshot 0 1))))))))
                        (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                          (ok t))
                        ;; Count across external, inline compressed, plain and NULL
                        ;; inputs under the same plan without fetching the external text.
                        (pg::with-write-lock
                          (dolist (value (list (pg::make-heap-compressed-varlena
                                                :payload (pg::toast-compressed-payload raw))
                                               "λ🙂" pg::+null+))
                            (pg::heapam-insert (pg::pg-class-relfilenode table)
                                               (pg::pg-class-columns table)
                                               (vector value pg::+null+) 42 0)))
                        (let* ((pg::*current-snapshot* snapshot)
                               (ast (first (pg::parse-statements
                                            "SELECT sum(length(v)), count(char_length(v)) FROM text_slice")))
                               (rows (text-slice-test-rows (pg::plan-select-query ast))))
                          (ok (and (= 1 (length rows))
                                   (= (+ 2 (* 2 (length text))) (aref (first rows) 0))
                                   (= 3 (aref (first rows) 1))))))
                   (setf (symbol-function 'pg::toast-fetch-value) old))))
          (pg::release-snapshot-registration registration)
          (when pg::*clog-stream* (close pg::*clog-stream*))
          (pg::smgr-close-all)))))

(deftest update-retains-unreferenced-toast-without-fetch
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*wal-page-cache* (make-hash-table :test #'equal))
             (pg::*wal-ready* nil) (pg::*clog-stream* nil)
             (pg::*active-xids* (list 43)) (pg::*next-xid* 50)
             (pg::*logical-capture-xid-modes* (make-hash-table :test #'eql))
             (pg::*catalog* (pg::make-catalog))
             (pg::*backend* (pg::make-backend :database "postgres" :state :in-progress
                                              :explicit t :xid 43))
             (database (pg::make-database :name "postgres"))
             (snapshot (pg::make-snapshot-struct :xmin 3 :xmax 50 :xip '(43) :curcid 0))
             (pg::*current-snapshot* snapshot)
             (registration (pg::make-snapshot-registration))
             (raw (make-array 10000 :element-type '(unsigned-byte 8) :initial-element 97))
             (out-path (merge-pathnames "update-response" root))
             (old-fetch (symbol-function 'pg::toast-fetch-value)))
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) database
              (gethash 43 pg::*logical-capture-xid-modes*) :skip-written)
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (unwind-protect
             (let* ((table (pg::create-table* database "update_slice"
                                              (list (list :name "id" :type :int4 :typmod -1)
                                                    (list :name "n" :type :int4 :typmod -1)
                                                    (list :name "payload" :type :text :typmod -1 :notnull t))))
                    (toast (pg::pg-class-toast table))
                    (pointer nil))
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (setf pointer (pg::toast-store-value-unlocked toast raw nil 42 0))
                   (pg::heapam-insert (pg::pg-class-relfilenode table)
                                      (pg::pg-class-columns table) (vector 1 2 pointer) 42 0)))
               (pg::clog-init :initialize t)
               (pg::clog-set 42 pg::+clog-committed+)
               (pg::register-active-snapshot snapshot registration)
               (setf (pg::pg-class-checks table)
                     (list (list :name "negative" :validated nil :expression
                                 '(:binop "<" (:col 2 :type :int4) (:const 0 :type :int4)))))
               (setf (symbol-function 'pg::toast-fetch-value)
                     (lambda (&rest args) (declare (ignore args))
                       (error "unchanged payload was fetched")))
               (with-open-file (out out-path :direction :output :if-exists :supersede
                                             :element-type '(unsigned-byte 8))
                 (ok (handler-case
                         (progn (pg::exec-update-subqueries
                                 out (first (pg::parse-statements "UPDATE update_slice SET n=n+1 WHERE id=1")))
                                nil)
                       (pg::pg-error (condition)
                         (string= "23514" (pg::pg-error-sqlstate condition))))))
               (setf (pg::pg-class-checks table)
                     (list (list :name "positive" :validated nil :expression
                                 '(:binop ">" (:col 2 :type :int4) (:const 0 :type :int4)))))
               (with-open-file (out out-path :direction :output :if-exists :supersede
                                             :element-type '(unsigned-byte 8))
                 (pg::exec-update-subqueries
                  out (first (pg::parse-statements "UPDATE update_slice SET n=n+1 WHERE id=1 RETURNING old.n,new.n"))))
               (with-open-file (in out-path :direction :input :element-type '(unsigned-byte 8))
                 (multiple-value-bind (type size payload) (pg::read-message-frame in)
                   (declare (ignore size payload))
                   (ok (= type (char-code #\T))))
                 (multiple-value-bind (type size payload) (pg::read-message-frame in)
                   (declare (ignore size))
                   (ok (= type (char-code #\D)))
                   (ok (equalp payload #(0 2 0 0 0 1 50 0 0 0 1 51))))
                 (multiple-value-bind (type size payload) (pg::read-message-frame in)
                   (declare (ignore size))
                   (ok (= type (char-code #\C)))
                   (ok (equalp payload (pg::string->bytes (format nil "UPDATE 1~c" (code-char 0)))))))
               (setf (symbol-function 'pg::toast-fetch-value) old-fetch)
               (pg::clog-set 43 pg::+clog-committed+)
               (let ((new-snapshot (pg::make-snapshot-struct :xmin 3 :xmax 50 :xip nil :curcid 0))
                     (found nil))
                 (let ((pg::*backend* nil))
                   (pg::heapam-scan
                    (pg::pg-class-relfilenode table) (pg::pg-class-columns table) new-snapshot
                    (lambda (tuple) (push (pg::htup-values tuple) found))))
                 (ok (= 1 (length found)))
                 (ok (= 3 (aref (first found) 1)))
                 (ok (pg::heap-external-varlena-p (aref (first found) 2)))
                 (ok (= (pg::heap-external-varlena-value-id pointer)
                        (pg::heap-external-varlena-value-id (aref (first found) 2))))
                 (ok (equalp raw (pg::toast-fetch-value toast (aref (first found) 2) snapshot)))))
          (setf (symbol-function 'pg::toast-fetch-value) old-fetch)
          (pg::release-snapshot-registration registration)
          (pg::release-relation-writer-xid 43)
          (when pg::*clog-stream* (close pg::*clog-stream*))
          (pg::smgr-close-all)))))

(deftest array-element-update-from-and-repeated-targets
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*wal-page-cache* (make-hash-table :test #'equal))
             (pg::*wal-ready* nil) (pg::*clog-stream* nil)
             (pg::*active-xids* (list 43)) (pg::*next-xid* 50)
             (pg::*logical-capture-xid-modes* (make-hash-table :test #'eql))
             (pg::*catalog* (pg::make-catalog))
             (pg::*backend* (pg::make-backend :database "postgres" :state :in-progress :explicit t :xid 43))
             (database (pg::make-database :name "postgres"))
             (snapshot (pg::make-snapshot-struct :xmin 3 :xmax 50 :xip '(43) :curcid 0))
             (pg::*current-snapshot* snapshot)
             (registration (pg::make-snapshot-registration))
             (out-path (merge-pathnames "array-update-response" root)))
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) database
              (gethash 43 pg::*logical-capture-xid-modes*) :skip-written)
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (unwind-protect
             (let* ((columns (list (list :name "id" :type :int4 :typmod -1)
                                   (list :name "a" :type :jsonb-array :typmod -1)))
                    (target (pg::create-table* database "array_target" columns))
                    (source (pg::create-table* database "array_source" columns))
                    (array (pg::make-sql-array :element-type-id :jsonb
                                               :elements (vector (pg::sql-jsonb-input "1") (pg::sql-jsonb-input "2"))
                                               :dimensions '(2) :lower-bounds '(1))))
               (pg::with-write-lock
                 (pg::heapam-insert (pg::pg-class-relfilenode target) (pg::pg-class-columns target) (vector 1 array) 42 0)
                 (pg::heapam-insert (pg::pg-class-relfilenode source) (pg::pg-class-columns source) (vector 1 array) 42 0))
               (pg::clog-init :initialize t)
               (pg::clog-set 42 pg::+clog-committed+)
               (pg::register-active-snapshot snapshot registration)
               (labels ((check-row (view first-value)
                          (let ((rows nil))
                            (pg::heapam-scan (pg::pg-class-relfilenode target) (pg::pg-class-columns target) view
                                             (lambda (tuple) (push (pg::htup-values tuple) rows)))
                            (ok (= 1 (length rows)))
                            (let ((elements (pg::sql-array-elements (aref (first rows) 1))))
                              (ok (string= first-value (pg::sql-jsonb-output (aref elements 0))))
                              (ok (string= "1" (pg::sql-jsonb-output (aref elements 1)))))))
                        (update-array (sql)
                          (with-open-file (out out-path :direction :output :if-exists :supersede
                                                        :element-type '(unsigned-byte 8))
                            (pg::exec-update-subqueries out (first (pg::parse-statements sql))))
                          ;; Direct executor calls bypass CommandCounterIncrement.
                          (setf (pg::snapshot-curcid snapshot)
                                (incf (pg::backend-command-id pg::*backend*))))
                        (assignments (count)
                          (format nil "UPDATE array_target SET ~{~a~^,~}"
                                  (loop for i from 1 to count collect (format nil "a[1]='~a'::jsonb" i)))))
                 (update-array "UPDATE array_target AS t SET a[1:1]=ARRAY[t.a[2]],a[2]=t.a[1] FROM array_source AS s WHERE t.id=s.id")
                 (check-row snapshot "2")
                 (update-array (assignments 512))
                 (ok (handler-case
                         (progn (pg::prepare-dml-subqueries (first (pg::parse-statements (assignments 513)))) nil)
                       (pg::pg-error (condition) (string= "54000" (pg::pg-error-sqlstate condition)))))
                 (pg::clog-set 43 pg::+clog-committed+)
                 (let ((pg::*backend* nil))
                   (check-row (pg::make-snapshot-struct :xmin 3 :xmax 50 :xip nil :curcid 0) "512"))))
          (pg::release-snapshot-registration registration)
          (pg::release-relation-writer-xid 43)
          (when pg::*clog-stream* (close pg::*clog-stream*))
          (pg::smgr-close-all)))))

(deftest whole-row-dml-target-and-excluded-presence
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*wal-page-cache* (make-hash-table :test #'equal))
             (pg::*wal-ready* nil) (pg::*clog-stream* nil)
             (pg::*active-xids* (list 43)) (pg::*next-xid* 50)
             (pg::*logical-capture-xid-modes* (make-hash-table :test #'eql))
             (pg::*on-conflict-row-locks* (make-hash-table :test #'equal))
             (pg::*on-conflict-xid-row-locks* (make-hash-table :test #'eql))
             (pg::*catalog* (pg::make-catalog))
             (pg::*backend* (pg::make-backend :database "postgres" :state :in-progress :explicit t :xid 43))
             (database (pg::make-database :name "postgres"))
             (snapshot (pg::make-snapshot-struct :xmin 3 :xmax 50 :xip '(43) :curcid 0))
             (pg::*current-snapshot* snapshot)
             (registration (pg::make-snapshot-registration))
             (out-path (merge-pathnames "whole-row-dml-response" root)))
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) database
              (gethash 43 pg::*logical-capture-xid-modes*) :skip-written)
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (unwind-protect
             (let* ((columns '((:name "id" :type :int4 :typmod -1)
                               (:name "payload" :type :jsonb :typmod -1)))
                    (target (pg::create-table* database "whole_target" columns)))
               (pg::create-table* database "whole_source" columns)
               ;; The fixture created an empty table, so its unique index needs no backfill.
               (setf (pg::pg-index-valid-p
                      (pg::create-index* database "whole_target_key" target '(1) :unique t))
                     t)
               (pg::register-active-snapshot snapshot registration)
               (labels ((advance-command ()
                          (setf (pg::snapshot-curcid snapshot)
                                (incf (pg::backend-command-id pg::*backend*))))
                        (run (sql)
                          (advance-command)
                          (let ((ast (first (pg::parse-statements sql))))
                            (with-open-file (out out-path :direction :output :if-exists :supersede
                                                          :element-type '(unsigned-byte 8))
                              (ecase (getf ast :type)
                                (:insert (pg::exec-insert-subqueries out ast))
                                (:update (pg::exec-update-subqueries out ast))
                                (:delete (pg::exec-delete-subqueries out ast))))))
                        (rows ()
                          (advance-command)
                          (let* ((plan (pg::plan-select-query
                                        (first (pg::parse-statements "SELECT payload FROM whole_target"))))
                                 (result nil))
                            (pg::map-query-plan-rows
                             plan (getf (pg::query-plan-prepared plan) :relations)
                             (lambda (row) (push (car row) result) nil))
                            result))
                        (payload-is (text)
                          (let ((result (rows)))
                            (and (= 1 (length result))
                                 (equal text (pg::sql-jsonb-output (aref (first result) 0)))))))
                 (run "INSERT INTO whole_target VALUES (1,NULL)")
                 (run "INSERT INTO whole_source VALUES (NULL,NULL)")
                 (run "UPDATE whole_target AS t SET payload=to_jsonb(t.*) WHERE to_json(t.*) IS NOT NULL")
                 (ok (payload-is "{\"id\": 1, \"payload\": null}"))
                 (run "UPDATE whole_target AS t SET payload=to_jsonb(s.*) FROM whole_source AS s WHERE to_json(t.*) IS NOT NULL AND to_json(s.*) IS NOT NULL")
                 (ok (payload-is "{\"id\": null, \"payload\": null}"))
                 (run "INSERT INTO whole_target AS t VALUES (1,NULL) ON CONFLICT(id) DO UPDATE SET payload=to_jsonb(excluded.*) WHERE to_json(t.*) IS NOT NULL")
                 (ok (payload-is "{\"id\": 1, \"payload\": null}"))
                 (run "DELETE FROM whole_target AS t USING whole_source AS s WHERE to_json(t.*) IS NOT NULL AND to_json(s.*) IS NOT NULL AND (SELECT to_json(t.*)) IS NOT NULL")
                 (ok (null (rows)))))
          (pg::release-snapshot-registration registration)
          (pg::release-on-conflict-row-locks 43)
          (pg::release-relation-writer-xid 43)
          (when pg::*clog-stream* (close pg::*clog-stream*))
          (pg::smgr-close-all)))))

(deftest internal-varlena-array-external-toast-roundtrip
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*wal-page-cache* (make-hash-table :test #'equal))
             (pg::*wal-ready* nil) (pg::*clog-stream* nil)
             (pg::*active-xids* nil) (pg::*catalog* (pg::make-catalog))
             (pg::*backend* (pg::make-backend :database "postgres"))
             (database (pg::make-database :name "postgres"))
             (snapshot (pg::make-snapshot-struct :xmin 3 :xmax 50 :xip nil :curcid 0))
             (registration (pg::make-snapshot-registration))
             (bytes (make-array 10000 :element-type '(unsigned-byte 8)))
             (state 12345))
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) database)
        (dotimes (i (length bytes))
          (setf state (logand #xffffffff (+ (* state 1664525) 1013904223))
                (aref bytes i) (ldb (byte 8 24) state)))
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (unwind-protect
             (let* ((table (pg::create-table* database "array_toast"
                                              (list (list :name "v" :type :bytea :typmod -1))))
                    (columns (pg::pg-class-columns table))
                    (toast (pg::pg-class-toast table))
                    (array (pg::make-sql-array :element-type-id :bytea :elements (vector bytes pg::+null+)
                                               :dimensions '(2) :lower-bounds '(1)))
                    (physical nil))
               ;; Exercise the internal storage path without enabling SQL array DDL.
               (setf (pg::pg-column-type (aref columns 0)) :bytea-array)
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (setf physical (pg::toast-externalize-tuple-unlocked toast (vector array) columns 42 0))
                   (pg::heapam-insert (pg::pg-class-relfilenode table) columns physical 42 0)))
               (ok (pg::heap-external-varlena-p (aref physical 0)))
               (pg::clog-init :initialize t)
               (pg::clog-set 42 pg::+clog-committed+)
               (pg::register-active-snapshot snapshot registration)
               (let ((found nil))
                 (pg::heapam-scan (pg::pg-class-relfilenode table) columns snapshot
                                  (lambda (tuple) (push tuple found)))
                 (ok (= 1 (length found)))
                 (pg::materialize-select-tuple table (first found) snapshot)
                 (let ((result (aref (pg::htup-values (first found)) 0)))
                   (ok (equalp bytes (aref (pg::sql-array-elements result) 0)))
                   (ok (eq pg::+null+ (aref (pg::sql-array-elements result) 1))))))
          (pg::release-snapshot-registration registration)
          (when pg::*clog-stream* (close pg::*clog-stream*))
          (pg::smgr-close-all)))))

(defun check-toast-deletion-group (toast pointer &optional other)
  "Exercise either a multi-page value over the batch limit or two small values.
An oversized final chunk must leave all earlier headers unchanged.
A repeated pointer, pending or already published, must count only once."
  (let* ((pg::*backend* (pg::make-backend :xid 43))
         (batch (if other (list pointer other) (list pointer)))
         (bad (pg::copy-heap-external-varlena (or other pointer)))
         (entries
           (loop for value in batch
                 for id = (pg::heap-external-varlena-value-id value)
                 append (pg::btree-prefix-entries-unlocked
                         (pg::pg-toast-index-relfilenode toast)
                         (pg::encode-index-key (list id) '(:oid))))))
    (flet ((headers ()
             (loop for (nil block offnum) in entries
                   collect (pg::htup-xmax (pg::heapam-get-tuple
                                           (pg::pg-toast-relfilenode toast) block offnum
                                           pg::*toast-chunk-columns* t)))))
      (ok (if other
              (<= (length entries) pg::+toast-delete-batch-chunks+)
              (> (length entries) pg::+toast-delete-batch-chunks+)))
      (decf (pg::heap-external-varlena-raw-size bad))
      (decf (pg::heap-external-varlena-external-info bad))
      (ok (equal "XX001" (recovery-state-of
                          (lambda ()
                            (pg::toast-delete-values-unlocked
                             toast (if other (list pointer bad) (list bad)) 43 1)))))
      (ok (every #'zerop (headers)))
      (ok (null (pg::backend-maintenance-changes pg::*backend*)))
      (pg::toast-delete-values-unlocked toast (cons pointer batch) 43 1)
      (pg::toast-delete-values-unlocked toast batch 43 1)
      (ok (every (lambda (xmax) (= xmax 43)) (headers)))
      (ok (= (length entries)
             (loop for change in (pg::backend-maintenance-changes pg::*backend*) sum (fourth change)))))))

(deftest toast-stores-and-fetches-binary-chunks
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*wal-page-cache* (make-hash-table :test #'equal))
             (pg::*wal-ready* nil)
             (pg::*clog-stream* nil)
             (pg::*active-xids* nil)
             (pg::*catalog* (pg::make-catalog))
             (pg::*backend* (pg::make-backend))
             (database (pg::make-database :name "postgres"))
             (snapshot (pg::make-snapshot-struct :xmin 3 :xmax 50 :xip nil :curcid 0))
             (registration (pg::make-snapshot-registration))
             (bytes (make-array 5000 :element-type '(unsigned-byte 8)
                                     :initial-contents (loop for i below 5000 collect (mod i 256)))))
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) database)
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (unwind-protect
             (let* ((table (pg::create-table* database "big"
                                              (list (list :name "v" :type :bytea :typmod -1))))
                    (toast (pg::pg-class-toast table))
                    (pointer nil)
                    (parent-block nil)
                    (parent-offset nil))
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (setf pointer (pg::toast-store-value-unlocked toast bytes #xffffffff 42 0))
                   (ok (handler-case
                           (progn (pg::toast-store-value-unlocked toast bytes #xffffffff 42 0)
                                  nil)
                         (simple-error (condition)
                           (search "TOAST value ID is already in use" (princ-to-string condition)))))))
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (dotimes (i 600)
                     (pg::toast-store-value-unlocked
                      toast (make-array 1 :element-type '(unsigned-byte 8) :initial-element 17)
                      (+ i 1000) 42 0))))
               (ok (> (nth-value 0 (pg::btree-read-meta (pg::pg-toast-index-relfilenode toast))) 0))
               (pg::clog-init :initialize t)
               (let ((pg::*toast-next-value-id* #xffffffff)
                     (one-byte (make-array 1 :element-type '(unsigned-byte 8) :initial-element 42)))
                 (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                   (pg::with-write-lock
                     (let ((first (pg::toast-store-value-unlocked toast one-byte nil 43 0)))
                       (ok (= 1 (pg::heap-external-varlena-value-id first))))
                     ;; Aborted chunks remain indexed and reserve their ID.
                     (pg::clog-set 43 pg::+clog-aborted+)
                     ;; Simulate restart: the hint resets but the index retains IDs.
                     (setf pg::*toast-next-value-id* #xffffffff)
                     (let ((second (pg::toast-store-value-unlocked toast one-byte nil 42 0)))
                       (ok (= 2 (pg::heap-external-varlena-value-id second))))
                     ;; A remaining noninitial chunk still reserves its value ID.
                     (multiple-value-bind (block offset)
                         (pg::heapam-insert (pg::pg-toast-relfilenode toast) pg::*toast-chunk-columns*
                                            (vector 850 2 one-byte) 42 0)
                       (pg::btree-insert-unlocked (pg::pg-toast-index-relfilenode toast)
                                                  (pg::toast-chunk-key 850 2) block offset))
                     (setf pg::*toast-next-value-id* 850)
                     (let ((next (pg::toast-store-value-unlocked toast one-byte nil 42 0)))
                       (ok (= 851 (pg::heap-external-varlena-value-id next)))))))
               (ok (intake-fails-p (lambda () (pg::toast-fetch-value toast pointer snapshot))))
               (pg::register-active-snapshot snapshot registration)
               (ok (equalp bytes (pg::toast-fetch-value toast pointer snapshot)))
               ;; One value spans many index leaves; a duplicate in its middle
               ;; must remain visible to the prefix visitor after page splits.
               (let* ((large (make-array 1000000 :element-type '(unsigned-byte 8)
                                                 :initial-element 123))
                      (large-pointer
                        (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                          (pg::with-write-lock
                            (pg::toast-store-value-unlocked toast large 999000 42 0)))))
                 (ok (equalp large (pg::toast-fetch-value toast large-pointer snapshot)))
                 (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                   (pg::with-write-lock
                     (check-toast-deletion-group toast large-pointer)
                     (multiple-value-bind (block offset)
                         (pg::heapam-insert (pg::pg-toast-relfilenode toast) pg::*toast-chunk-columns*
                                            (vector 999000 200 (subseq large 0 pg::+toast-oid-chunk-size+)) 42 0)
                       (pg::btree-insert-unlocked (pg::pg-toast-index-relfilenode toast)
                                                  (pg::toast-chunk-key 999000 200) block offset))))
                 (ok (equal "XX001" (recovery-state-of
                                     (lambda () (pg::toast-fetch-value toast large-pointer snapshot))))))
               (let* ((logical (vector bytes))
                      (physical (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                                  (pg::with-write-lock
                                    (pg::toast-externalize-tuple-unlocked
                                     toast logical (pg::pg-class-columns table) 42 0)))))
                 (ok (eq (aref logical 0) bytes))
                 (ok (pg::heap-compressed-varlena-p (aref physical 0)))
                 (ok (equalp bytes (aref (pg::deform-heap-tuple
                                             (pg::form-heap-tuple physical (pg::pg-class-columns table)
                                                                  42 0 0 0 1)
                                             (pg::pg-class-columns table)) 0)))
                 (let ((compressed-pointer
                         (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                           (pg::with-write-lock
                             (pg::toast-store-value-unlocked toast (pg::toast-compress-datum bytes) nil 42 0)))))
                   (ok (< (pg::heap-external-varlena-external-info compressed-pointer)
                          (length bytes)))
                   (ok (equalp bytes (pg::toast-fetch-value toast compressed-pointer snapshot)))
                   (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                     (pg::with-write-lock
                       (pg::toast-delete-values-unlocked toast (list compressed-pointer) 44 0)))
                   (ok (equalp bytes (pg::toast-fetch-value toast compressed-pointer snapshot)))))
               (pg::clog-set 42 pg::+clog-committed+)
               (pg::with-write-lock
                 (multiple-value-setq (parent-block parent-offset)
                   (pg::heapam-insert (pg::pg-class-relfilenode table)
                                      (pg::pg-class-columns table) (vector pointer) 42 0))
                 (let ((invisible-pointer (pg::copy-heap-external-varlena pointer)))
                   (incf (pg::heap-external-varlena-relation-id invisible-pointer))
                   (pg::heapam-insert (pg::pg-class-relfilenode table)
                                      (pg::pg-class-columns table)
                                      (vector invisible-pointer) 60 0)))
               (let ((result nil))
                 (pg::call-with-select-index-lease-domain
                  (list (pg::pg-toast-index-relfilenode toast))
                  (lambda ()
                    (pg::scan-select-path
                     table (pg::pg-class-relfilenode table)
                     (pg::make-select-scan-path :kind :seq-scan) snapshot
                     (lambda (tuple) (push (aref (pg::htup-values tuple) 0) result)))))
                 (ok (equalp (list bytes) result)))
               (let* ((pg::*current-snapshot* snapshot)
                      (relation (list :table table :path (pg::make-select-scan-path :kind :seq-scan)))
                      (node (list :seq-scan 0 (pg::pg-class-oid table))))
                 (pg::call-with-select-index-lease-domain
                  (list (pg::pg-toast-index-relfilenode toast))
                  (lambda ()
                    (let ((iterator (pg::make-select-scan-iterator node (list relation))))
                      (pg::detach-select-index-scans)
                      (unwind-protect
                           (multiple-value-bind (row present) (pg::sql-iterator-next iterator)
                             (ok present)
                             (ok (equalp bytes (aref row 0)))
                             (ok (not (nth-value 1 (pg::sql-iterator-next iterator)))))
                        (pg::close-sql-iterator iterator))))))
               (let* ((index-node 99999)
                      (key (make-array 1 :element-type '(unsigned-byte 8) :initial-element 7))
                      (index (pg::make-pg-index :relfilenode index-node))
                      (path (pg::make-select-scan-path :kind :index-scan :index index :key key))
                      (result nil))
                 (pg::btree-init index-node)
                 (pg::btree-insert index-node key parent-block parent-offset)
                 (pg::call-with-select-index-lease-domain
                  (list index-node (pg::pg-toast-index-relfilenode toast))
                  (lambda ()
                    (pg::scan-select-index table path snapshot
                                           (lambda (tuple)
                                             (push (aref (pg::htup-values tuple) 0) result)))))
                 (ok (equalp (list bytes) result)))
               (let* ((text-value "Zażółć gęślą jaźń")
                      (text-pointer
                        (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                          (pg::with-write-lock
                            (pg::toast-store-value-unlocked toast (pg::string->bytes text-value) 77 42 0))))
                      (text-table (pg::make-pg-class :toast toast
                                                     :columns (vector (pg::make-pg-column :type :varchar))))
                      (tuple (pg::make-htup :values (vector text-pointer))))
                 (pg::call-with-select-index-lease-domain
                  (list (pg::pg-toast-index-relfilenode toast))
                  (lambda ()
                    (pg::materialize-select-tuple text-table tuple snapshot)))
                 (ok (equal text-value (aref (pg::htup-values tuple) 0))))
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (check-toast-deletion-group toast pointer
                                               (pg::toast-store-value-unlocked toast bytes 890 42 0))))
               (ok (equalp bytes (pg::toast-fetch-value toast pointer snapshot)))
               (pg::clog-set 43 pg::+clog-aborted+)
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (pg::toast-delete-values-unlocked toast (list pointer) 44 2)))
               (ok (equalp bytes (pg::toast-fetch-value toast pointer snapshot)))
               (ok (intake-fails-p
                    (lambda ()
                      (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                        (pg::with-write-lock
                          (pg::toast-store-value-unlocked toast bytes #xffffffff 43 0))))))
               (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                 (pg::with-write-lock
                   (dolist (entry (list (list #xffffffff 99) (list 44 7)))
                     (multiple-value-bind (block offset)
                         (pg::heapam-insert
                          (pg::pg-toast-relfilenode toast) pg::*toast-chunk-columns*
                          (vector (first entry) (second entry)
                                  (make-array 1 :element-type '(unsigned-byte 8) :initial-element 1))
                          42 0)
                       (pg::btree-insert-unlocked
                        (pg::pg-toast-index-relfilenode toast)
                        (pg::toast-chunk-key (first entry) (second entry)) block offset)))))
               (ok (equal "XX001" (recovery-state-of (lambda () (pg::toast-fetch-value toast pointer snapshot)))))
               (ok (intake-fails-p
                    (lambda ()
                      (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode toast)))
                        (pg::with-write-lock
                          (pg::toast-store-value-unlocked toast bytes 44 43 0)))))))
          (pg::release-snapshot-registration registration)
          (when pg::*clog-stream* (close pg::*clog-stream*))
          (pg::smgr-close-all)))))

(deftest vacuum-full-rewrites-toast-with-parent-visibility
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*wal-page-cache* (make-hash-table :test #'equal))
             (pg::*wal-ready* nil)
             (pg::*clog-stream* nil)
             (pg::*active-xids* nil)
             (pg::*catalog* (pg::make-catalog))
             (pg::*backend* (pg::make-backend))
             (database (pg::make-database :name "postgres"))
             (snapshot (pg::make-snapshot-struct :xmin 3 :xmax 50 :xip nil :curcid 0))
             (pg::*current-snapshot* snapshot)
             (registration (pg::make-snapshot-registration))
             (bytes (make-array 3000 :element-type '(unsigned-byte 8) :initial-element 42)))
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) database)
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (unwind-protect
             (let* ((source (pg::create-table* database "source"
                                               (list (list :name "v" :type :bytea :typmod -1))))
                    (target (pg::create-table* database "target"
                                               (list (list :name "v" :type :bytea :typmod -1))))
                    (source-toast (pg::pg-class-toast source))
                    (target-toast (pg::pg-class-toast target))
                    (source-index (pg::pg-toast-index-relfilenode source-toast))
                    (pointer nil)
                    (compressed nil))
               (pg::with-btree-relation-locks ((list source-index))
                 (pg::with-write-lock
                   (setf pointer (pg::toast-store-value-unlocked source-toast bytes nil 42 0)
                         compressed (pg::toast-store-value-unlocked source-toast (pg::toast-compress-datum bytes) nil 42 0))))
               (pg::register-active-snapshot snapshot registration)
               (setf (pg::pg-column-storage (aref (pg::pg-class-columns target) 0)) #\e)
               (let* ((tuple (pg::make-htup :values (vector pointer) :cid 0))
                      (rewritten (pg::vacuum-full-rewrite-values source target tuple 42 44))
                      (new-pointer (aref rewritten 0)))
                 (ok (pg::heap-external-varlena-p new-pointer))
                 (ok (= (pg::heap-external-varlena-relation-id new-pointer)
                        (pg::pg-toast-oid target-toast)))
                 (ok (= (pg::heap-external-varlena-external-info new-pointer) (length bytes)))
                 (ok (equalp bytes (pg::toast-fetch-value target-toast new-pointer snapshot)))
                 (pg::with-btree-relation-locks ((list (pg::pg-toast-index-relfilenode target-toast)))
                   (dolist (entry (pg::btree-prefix-entries-unlocked
                                   (pg::pg-toast-index-relfilenode target-toast)
                                   (pg::encode-index-key
                                    (list (pg::heap-external-varlena-value-id new-pointer)) '(:oid))))
                     (let ((chunk (pg::heapam-get-tuple (pg::pg-toast-relfilenode target-toast)
                                                        (second entry) (third entry)
                                                        pg::*toast-chunk-columns*)))
                       (ok (= (pg::htup-xmin chunk) 42))
                       (ok (= (pg::htup-xmax chunk) 44))))))
               (setf (pg::pg-column-storage (aref (pg::pg-class-columns target) 0)) #\p)
               (ok (nth-value 2 (pg::toast-pointer-storage-size source-toast compressed)))
               (dolist (old (list pointer compressed))
                 (let ((rewritten (pg::vacuum-full-rewrite-values
                                   source target (pg::make-htup :values (vector old) :cid 0) 42 0)))
                   (ok (equalp (aref rewritten 0) bytes)))))
          (pg::release-snapshot-registration registration)
          (when pg::*clog-stream* (close pg::*clog-stream*))
          (pg::smgr-close-all)))))

(deftest toast-fetch-skips-invalid-tuple-before-decoding
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*wal-page-cache* (make-hash-table :test #'equal))
             (pg::*wal-ready* nil)
             (pg::*backend* (pg::make-backend))
             (tuple (pg::form-heap-tuple
                     (vector 42 0 (make-array 1 :element-type '(unsigned-byte 8) :initial-element 5))
                     pg::*toast-chunk-columns* 42 0 0 0 0))
             (page (pg::page-init (pg::make-page))))
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (pg::page-set-u16 tuple pg::+heap-tuple-infomask-off+ pg::+heap-xmin-invalid+)
        (setf (aref tuple (+ (aref tuple pg::+heap-tuple-hoff-off+) 8)) 1)
        (pg::page-add-item page tuple)
        (unwind-protect
             (progn
               (pg::smgr-create 991)
               (pg::buf-extend 991 page)
               (ok (not (pg::heapam-get-tuple 991 0 1 pg::*toast-chunk-columns* t)))
               (ok (not (pg::heapam-get-tuple 991 0 1 pg::*toast-chunk-columns*)))
               ;; Both fetch paths skip invalid xmin. Decode the same payload
               ;; directly to prove it would fail without the visibility check.
               (ok (signals (pg::deform-heap-tuple tuple pg::*toast-chunk-columns*)
                            'simple-error)))
          (pg::smgr-close-all)))))

(deftest vacuum-toast-advances-owned-horizon
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root)
             (pg::*relation-streams* (make-hash-table :test #'equal))
             (pg::*wal-ready* nil)
             (pg::*clog-stream* nil)
             (pg::*wal-page-cache* (make-hash-table :test #'equal))
             (pg::*backend* (pg::make-backend))
             (pg::*catalog* (pg::make-catalog))
             (pg::*catalog-oldest-relfrozenxid* nil)
             (pg::*next-xid* 100)
             (columns (vector (pg::make-pg-column :name "chunk" :type :int4 :typmod -1 :attnum 1)))
             (tid nil)
             (database (pg::make-database :name "postgres"))
             (toast (pg::make-pg-toast :oid 901 :relfilenode 901 :index-oid 902
                                       :index-relfilenode 902 :relfrozenxid 3))
             (table (pg::make-pg-class :oid 900 :relfilenode 900 :name "parent"
                                       :relfrozenxid 60 :columns #() :toast toast)))
        (setf (gethash "postgres" (pg::catalog-databases pg::*catalog*)) database
              (gethash "parent" (pg::database-tables database)) table)
        (ensure-directories-exist (pg::catalog-path))
        (pg::wal-ensure-directory-durable (merge-pathnames "base/" root))
        (unwind-protect
             (progn
               (pg::smgr-create 900)
               (pg::smgr-create 901)
               (pg::btree-init 902)
               (pg::clog-init :initialize t)
               (pg::clog-set 10 pg::+clog-committed+)
               (multiple-value-bind (block offset)
                   (pg::heapam-insert 901 columns #(7) 10 0)
                 (setf tid (cons block offset))
                 (pg::btree-insert 902 (pg::encode-index-key '(7) '(:int4)) block offset))
               (let ((pg::*catalog-rename-function*
                       (lambda (&rest arguments)
                         (declare (ignore arguments))
                         (error "injected catalog rename failure"))))
                 (ok (intake-fails-p
                      (lambda ()
                        (pg::vacuum-toast-relation
                         table (lambda () t) :forced-oldest-xmin 30
                         :forced-freeze-cutoff 30))))
                 (ok (= 3 (pg::pg-toast-relfrozenxid toast))))
               (pg::vacuum-toast-relation table (lambda () t)
                                          :forced-oldest-xmin 50 :forced-freeze-cutoff 50)
               (ok (= 50 (pg::pg-toast-relfrozenxid toast)))
               (ok (= pg::+frozen-xid+
                      (pg::htup-xmin (pg::heapam-get-tuple 901 (car tid) (cdr tid) columns))))
               (ok (equal (list tid) (pg::btree-search 902 (pg::encode-index-key '(7) '(:int4)))))
               (ok (= 50 (pg::catalog-oldest-relfrozenxid)))
               (let ((synced nil))
                 (pg::vacuum-all-relations-for-xid-wraparound
                  70 :fsync-function (lambda (node) (push node synced)))
                 (ok (and (member 900 synced) (member 901 synced)))
                 (ok (= 70 (pg::pg-class-relfrozenxid table)))
                 (ok (= 70 (pg::pg-toast-relfrozenxid toast))))
               (let* ((restored (pg::load-catalog))
                      (db (gethash "postgres" (pg::catalog-databases restored)))
                      (saved (gethash "parent" (pg::database-tables db))))
                 (ok (= 70 (pg::pg-toast-relfrozenxid (pg::pg-class-toast saved))))))
          (when pg::*clog-stream* (close pg::*clog-stream*))
          (pg::smgr-close-all)))))

(defun call-with-primary-reader-identity-fixture (function)
  (let ((pg::*physical-recovery-state* nil)
        (pg::*backend* (pg::make-backend :pid 1801 :state :in-progress))
        (pg::*catalog* (pg::make-catalog :cluster-identity "primary-reader-test"))
        (pg::*wal-ready* nil) (pg::*next-xid* 50) (pg::*xid-batch-end* 100)
        (pg::*active-xids* nil)
        (pg::*recovery-reader-xid-counter* 0)
        (pg::*recovery-reader-xids* (make-hash-table :test #'eql))
        (pg::*relation-readers* (make-hash-table :test #'eql))
        (pg::*relation-writers* (make-hash-table :test #'eql))
        (pg::*relation-builders* (make-hash-table :test #'eql))
        (pg::*relation-reader-blockers* (make-hash-table :test #'eql))
        (pg::*relation-build-groups* (make-hash-table :test #'eq))
        (pg::*relation-maintainers* (make-hash-table :test #'eql))
        (pg::*relation-resource-requests* (make-hash-table :test #'eq))
        (pg::*logical-capture-xid-modes* (make-hash-table :test #'eql))
        (pg::*logical-binary-required-xids* (make-hash-table :test #'eql))
        (pg::*wal-xid-first-lsn* (make-hash-table :test #'eql)))
    (unwind-protect (funcall function)
      (when (pg::backend-xid pg::*backend*)
        (pg::release-xid (pg::backend-xid pg::*backend*))
        (setf (pg::backend-xid pg::*backend*) nil))
      (pg::reset-backend-transaction pg::*backend*))))

(deftest primary-relation-readers-do-not-allocate-durable-xids
    (call-with-primary-reader-identity-fixture
     (lambda ()
       (let ((reader (pg::get-current-reader-xid)))
         (ok (minusp reader))
         (ok (null (pg::backend-xid pg::*backend*)))
         (ok (= 50 pg::*next-xid*))
         (pg::register-relation-readers '(900) reader)
         (ok (equal (list reader) (gethash 900 pg::*relation-readers*)))
         (ok (not (pg::xid-active-p reader)))
         (ok (pg::relation-user-active-p reader))))))

(deftest primary-reader-write-upgrade-keeps-one-relation-owner
    (call-with-primary-reader-identity-fixture
     (lambda ()
       (let* ((reader (pg::get-current-reader-xid)))
         (pg::register-relation-readers '(900) reader)
         (let ((xid (pg::get-current-xid)))
           (ok (= 50 xid))
           (ok (minusp reader))
           (ok (pg::xid-active-p xid))
           (pg::register-relation-writer 900 xid)
           (pg::register-relation-readers '(901) (pg::get-current-reader-xid))
           (ok (equal (list reader) (gethash 900 pg::*relation-writers*)))
           (ok (equal (list reader) (gethash 901 pg::*relation-readers*)))
           (ok (equal '(2 2) (multiple-value-list (pg::relation-resource-footprint))))
           (pg::release-xid xid)
           (setf (pg::backend-xid pg::*backend*) nil)
           (ok (pg::relation-user-active-p reader))
           (ok (equal (list reader) (gethash 900 pg::*relation-writers*)))
           (pg::reset-backend-transaction pg::*backend*)
           (ok (not (pg::relation-user-active-p reader)))
           (ok (equal '(0 0) (multiple-value-list (pg::relation-resource-footprint)))))))))

(deftest primary-reader-can-acquire-own-ddl-gates-before-and-after-write-upgrade
    (call-with-primary-reader-identity-fixture
     (lambda ()
       (let ((reader (pg::get-current-reader-xid)))
         (pg::register-relation-readers '(900 901) reader)
         (ok (handler-case
                 (sb-ext:with-timeout 1
                   (pg::with-relation-build-locks ('(900) t) t))
               (sb-ext:timeout () nil)))
         (pg::get-current-xid)
         (ok (handler-case
                 (sb-ext:with-timeout 1
                   (pg::acquire-transaction-relation-locks '(901))
                   t)
               (sb-ext:timeout () nil)))
         (ok (equal (list reader) (gethash 901 pg::*relation-writers*)))
         (ok (zerop (hash-table-count pg::*relation-resource-requests*)))))))

(deftest primary-reader-write-upgrade-obeys-group-admission-and-owner-limits
    (call-with-primary-reader-identity-fixture
     (lambda ()
       (let* ((reader (pg::get-current-reader-xid))
              (pg::*relation-lock-object-limit* 1)
              (pg::*relation-lock-owner-limit* 1))
         (pg::register-relation-readers '(900) reader)
         (let ((xid (pg::get-current-xid)))
           (pg::register-relation-writer 900 xid)
           (ok (equal '(1 1) (multiple-value-list (pg::relation-resource-footprint))))
           (let ((token (pg::make-relation-gate-token 99))
                 (pg::*relation-lock-object-limit* 2)
                 (pg::*relation-lock-owner-limit* 4))
             (setf (gethash token pg::*relation-build-groups*) '((900 901) t))
             (dolist (node '(900 901))
               (setf (gethash node pg::*relation-builders*) token
                     (gethash node pg::*relation-reader-blockers*) token))
             (ok (handler-case
                     (sb-ext:with-timeout 1 (pg::register-relation-writer 901 xid) t)
                   (sb-ext:timeout () nil)))
             (ok (equal (list reader) (gethash 901 pg::*relation-writers*)))
             (ok (equal '(2 4) (multiple-value-list (pg::relation-resource-footprint))))
             (ok (member (gethash xid pg::*logical-capture-xid-modes*) '(:skip-written :capture-written)))
             (ok (not (nth-value 1 (gethash reader pg::*logical-capture-xid-modes*))))
             (ok (equal "53200" (recovery-state-of
                                 (lambda () (pg::register-relation-readers '(900) 88)))))
             (let ((pg::*relation-lock-owner-limit* nil))
               (pg::release-relation-build-locks '(900 901) token)
               (pg::register-relation-readers '(900) 88)
               (ok (member 88 (gethash 900 pg::*relation-readers*))))))))))

(deftest primary-reader-cancellation-after-xid-allocation-releases-both-identities
    (call-with-primary-reader-identity-fixture
     (lambda ()
       (let ((reader (pg::get-current-reader-xid)))
         (pg::register-relation-readers '(900) reader)
         (let ((xid (pg::get-current-xid))
               (token (pg::make-relation-gate-token 99)))
           (setf (gethash 901 pg::*relation-builders*) token
                 (gethash token pg::*relation-build-groups*) '((901) nil)
                 (pg::backend-cancel-pending pg::*backend*) t)
           (ok (equal "57014" (recovery-state-of
                               (lambda () (pg::register-relation-writer 901 xid)))))
           (ok (= xid (pg::backend-xid pg::*backend*)))
           (ok (= reader (pg::backend-virtual-reader-xid pg::*backend*)))
           (ok (zerop (hash-table-count pg::*relation-resource-requests*)))
           (pg::release-xid xid)
           (setf (pg::backend-xid pg::*backend*) nil
                 (pg::backend-cancel-pending pg::*backend*) nil)
           (pg::reset-backend-transaction pg::*backend*)
           (ok (null pg::*active-xids*))
           (ok (zerop (hash-table-count pg::*recovery-reader-xids*)))
           (ok (zerop (hash-table-count pg::*relation-readers*))))))))

(deftest writer-first-transactions-keep-their-real-relation-identity
    (call-with-primary-reader-identity-fixture
     (lambda ()
       (let ((xid (pg::get-current-xid)))
         (ok (= xid (pg::get-current-reader-xid)))
         (ok (null (pg::backend-virtual-reader-xid pg::*backend*)))
         (pg::register-relation-readers '(900) xid)
         (pg::register-relation-writer 900 xid)
         (ok (equal (list xid) (gethash 900 pg::*relation-writers*)))
         (ok (equal '(1 1) (multiple-value-list (pg::relation-resource-footprint))))
         (ok (zerop (hash-table-count pg::*recovery-reader-xids*)))))))

(deftest logical-activation-refuses-a-relation-owner-before-on-or-xid-wait
    (call-with-primary-reader-identity-fixture
     (lambda ()
       (let ((reader (pg::get-current-reader-xid))
             (pg::*logical-capture-arming* (make-hash-table :test #'eq))
             (begin (symbol-function 'pg::wal-logical-info-begin-activation))
             (on-count 0))
         (pg::register-relation-readers '(900) reader)
         (setf pg::*active-xids* '(77)
               (gethash 77 pg::*logical-capture-xid-modes*) :skip-written)
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::wal-logical-info-begin-activation)
                      (lambda (&rest arguments) (declare (ignore arguments)) (incf on-count)))
                (ok (equal "55000"
                           (handler-case
                               (sb-ext:with-timeout 1
                                 (recovery-state-of
                                  (lambda ()
                                    (pg::call-with-logical-capture-armed
                                     (lambda () (error "unexpected slot callback"))
                                     :activation (pg::make-wal-logical-info-activation :slot-name "guard_slot")))))
                             (sb-ext:timeout () :timeout))))
                (ok (zerop on-count))
                (ok (zerop (hash-table-count pg::*logical-capture-arming*))))
           (setf (symbol-function 'pg::wal-logical-info-begin-activation) begin))))))

(deftest logical-activation-can-drain-with-an-empty-virtual-reader
    (call-with-primary-reader-identity-fixture
     (lambda ()
       (let ((reader (pg::get-current-reader-xid))
             (pg::*logical-capture-arming* (make-hash-table :test #'eq))
             (begin (symbol-function 'pg::wal-logical-info-begin-activation))
             (wait (symbol-function 'pg::wait-for-xid))
             (on-count 0) (wait-count 0))
         (setf pg::*active-xids* '(77)
               (gethash 77 pg::*logical-capture-xid-modes*) :skip-written)
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::wal-logical-info-begin-activation)
                      (lambda (&rest arguments) (declare (ignore arguments)) (incf on-count))
                      (symbol-function 'pg::wait-for-xid)
                      (lambda (xid)
                        (ok (= 77 xid))
                        (incf wait-count)
                        (setf pg::*active-xids* nil)))
                (ok (eq :created
                        (pg::call-with-logical-capture-armed
                         (lambda () :created)
                         :activation (pg::make-wal-logical-info-activation :slot-name "guard_slot"))))
                (ok (minusp reader))
                (ok (= 1 on-count))
                (ok (= 1 wait-count))
                (ok (zerop (hash-table-count pg::*logical-capture-arming*))))
           (setf (symbol-function 'pg::wal-logical-info-begin-activation) begin
                 (symbol-function 'pg::wait-for-xid) wait))))))

(deftest logical-activation-relation-guard-checks-active-owners-and-held-gates
    (call-with-primary-reader-identity-fixture
     (lambda ()
       (let ((reader (pg::get-current-reader-xid)))
         (pg::register-relation-readers '(900) reader)
         (setf pg::*active-xids* '(77))
         (ok (pg::logical-activation-relation-wait-p '(77)))
         (ok (not (pg::logical-activation-relation-wait-p '(88))))
         (setf pg::*active-xids* nil)
         (ok (not (pg::logical-activation-relation-wait-p '(77))))
         (setf pg::*active-xids* '(77))
         (clrhash pg::*relation-readers*)
         (setf (gethash 900 pg::*relation-readers*) '(88))
         (ok (not (pg::logical-activation-relation-wait-p '(77))))
         (setf (gethash 901 pg::*relation-builders*) (pg::make-relation-gate-token pg::*backend*))
         (ok (pg::logical-activation-relation-wait-p '(77)))
         (clrhash pg::*relation-builders*)
         (setf (gethash 901 pg::*relation-maintainers*) (pg::make-relation-gate-token reader))
         (ok (pg::logical-activation-relation-wait-p '(77)))))))

(deftest recovery-readers-use-virtual-lock-identities
    (let* ((pg::*physical-recovery-state* (sample-recovery-manifest))
           (pg::*backend* (pg::make-backend))
           (pg::*next-xid* 50) (pg::*active-xids* nil)
           (pg::*recovery-reader-xid-counter* 0)
           (pg::*recovery-reader-xids* (make-hash-table :test #'eql))
           (pg::*relation-readers* (make-hash-table :test #'eql))
           (pg::*relation-writers* (make-hash-table :test #'eql))
           (pg::*wal-xid-first-lsn* (make-hash-table :test #'eql))
           (token (pg::get-current-reader-xid)))
      (ok (minusp token))
      (ok (null (pg::backend-xid pg::*backend*)))
      (ok (= 50 pg::*next-xid*))
      (ok (null pg::*active-xids*))
      (pg::register-relation-readers '(16384) token)
      (ok (equal (list token) (gethash 16384 pg::*relation-readers*)))
      (pg::reset-backend-transaction pg::*backend*)
      (ok (null (pg::backend-virtual-reader-xid pg::*backend*)))
      (ok (zerop (hash-table-count pg::*relation-readers*)))
      (ok (= 50 pg::*next-xid*))))

(deftest recovery-reader-keeps-lock-identity-after-role-change
    (let* ((pg::*physical-recovery-state* (sample-recovery-manifest))
           (pg::*backend* (pg::make-backend :state :in-progress :explicit t
                                            :read-only t))
           (pg::*next-xid* 50)
           (pg::*active-xids* nil)
           (pg::*recovery-reader-xid-counter* 0)
           (pg::*recovery-reader-xids* (make-hash-table :test #'eql))
           (pg::*relation-readers* (make-hash-table :test #'eql))
           (pg::*relation-writers* (make-hash-table :test #'eql))
           (pg::*wal-xid-first-lsn* (make-hash-table :test #'eql))
           (token (pg::get-current-reader-xid)))
      (unwind-protect
           (progn
             (pg::register-relation-readers '(16384) token)
             (setf pg::*physical-recovery-state* nil)
             (ok (= token (pg::get-current-reader-xid)))
             (pg::register-relation-readers '(16385) (pg::get-current-reader-xid))
             (ok (equal (list token) (gethash 16384 pg::*relation-readers*)))
             (ok (equal (list token) (gethash 16385 pg::*relation-readers*)))
             (ok (null (pg::backend-xid pg::*backend*)))
             (ok (null pg::*active-xids*))
             (ok (= 50 pg::*next-xid*))
             (ok (pg::backend-transaction-read-only-p))
             (pg::reset-backend-transaction pg::*backend*)
             (ok (null (pg::backend-virtual-reader-xid pg::*backend*)))
             (ok (zerop (hash-table-count pg::*relation-readers*)))
             (ok (not (pg::backend-transaction-read-only-p))))
        (pg::reset-backend-transaction pg::*backend*))))

(deftest promoted-reader-registration-keeps-virtual-identity-at-wrap-gate
    (let* ((pg::*physical-recovery-state* nil)
           (pg::*backend* (pg::make-backend :state :in-progress :read-only t
                                            :virtual-reader-xid -7))
           (pg::*next-xid* (+ pg::+xid-cycle+ pg::+first-normal-xid+))
           (pg::*wal-ready* nil)
           (pg::*active-xids* nil)
           (pg::*recovery-reader-xids* (make-hash-table :test #'eql))
           (pg::*relation-readers* (make-hash-table :test #'eql))
           (pg::*relation-writers* (make-hash-table :test #'eql))
           (pg::*wal-xid-first-lsn* (make-hash-table :test #'eql)))
      (unwind-protect
           (progn
             (ok (= -7
                    (pg::with-registered-relation-access (nodes xid :read)
                        '(900) (values)
                      xid)))
             (ok (null (pg::backend-xid pg::*backend*)))
             (ok (equal '(-7) (gethash 900 pg::*relation-readers*))))
        (pg::reset-backend-transaction pg::*backend*))))

(deftest virtual-reader-can-finish-during-pending-wrap
    (let* ((pg::*physical-recovery-state* nil)
           (pg::*backend* (pg::make-backend :state :in-progress :explicit t
                                            :read-only t :virtual-reader-xid -7))
           (pg::*xid-wrap-pending* t)
           (pg::*xid-wrap-failure* nil))
      (ok (handler-case
              (sb-ext:with-timeout 1
                (pg::prepare-xid-wraparound-for-statement pg::*backend*)
                t)
            (sb-ext:timeout () nil)))
      (ok (not (pg::backend-wraparound-waiting pg::*backend*)))))

(deftest virtual-reader-registry-protects-wrap-and-relation-waits
    (let* ((pg::*physical-recovery-state* (sample-recovery-manifest))
           (pg::*backend* (pg::make-backend :state :in-progress :read-only t))
           (pg::*active-xids* nil)
           (pg::*recovery-reader-xids* (make-hash-table :test #'eql))
           (pg::*relation-readers* (make-hash-table :test #'eql))
           (pg::*relation-writers* (make-hash-table :test #'eql))
           (pg::*wal-xid-first-lsn* (make-hash-table :test #'eql))
           (token (pg::get-current-reader-xid)))
      (unwind-protect
           (progn
             (ok (pg::active-xids-empty-p))
             (ok (not (pg::xid-wrap-users-empty-p)))
             (ok (not (pg::xid-active-p token)))
             (ok (pg::relation-user-active-p token))
             (clrhash pg::*recovery-reader-xids*)
             (ok (= token (pg::get-current-reader-xid)))
             (ok (pg::relation-user-active-p token))
             (setf (pg::backend-cancel-pending pg::*backend*) t)
             (ok (equal "57014" (recovery-state-of (lambda () (pg::wait-for-xid token)))))
             (ok (null (pg::backend-waiting-xid pg::*backend*)))
             (pg::reset-backend-transaction pg::*backend*)
             (ok (pg::xid-wrap-users-empty-p))
             (ok (not (pg::relation-user-active-p token)))
             (pg::wait-for-xid token)
             (ok (null (pg::backend-virtual-reader-xid pg::*backend*))))
        (pg::reset-backend-transaction pg::*backend*))))

(deftest standby-snapshot-without-relation-access-owns-a-virtual-identity
    (let* ((pg::*physical-recovery-state* (sample-recovery-manifest))
           (pg::*backend* (pg::make-backend :state :in-progress :explicit t
                                            :read-only t :isolation-level :repeatable-read))
           (pg::*next-xid* 50) (pg::*active-xids* nil)
           (pg::*active-snapshots* 0)
           (pg::*active-snapshot-set* (make-hash-table :test #'eq))
           (pg::*recovery-reader-xids* (make-hash-table :test #'eql))
           (pg::*relation-readers* (make-hash-table :test #'eql))
           (pg::*relation-writers* (make-hash-table :test #'eql))
           (pg::*wal-xid-first-lsn* (make-hash-table :test #'eql)))
      (unwind-protect
           (let ((snapshot (pg::ensure-transaction-snapshot pg::*backend* 1)))
             (ok (minusp (pg::backend-virtual-reader-xid pg::*backend*)))
             (ok (zerop (hash-table-count pg::*relation-readers*)))
             (ok (not (pg::xid-wrap-users-empty-p)))
             (setf pg::*physical-recovery-state* nil)
             (ok (eq snapshot (pg::ensure-transaction-snapshot pg::*backend* 2)))
             (ok (minusp (pg::get-current-reader-xid)))
             (ok (null (pg::backend-xid pg::*backend*)))
             (ok (= 50 pg::*next-xid*)))
        (pg::reset-backend-transaction pg::*backend*))
      (ok (pg::xid-wrap-users-empty-p))
      (ok (zerop pg::*active-snapshots*))))

(deftest wrap-coordinator-drains-virtual-readers-before-freeze
    (let* ((pg::*physical-recovery-state* (sample-recovery-manifest))
           (pg::*backend* (pg::make-backend :state :in-progress :read-only t))
           (pg::*active-xids* nil)
           (pg::*recovery-reader-xids* (make-hash-table :test #'eql))
           (pg::*relation-readers* (make-hash-table :test #'eql))
           (pg::*relation-writers* (make-hash-table :test #'eql))
           (pg::*wal-xid-first-lsn* (make-hash-table :test #'eql))
           (registry pg::*recovery-reader-xids*)
           (waiting (sb-thread:make-semaphore))
           (frozen (sb-thread:make-semaphore))
           (worker nil))
      (pg::get-current-reader-xid)
      (unwind-protect
           (progn
             (setf worker
                   (sb-thread:make-thread
                    (lambda ()
                      (let ((pg::*backend* (pg::make-backend))
                            (pg::*next-xid* (+ pg::+xid-cycle+ pg::+first-normal-xid+))
                            (pg::*xid-batch-end* 0)
                            (pg::*active-xids* nil)
                            (pg::*recovery-reader-xids* registry)
                            (pg::*xid-wrap-pending* nil)
                            (pg::*xid-wrap-failure* nil)
                            (pg::*xid-wrap-completed-through* nil))
                        (pg::complete-xid-wraparound
                         :load-marker-function (constantly nil)
                         :save-next-xid-function (constantly nil)
                         :save-marker-function (constantly nil)
                         :wait-for-xids-function
                         (lambda ()
                           (sb-thread:signal-semaphore waiting)
                           (pg::wait-for-no-active-xids))
                         :wait-for-snapshots-function (constantly nil)
                         :freeze-function (lambda (epoch)
                                            (declare (ignore epoch))
                                            (sb-thread:signal-semaphore frozen))
                         :reset-clog-function (constantly nil)
                         :delete-marker-function (constantly nil)
                         :shutdown-function (constantly nil))
                        :completed))
                    :name "virtual reader wrap regression"))
             (ok (sb-thread:wait-on-semaphore waiting :timeout 5))
             (ok (not (sb-thread:wait-on-semaphore frozen :timeout 0.1)))
             (pg::reset-backend-transaction pg::*backend*)
             (ok (eq :completed
                     (sb-thread:join-thread worker :timeout 5 :default :timed-out)))
             (ok (sb-thread:try-semaphore frozen)))
        (pg::reset-backend-transaction pg::*backend*)
        (when worker
          (sb-thread:join-thread worker :timeout 5 :default :timed-out)))))

(deftest virtual-reader-cleanup-releases-identity-on-every-transaction-exit
    (dolist (exit (list #'pg::commit-transaction #'pg::abort-transaction
                        #'pg::abort-transaction-block #'pg::end-backend-session))
      (let* ((pg::*physical-recovery-state* (sample-recovery-manifest))
             (pg::*backend* (pg::make-backend :state :in-progress :explicit t :read-only t))
             (pg::*active-xids* nil)
             (pg::*recovery-reader-xids* (make-hash-table :test #'eql))
             (pg::*relation-readers* (make-hash-table :test #'eql))
             (pg::*relation-writers* (make-hash-table :test #'eql))
             (pg::*wal-xid-first-lsn* (make-hash-table :test #'eql))
             (token (pg::get-current-reader-xid)))
        (unwind-protect
             (progn
               (pg::register-relation-readers '(16384) token)
               (funcall exit)
               (ok (pg::xid-wrap-users-empty-p))
               (ok (zerop (hash-table-count pg::*relation-readers*)))
               (ok (null (pg::backend-virtual-reader-xid pg::*backend*)))
               (pg::reset-backend-transaction pg::*backend*)
               (ok (pg::xid-wrap-users-empty-p)))
          (pg::reset-backend-transaction pg::*backend*)))))

(deftest statement-wrap-coordination-requires-an-epoch-boundary
    (let ((pg::*backend* (pg::make-backend))
          (pg::*next-xid* 42)
          (pg::*xid-wrap-pending* nil)
          (pg::*xid-wrap-failure* nil)
          (original (symbol-function 'pg::complete-xid-wraparound))
          (calls 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::complete-xid-wraparound)
                   (lambda () (incf calls)))
             (pg::prepare-xid-wraparound-for-statement pg::*backend*)
             (ok (zerop calls))
             (let ((pg::*xid-wrap-failure* (make-condition 'simple-error)))
               (ok (equal "XX001"
                          (recovery-state-of
                           (lambda () (pg::prepare-xid-wraparound-for-statement pg::*backend*))))))
             (setf pg::*next-xid* (pg::xid-next-epoch-boundary pg::*next-xid*))
             (pg::prepare-xid-wraparound-for-statement pg::*backend*)
             (ok (= calls 1)))
        (setf (symbol-function 'pg::complete-xid-wraparound) original))))

(deftest virtual-reader-is-not-its-own-wrap-coordinator
    (let ((pg::*backend* (pg::make-backend :virtual-reader-xid -7))
          (pg::*next-xid* (pg::xid-next-epoch-boundary 42))
          (pg::*xid-wrap-pending* nil)
          (pg::*xid-wrap-failure* nil)
          (original (symbol-function 'pg::complete-xid-wraparound))
          (called nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::complete-xid-wraparound)
                   (lambda () (setf called t)))
             (pg::prepare-xid-wraparound-for-statement pg::*backend*)
             (ok (not called)))
        (setf (symbol-function 'pg::complete-xid-wraparound) original))))

(deftest virtual-only-commit-defers-interrupt-until-resource-cleanup
    (let* ((pg::*physical-recovery-state* (sample-recovery-manifest))
           (pg::*backend* (pg::make-backend :state :in-progress :explicit t :read-only t))
           (pg::*active-xids* nil)
           (pg::*recovery-reader-xids* (make-hash-table :test #'eql))
           (pg::*relation-readers* (make-hash-table :test #'eql))
           (pg::*relation-writers* (make-hash-table :test #'eql))
           (pg::*wal-xid-first-lsn* (make-hash-table :test #'eql))
           ;; Queue the interrupt after the backend clears its ID but before
           ;; the reader leaves the shared registry.
           (original (symbol-function 'pg::release-referenced-key-locks-under-relation-lock))
           (token (pg::get-current-reader-xid))
           (interrupted nil))
      (pg::register-relation-readers '(16384) token)
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::release-referenced-key-locks-under-relation-lock)
                   (lambda (xid)
                     (funcall original xid)
                     (sb-thread:interrupt-thread
                      sb-thread:*current-thread*
                      (lambda () (setf interrupted t) (throw 'reader-interrupt :interrupted)))))
             (ok (eq :interrupted
                     (catch 'reader-interrupt (pg::commit-transaction) :not-interrupted)))
             (ok interrupted)
             (ok (pg::xid-wrap-users-empty-p))
             (ok (zerop (hash-table-count pg::*relation-readers*)))
             (ok (null (pg::backend-virtual-reader-xid pg::*backend*)))
             (ok (eq :idle (pg::backend-state pg::*backend*))))
        (setf (symbol-function 'pg::release-referenced-key-locks-under-relation-lock) original)
        (pg::release-xid token)
        (pg::reset-backend-transaction pg::*backend*))))

(deftest relation-builder-waits-for-abandoned-virtual-reader-cleanup
    (let* ((pg::*physical-recovery-state* (sample-recovery-manifest))
           (pg::*backend* (pg::make-backend :state :in-progress :explicit t
                                            :read-only t :isolation-level :repeatable-read))
           (pg::*next-xid* 50) (pg::*active-xids* nil)
           (pg::*active-snapshots* 0)
           (pg::*active-snapshot-set* (make-hash-table :test #'eq))
           (pg::*recovery-reader-xids* (make-hash-table :test #'eql))
           (pg::*relation-readers* (make-hash-table :test #'eql))
           (pg::*relation-writers* (make-hash-table :test #'eql))
           (pg::*relation-builders* (make-hash-table :test #'eql))
           (pg::*relation-reader-blockers* (make-hash-table :test #'eql))
           (pg::*relation-build-groups* (make-hash-table :test #'eq))
           (pg::*relation-maintainers* (make-hash-table :test #'eql))
           (pg::*wal-xid-first-lsn* (make-hash-table :test #'eql))
           (pg::*n-connections* 0) (pg::*n-backends* 0)
           (pg::*shutdown-abandoned-backends* nil)
           (registry pg::*recovery-reader-xids*)
           (readers pg::*relation-readers*) (writers pg::*relation-writers*)
           (builders pg::*relation-builders*) (blockers pg::*relation-reader-blockers*)
           (groups pg::*relation-build-groups*) (maintainers pg::*relation-maintainers*)
           (published (sb-thread:make-semaphore))
           (completed (sb-thread:make-semaphore))
           (worker nil)
           (identity (pg::get-current-reader-xid)))
      (pg::ensure-transaction-snapshot pg::*backend* 1)
      (pg::register-relation-readers '(16384) identity)
      (unwind-protect
           (progn
             (setf pg::*physical-recovery-state* nil)
             (setf worker
                   (sb-thread:make-thread
                    (lambda ()
                      (let ((pg::*backend* (pg::make-backend))
                            (pg::*active-xids* nil)
                            (pg::*recovery-reader-xids* registry)
                            (pg::*relation-readers* readers)
                            (pg::*relation-writers* writers)
                            (pg::*relation-builders* builders)
                            (pg::*relation-reader-blockers* blockers)
                            (pg::*relation-build-groups* groups)
                            (pg::*relation-maintainers* maintainers))
                        (let ((token
                                (pg::acquire-relation-build-locks
                                 '(16384) nil t
                                 (lambda (relations token)
                                   (declare (ignore relations token))
                                   (sb-thread:signal-semaphore published)))))
                          (pg::release-relation-build-locks '(16384) token))
                        (sb-thread:signal-semaphore completed)
                        :completed))
                    :name "virtual reader DDL regression"))
             (ok (sb-thread:wait-on-semaphore published :timeout 5))
             (ok (not (sb-thread:wait-on-semaphore completed :timeout 0.1)))
             (ok (= identity (pg::get-current-reader-xid)))
             (pg::register-relation-readers '(16384) identity)
             (pg::postmaster-remember-abandoned-backend pg::*backend*)
             (ok (not (pg::xid-wrap-users-empty-p)))
             (pg::postmaster-retire-abandoned-backends)
             (ok (pg::xid-wrap-users-empty-p))
             (ok (pg::active-snapshots-empty-p))
             (ok (null pg::*shutdown-abandoned-backends*))
             (ok (eq :completed
                     (sb-thread:join-thread worker :timeout 5 :default :timed-out)))
             (ok (zerop (hash-table-count readers)))
             (ok (zerop (hash-table-count builders))))
        (pg::reset-backend-transaction pg::*backend*)
        (when worker
          (sb-thread:join-thread worker :timeout 5 :default :timed-out)))))

(deftest primary-replay-progress-excludes-incomplete-batch
    (with-physical-store-directory (root)
      (let* ((pg::*pgdata* root) (pg::*wal-checkpoint-lsn* 0)
                                 (pg::*wal-durable-lsn* 104) (pg::*last-replay-lsn* nil)
                                 (start (sample-physical-record))
                                 (commit (pg::wal-encode-record pg::+wal-record-commit+ 3 32
                                                                (pg::wal-encode-commit-timestamp 1)))
                                 (tail (sample-physical-record 72)))
        (pg::wal-ensure-directory-durable (pg::wal-directory))
        (pg::wal-atomic-write-bytes (pg::wal-segment-path 0)
                                    (concatenate '(vector (unsigned-byte 8)) start commit tail))
        (pg::note-primary-startup-replay)
        (ok (= 72 pg::*last-replay-lsn*))
        (ok (= 104 pg::*wal-durable-lsn*)))))
