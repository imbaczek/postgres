;;;; page-lock-tests.lisp -- heap page edits across storage and WAL transitions.

(in-package #:pg)

(cl-spec:defproperty page-generation-follows-home-writes
    ((node (range integer 1 2))
     (block (range integer 0 3))
     (map-p (range integer 0 1)))
  (:about smgr-write)
  (:trials (:normal 64))
  (with-smgr-test-store
      (let ((page (smgr-test-page 31))
            (fork (if (zerop map-p) :main :visibility)))
        (unless (= node 1) (smgr-create node))
        (dotimes (i 4) (smgr-write node i page fork))
        (call-with-page-lock-pin
         node fork block
         (lambda (lock)
           (let ((original (page-lock-generation lock)))
             (smgr-write node (logxor block 1) page fork)
             (and (= original (page-lock-generation lock))
                  (progn
                    (smgr-write node block page fork)
                    (< original (page-lock-generation lock))))))))))

(rove:deftest page-lock-follows-one-block-across-wal-and-home
    (with-smgr-test-store
        (let ((*wal-ready* t))
          (unwind-protect
               (call-with-page-lock-pin
                1 :main 0
                (lambda (lock)
                  (let ((original (page-lock-generation lock)))
                    (smgr-write 1 1 (smgr-test-page 21))
                    (smgr-write 1 0 (smgr-test-page 22) :visibility)
                    (rove:ok (= original (page-lock-generation lock)))
                    (wal-buffer-write 1 0 (smgr-test-page 23))
                    (rove:ok (< original (page-lock-generation lock)))
                    (let ((dirty (page-lock-generation lock)))
                      (with-wal-page-state-lock (wal-clear-page-cache))
                      (rove:ok (< dirty (page-lock-generation lock))))
                    (let ((home (page-lock-generation lock)))
                      (smgr-write 1 0 (smgr-test-page 24))
                      (rove:ok (< home (page-lock-generation lock)))))))
            (with-wal-page-state-lock (wal-clear-page-cache))))))

(defmacro with-page-delete-store (&body body)
  `(with-smgr-test-store
       (let ((columns (vector (make-pg-column :attnum 1 :type :int4))))
         (dotimes (block 3)
           (let ((page (page-init)))
             (dotimes (i 3)
               (heap-page-add-tuple page (form-heap-tuple (vector (+ i (* block 3))) columns +frozen-xid+ 0 0 0 0)
                                    block nil))
             (smgr-write 1 block page)
             (visibilitymap-set-status 1 block 3))))
     (let ((*wal-ready* t) (*wal-row-page-write-p* t)
                           (*query-temp-directory* *pgdata*) (*wal-temp-cleanup-domain* nil)
                           (*current-snapshot* (make-snapshot-struct :xmin 44 :xmax 45 :curcid 1)))
       (unwind-protect (progn ,@body)
         (with-wal-page-state-lock (wal-clear-page-cache))))))

(defun page-delete-xmax (block offnum)
  (nth-value 1 (heapam-get-tuple-xids 1 block offnum)))

(rove:deftest page-lock-identity-and-retirement
    (unit-check-property 'page-generation-follows-home-writes :seed 1287727 :profile :normal :expected-trials 64)
  (with-smgr-test-store
      (dolist (operation '(:reset :forget :close))
        (call-with-page-lock-pin
         1 :main 0
         (lambda (outer)
           (call-with-page-lock-pin
            1 :main 0
            (lambda (inner)
              (rove:ok (eq outer inner))
              (rove:ok (= 2 (page-lock-users inner)))))
           (let ((*wal-storage-incarnation* (list :test)))
             (call-with-page-lock-pin
              1 :main 0
              (lambda (other) (rove:ok (not (eq outer other)))))
             (rove:ok (signals-sqlstate-p "40001" (current-page-generation outer))))
           (ecase operation
             (:reset (smgr-reset-fork 1 :main))
             (:forget (smgr-forget 1))
             (:close (smgr-close-all)))
           (smgr-write 1 0 (smgr-test-page 11))
           (rove:ok (signals-sqlstate-p "40001" (current-page-generation outer)))
           (call-with-page-lock-pin
            1 :main 0
            (lambda (other) (rove:ok (not (eq outer other)))))
           (rove:ok (= 1 (page-lock-users outer)))))
        (rove:ok (null *pinned-page-locks*)))))

(rove:deftest page-lock-pin-cancellation-before-cleanup-is-installed
    (with-smgr-test-store
        (let ((pin (symbol-function 'pin-page-lock))
              (acquired nil)
              (entered nil))
          (flet ((queue-cancel (node fork block)
                   (let ((lock (funcall pin node fork block)))
                     (with-smgr-lock
                       (setf acquired lock)
                       (sb-thread:interrupt-thread sb-thread:*current-thread* (lambda () (throw 'post-pin :cut))))
                     lock)))
            (unwind-protect
                 (progn
                   (setf (symbol-function 'pin-page-lock) #'queue-cancel)
                   (rove:ok (eq :cut (catch 'post-pin
                                       (call-with-page-lock-pin 1 :main 0 (lambda (lock) (setf entered lock)))))))
              (setf (symbol-function 'pin-page-lock) pin)))
          (rove:ok (null entered))
          (rove:ok (zerop (page-lock-users acquired)))
          (rove:ok (null *pinned-page-locks*))
          (call-with-page-lock-pin 1 :main 0 (lambda (lock) (rove:ok (not (eq acquired lock))))))))

(rove:deftest page-delete-keeps-undo-and-contributors
    (dolist (limit '(0 8))
      (with-page-delete-store
          (let ((*wal-dirty-resident-limit-pages* limit)
                (key (wal-page-key 1 0)))
            (let ((*backend* (make-backend :xid 45)) (*wal-row-page-write-p* nil))
              (rove:ok (heapam-delete-page-candidates 1 0 '(2) 45 0)))
            (rove:ok (eq (zerop limit) (null (wal-dirty-reference-page (gethash key *wal-page-cache*)))))
            (setf (backend-savepoints *backend*) (list :mark))
            (with-buf-read-page (before 1 0)
              (let ((original (copy-seq before)))
                (rove:ok (heapam-delete-page-candidates 1 0 '(1 3) 44 0))
                (rove:ok (equalp before original))))
            (rove:ok (equal '(44 45 44) (loop for i from 1 to 3 collect (page-delete-xmax 0 i))))
            (rove:ok (equal '(0 1 44 45) (sort (copy-list (gethash key *wal-page-cache-xids*)) #'<)))
            (rove:ok (= 2 (length (backend-heap-undo-log *backend*))))
            (undo-heap-to-savepoint nil)
            (rove:ok (equal '(0 45 0) (loop for i from 1 to 3 collect (page-delete-xmax 0 i))))
            (rove:ok (null (backend-heap-undo-log *backend*)))
            (rove:ok (zerop (visibilitymap-status 1 0)))
            (rove:ok (= 3 (visibilitymap-status 1 1)))
            (rove:ok (null *pinned-page-locks*))))))

(rove:deftest page-delete-keeps-queued-bytes-immutable
    (dolist (limit '(0 8))
      (with-page-delete-store
          (let ((*wal-dirty-resident-limit-pages* limit)
                (key (wal-page-key 1 0)))
            (let ((*backend* (make-backend :xid 45)) (*wal-row-page-write-p* nil))
              (rove:ok (heapam-delete-page-candidates 1 0 '(2) 45 0)))
            (let* ((queued (gethash key *wal-page-cache*))
                   (earlier (copy-seq (with-wal-page-state-lock (wal-dirty-read-reference key queued))))
                   (contributors *wal-page-cache-xids*)
                   (*wal-end-lsn* 2000)
                   (*wal-pending-page-publication*
                     (%make-wal-page-publication
                      :pages *wal-page-cache* :contributors contributors :state :pending
                      :incarnation *wal-storage-incarnation* :timeline *wal-insert-timeline* :terminal-end *wal-end-lsn*))
                   (*wal-pending-page-publication-tail* *wal-pending-page-publication*)
                   (*wal-page-cache* (make-wal-page-map 4))
                   (*wal-page-cache-xids* (make-wal-page-map 4)))
              (unwind-protect
                   (progn
                     (rove:ok (heapam-delete-page-candidates 1 0 '(1 3) 44 0))
                     (rove:ok (equal '(44 45 44) (loop for i from 1 to 3 collect (page-delete-xmax 0 i))))
                     (rove:ok (equalp earlier (with-wal-page-state-lock (wal-dirty-read-reference key queued))))
                     (rove:ok (equal '(0 1 45) (sort (copy-list (gethash key contributors)) #'<)))
                     (rove:ok (equal '(0 1 44 45) (sort (copy-list (gethash key *wal-page-cache-xids*)) #'<))))
                (with-wal-page-state-lock (wal-clear-page-cache))))))))

(rove:deftest page-delete-cancelled-waiting-for-publication-locks
    (with-page-delete-store
        (call-with-page-lock-pin
         1 :main 0
         (lambda (outer)
           (dolist (mutex (list (page-lock-mutex outer) *write-lock*))
             (let ((content (page-lock-mutex outer))
                   (cache *wal-page-cache*)
                   (contributors *wal-page-cache-xids*)
                   (snapshot *current-snapshot*)
                   (worker nil))
               (unwind-protect
                    (sb-thread:with-mutex (mutex)
                      (setf worker
                            (smgr-test-worker
                             (lambda ()
                               (let ((*wal-ready* t) (*wal-poisoned* nil) (*wal-dirty-store* nil)
                                                     (*backend* (make-backend :xid 44)) (*current-snapshot* snapshot)
                                                     (*wal-page-cache* cache) (*wal-page-cache-xids* contributors))
                                 (heapam-delete-page-candidates 1 0 '(1 3) 44 0)))))
                      (smgr-test-wait (lambda () (eq mutex (sb-thread::thread-waiting-for worker))))
                      (rove:ok (= 2 (with-smgr-lock (page-lock-users outer))))
                      (if (eq mutex content)
                          (rove:ok (null (sb-thread:mutex-owner *write-lock*)))
                          (rove:ok (eq worker (sb-thread:mutex-owner content))))
                      (rove:ok (null (sb-thread:mutex-owner *wal-lock*)))
                      (sb-thread:interrupt-thread worker (lambda () (throw 'smgr-cancel :cut)))
                      (rove:ok (eq :cut (smgr-test-join worker)))
                      (rove:ok (= 1 (page-lock-users outer)))
                      (rove:ok (sb-thread:holding-mutex-p mutex)))
                 (when worker (smgr-test-join worker)))
               (rove:ok (null (sb-thread:mutex-owner content)))))))
      (rove:ok (null *pinned-page-locks*))
      (rove:ok (zerop (hash-table-count *wal-page-cache*)))
      (rove:ok (= 3 (visibilitymap-status 1 0)))
      (rove:ok (heapam-delete-page-candidates 1 0 '(1 3) 44 0))
      (rove:ok (= 44 (page-delete-xmax 0 1)))))

(rove:deftest page-delete-interrupt-after-install-keeps-undo
    (with-page-delete-store
        (buf-write 1 0 (buf-read 1 0))
      (setf (backend-savepoints *backend*) (list :mark))
      (let ((retire (symbol-function 'wal-dirty-release-reference))
            (previous (gethash (wal-page-key 1 0) *wal-page-cache*))
            (observed nil))
        (flet ((retire-with-cancel (reference)
                 (when (eq reference previous)
                   (setf observed (and (sb-thread:holding-mutex-p *wal-lock*)
                                       (not (eq previous (gethash (wal-page-key 1 0) *wal-page-cache*)))
                                       (null (backend-heap-undo-log *backend*))))
                   (sb-thread:interrupt-thread sb-thread:*current-thread* (lambda () (throw 'post-install :cancel))))
                 (funcall retire reference)))
          (unwind-protect
               (progn
                 (setf (symbol-function 'wal-dirty-release-reference) #'retire-with-cancel)
                 (rove:ok (eq :cancel (catch 'post-install
                                        (heapam-delete-page-candidates 1 0 '(1 3) 44 0)))))
            (setf (symbol-function 'wal-dirty-release-reference) retire)))
        (rove:ok observed)
        (rove:ok (null *pinned-page-locks*))
        (rove:ok (null (sb-thread:mutex-owner *write-lock*)))
        (rove:ok (null (sb-thread:mutex-owner *wal-lock*)))
        (rove:ok (equal '(1) (backend-dirty-relations *backend*)))
        (rove:ok (= 2 (length (backend-heap-undo-log *backend*))))
        (rove:ok (equal '(44 0 44) (loop for i from 1 to 3 collect (page-delete-xmax 0 i))))
        (rove:ok (zerop (visibilitymap-status 1 0)))
        (undo-heap-to-savepoint nil)
        (rove:ok (equal '(0 0 0) (loop for i from 1 to 3 collect (page-delete-xmax 0 i)))))))

(rove:deftest page-delete-retries-the-original-candidates-on-a-hot-page
    (with-page-delete-store
        (let ((prepare (symbol-function 'prepare-heap-claims))
              (attempts 0)
              (locked nil))
          (setf (backend-savepoints *backend*) (list :mark))
          (flet ((supersede (&rest arguments)
                   (multiple-value-prog1
                       (apply prepare arguments)
                     (incf attempts)
                     (push (sb-thread:holding-mutex-p *write-lock*) locked)
                     (when (<= attempts 2)
                       (let* ((other (+ 44 attempts)) (*backend* (make-backend :xid other)))
                         (with-write-lock (heapam-set-xmax 1 0 (1+ attempts) other 0)))))))
            (unwind-protect
                 (progn
                   (setf (symbol-function 'prepare-heap-claims) #'supersede)
                   (rove:ok (heapam-delete-page-candidates 1 0 '(1) 44 0)))
              (setf (symbol-function 'prepare-heap-claims) prepare)))
          (rove:ok (equal locked '(t nil nil)))
          (rove:ok (null *pinned-page-locks*))
          (rove:ok (= 1 (length (backend-heap-undo-log *backend*))))
          (rove:ok (equal '(44 45 46) (loop for i from 1 to 3 collect (page-delete-xmax 0 i))))
          (rove:ok (equal '(1 44 45 46) (sort (copy-list (gethash (wal-page-key 1 0) *wal-page-cache-xids*)) #'<)))
          (undo-heap-to-savepoint nil)
          (rove:ok (equal '(0 45 46) (loop for i from 1 to 3 collect (page-delete-xmax 0 i)))))))

(rove:deftest page-delete-rejects-storage-replacement-during-preparation
    (with-page-delete-store
        (let ((prepare (symbol-function 'prepare-heap-claims))
              (replacement (buf-read 1 1))
              (attempts 0))
          (setf (backend-savepoints *backend*) (list :mark))
          (flet ((retire-source (&rest args)
                   (multiple-value-prog1
                       (apply prepare args)
                     (incf attempts)
                     (smgr-reset-fork 1 :main)
                     (smgr-write 1 0 replacement))))
            (unwind-protect
                 (progn
                   (setf (symbol-function 'prepare-heap-claims) #'retire-source)
                   (rove:ok (signals-sqlstate-p "40001" (heapam-delete-page-candidates 1 0 '(1 3) 44 0))))
              (setf (symbol-function 'prepare-heap-claims) prepare)))
          (rove:ok (= 1 attempts))
          (rove:ok (equalp replacement (buf-read 1 0)))
          (rove:ok (= 3 (visibilitymap-status 1 0)))
          (rove:ok (zerop (hash-table-count *wal-page-cache*)))
          (rove:ok (null (backend-heap-undo-log *backend*)))
          (rove:ok (null (backend-dirty-relations *backend*)))
          (rove:ok (null *pinned-page-locks*)))))
