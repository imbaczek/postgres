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

(rove:deftest heap-lock-retirement-keeps-one-mutex
    (with-smgr-test-store
        (dolist (key '(0 :extension))
          (let ((queued nil) (fresh nil) (entered nil) (mutex nil))
            (unwind-protect
                 (with-heap-page-lock (1 key)
                   (setf mutex (page-lock-mutex (first *held-heap-page-locks*))
                         queued (smgr-test-worker
                                 (lambda ()
                                   (signals-sqlstate-p
                                    "40001"
                                    (with-heap-page-lock (1 key) (setf entered t))))))
                   (smgr-test-wait (lambda () (eq mutex (sb-thread::thread-waiting-for queued))))
                   (smgr-reset-fork 1 :main)
                   (rove:ok (signals-sqlstate-p
                             "40001"
                             (with-heap-page-lock (1 key) (setf entered t))))
                   (setf fresh (smgr-test-worker (lambda () (with-heap-page-lock (1 key) :fresh))))
                   (smgr-test-wait (lambda () (eq mutex (sb-thread::thread-waiting-for fresh))))
                   (rove:ok (sb-thread:holding-mutex-p mutex)))
              (when queued (rove:ok (smgr-test-join queued)))
              (when fresh (rove:ok (eq :fresh (smgr-test-join fresh)))))
            (rove:ok (null entered))
            (rove:ok (null (sb-thread:mutex-owner mutex)))
            (rove:ok (null *pinned-page-locks*))))))

(defmacro with-page-insert-store (&body body)
  `(with-smgr-test-store
       (let ((*heap-fsms* (make-hash-table :test #'eql))
             (*wal-ready* t)
             (*wal-row-page-write-p* t)
             (*query-temp-directory* *pgdata*)
             (*wal-temp-cleanup-domain* nil)
             (columns (vector (make-pg-column :attnum 1 :type :int4)
                              (make-pg-column :attnum 2 :type :text))))
         (smgr-create 2)
         (unwind-protect (progn ,@body)
           (with-wal-page-state-lock (wal-clear-page-cache))))))

(rove:deftest heap-insert-owns-page-or-logical-extension
    (with-page-insert-store
        (let ((publish (symbol-function 'publish-heap-insert-page))
              (visits nil))
          (flet ((record-target (node block &rest args)
                   (let ((target (if (= block (buf-nblocks node)) :extension block)))
                     (push (list block target
                                 (with-smgr-lock
                                   (let ((lock (find-live-page-lock node :main target)))
                                     (and lock (sb-thread:holding-mutex-p (page-lock-mutex lock)))))
                                 (sb-thread:holding-mutex-p *write-lock*))
                           visits))
                   (apply publish node block args)))
            (unwind-protect
                 (progn
                   (setf (symbol-function 'publish-heap-insert-page) #'record-target)
                   (heapam-insert 2 columns #(1 "a") 44 0)
                   (heapam-insert 2 columns #(2 "b") 44 0)
                   (let ((tuple (form-heap-tuple #(3 "c") columns 44 0 0 0 0)))
                     (heapam-insert-formed-tuples 2 (list tuple) 44)
                     (heap-fsm-record-page (heap-fsm-for-relation 2) 0 0)
                     (heapam-insert-formed-tuples 2 (list tuple) 44)))
              (setf (symbol-function 'publish-heap-insert-page) publish)))
          (rove:ok (equal '((0 :extension t nil) (0 0 t nil) (0 0 t nil) (1 :extension t nil))
                          (nreverse visits)))
          (rove:ok (zerop (smgr-nblocks 2)))
          (rove:ok (= 2 (buf-nblocks 2)))
          (rove:ok (null *pinned-page-locks*)))))

(cl-spec:defproperty logical-heap-extension-preserves-insert-tids
    ((width (range integer 32 1850))
     (batch (range integer 2 12))
     (seed (range integer 0 65535)))
  (:about heapam-insert-formed-tuples)
  (:trials (:normal 48))
  (with-page-insert-store
      (let ((*wal-dirty-resident-limit-pages* (if (logbitp 0 seed) 0 16))
            (text (make-string width :initial-element #\x))
            (tids nil)
            (id 0))
        (loop for i from 1 to 5
              do (when (logbitp (+ 5 i) seed)
                   (heap-fsm-forget 2))
                 (if (logbitp i seed)
                     (let ((tuples (loop repeat batch collect
                                                      (form-heap-tuple (vector (incf id) text) columns 44 0 0 0 0))))
                       (setf tids (nconc tids (heapam-insert-formed-tuples 2 tuples 44))))
                     (multiple-value-bind (block slot)
                         (heapam-insert 2 columns (vector (incf id) text) 44 0)
                       (setf tids (nconc tids (list (cons block slot)))))))
        (and (null *pinned-page-locks*)
             (zerop (smgr-nblocks 2))
             (= (1+ (reduce #'max tids :key #'car)) (buf-nblocks 2))
             (= id (length tids) (length (remove-duplicates tids :test #'equal)))
             (loop for (block . slot) in tids for n from 1
                   for row = (heapam-get-tuple 2 block slot columns)
                   always (and row (= 44 (htup-xmin row)) (= block (htup-ctid-block row))
                               (= slot (htup-ctid-offnum row))
                               (equalp (vector n text) (htup-values row))))))))

(rove:deftest heap-scalar-and-bulk-inserts-follow-unapplied-extensions
    (unit-check-property 'logical-heap-extension-preserves-insert-tids :seed 7201411 :profile :normal :expected-trials 48))

(rove:deftest heap-update-never-waits-for-an-earlier-insert-page
    (dolist (busy '(t nil))
      (with-page-delete-store
          (let* ((*wal-ready* nil)
                 (*heap-fsms* (make-hash-table :test #'eql))
                 (fsm (make-heap-fsm))
                 (maps *heap-fsms*)
                 (columns (vector (make-pg-column :attnum 1 :type :int4)))
                 (old (loop for i from 1 to 2 collect (make-htup :block i :offnum 1)))
                 (new (loop for i from 11 to 12 collect (form-heap-tuple (vector i) columns 44 0 0 0 0)))
                 (snapshot *current-snapshot*)
                 (worker nil))
            (setf (gethash 1 maps) fsm)
            (heap-fsm-record-page fsm 0 300)
            (flet ((update-rows ()
                     (let ((*heap-fsms* maps) (*backend* (make-backend :xid 44)) (*current-snapshot* snapshot))
                       (heapam-update-page-candidates 1 old new 44 0))))
              (if busy
                  (unwind-protect
                       (with-heap-page-lock (1 0)
                         (setf worker (smgr-test-worker #'update-rows))
                         (rove:ok (equal '((3 . 1) (3 . 2)) (smgr-test-join worker))))
                    (when worker (smgr-test-join worker)))
                  (rove:ok (equal '((0 . 4) (0 . 5)) (update-rows)))))
            (loop for block from 1 to 2
                  for target = (heapam-get-tuple 1 block 1 columns)
                  for successor = (heapam-get-tuple 1 (htup-ctid-block target) (htup-ctid-offnum target) columns)
                  do (rove:ok (= 44 (htup-xmax target) (htup-xmin successor)))
                     (rove:ok (= (+ block 10) (aref (htup-values successor) 0)))
                     (rove:ok (zerop (visibilitymap-status 1 block))))
            (rove:ok (= (if busy 4 3) (buf-nblocks 1)))
            (rove:ok (null *pinned-page-locks*))))))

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

(rove:deftest heap-dml-cancelled-waiting-for-page-and-extension
    (with-page-delete-store
        (dolist (operation '(:delete :insert :update))
          (let ((block (if (eq operation :insert) :extension 0))
                (cache *wal-page-cache*)
                (contributors *wal-page-cache-xids*)
                (snapshot *current-snapshot*)
                (columns (vector (make-pg-column :attnum 1 :type :int4)))
                (worker nil))
            (flet ((mutate ()
                     (let ((*wal-ready* t) (*wal-poisoned* nil) (*wal-dirty-store* nil)
                                           (*backend* (make-backend :xid 44)) (*current-snapshot* snapshot)
                                           (*wal-page-cache* cache) (*wal-page-cache-xids* contributors)
                                           (*heap-fsms* (make-hash-table :test #'eql)))
                       ;; Do not seed the FSM from the three existing pages.
                       (setf (gethash 1 *heap-fsms*) (make-heap-fsm))
                       (ecase operation
                         (:delete (heapam-delete-page-candidates 1 0 '(1 3) 44 0))
                         (:insert (heapam-insert 1 columns #(11) 44 0))
                         (:update (heapam-update-page-candidates
                                   1 (list (make-htup :block 0 :offnum 1))
                                   (list (form-heap-tuple #(11) columns 44 0 0 0 0)) 44 0))))))
              (unwind-protect
                   (with-heap-page-lock (1 block)
                     (let* ((outer (first *held-heap-page-locks*))
                            (mutex (page-lock-mutex outer)))
                       (setf worker (smgr-test-worker #'mutate))
                       (smgr-test-wait (lambda () (eq mutex (sb-thread::thread-waiting-for worker))))
                       (rove:ok (= 2 (with-smgr-lock (page-lock-users outer))))
                       (rove:ok (null (sb-thread:mutex-owner *write-lock*)))
                       (rove:ok (null (sb-thread:mutex-owner *wal-lock*)))
                       (when (eq operation :update)
                         (let ((extension (with-smgr-lock
                                            (find :extension *pinned-page-locks* :key #'page-lock-block))))
                           (rove:ok (eq worker (sb-thread:mutex-owner (page-lock-mutex extension))))))
                       (sb-thread:interrupt-thread worker (lambda () (throw 'smgr-cancel :cut)))
                       (rove:ok (eq :cut (smgr-test-join worker)))
                       (rove:ok (= 1 (page-lock-users outer)))
                       (rove:ok (sb-thread:holding-mutex-p mutex))))
                (when worker (smgr-test-join worker)))))
          (rove:ok (null *pinned-page-locks*))
          (rove:ok (zerop (hash-table-count *wal-page-cache*)))
          (rove:ok (= 3 (visibilitymap-status 1 0))))
      (rove:ok (heapam-delete-page-candidates 1 0 '(1 3) 44 0))
      (rove:ok (= 44 (page-delete-xmax 0 1)))))

(rove:deftest heap-edits-reject-invalid-live-item-bounds
    (with-page-delete-store
        (dolist (offset (list (- +blcksz+ 3) +size-of-page-header+))
          (let ((page (buf-read 1 0)))
            (page-set-lp page 1 offset +lp-normal+ +size-of-heap-tuple-header+)
            (buf-write 1 0 page))
          (rove:ok (signals-sqlstate-p "XX001" (heapam-set-xmax 1 0 1 44 0)))
          (rove:ok (signals-sqlstate-p "XX001" (heapam-set-page-xmax 1 0 '(1) 44 0)))
          (rove:ok (signals-sqlstate-p "XX001" (heapam-delete-page-candidates 1 0 '(1) 44 0)))
          (rove:ok (null *pinned-page-locks*))
          (rove:ok (= 3 (visibilitymap-status 1 0))))))

(rove:deftest scalar-heap-cancellation-before-publication-leaves-no-undo
    (with-page-delete-store
        (setf (backend-savepoints *backend*) (list :mark))
      (let ((edit (symbol-function 'write-heap-delete-header)))
        (unwind-protect
             (progn
               (setf (symbol-function 'write-heap-delete-header)
                     (lambda (&rest args)
                       (apply edit args)
                       (throw 'private-edit :cancel)))
               (rove:ok (eq :cancel (catch 'private-edit (heapam-set-xmax 1 0 1 44 0)))))
          (setf (symbol-function 'write-heap-delete-header) edit)))
      (rove:ok (null (backend-heap-undo-log *backend*)))
      (rove:ok (null *pinned-page-locks*))
      (rove:ok (zerop (page-delete-xmax 0 1)))
      (rove:ok (= 3 (visibilitymap-status 1 0)))
      ;; A later rollback must leave the new writer's update chain alone.
      (let ((*backend* (make-backend :xid 45)))
        (heapam-set-xmax 1 0 1 45 0)
        (heapam-set-ctid 1 0 1 2 3))
      (undo-heap-to-savepoint nil)
      (let* ((columns (vector (make-pg-column :attnum 1 :type :int4)))
             (tuple (heapam-get-tuple 1 0 1 columns)))
        (rove:ok (= 45 (htup-xmax tuple)))
        (rove:ok (equal '(2 3) (list (htup-ctid-block tuple) (htup-ctid-offnum tuple)))))))

(rove:deftest page-delete-interrupt-after-install-keeps-undo
    (dolist (scalar-p '(nil t))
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
                                          (if scalar-p
                                              (heapam-set-xmax 1 0 1 44 0)
                                              (heapam-delete-page-candidates 1 0 '(1 3) 44 0))))))
              (setf (symbol-function 'wal-dirty-release-reference) retire)))
          (rove:ok observed)
          (rove:ok (null *pinned-page-locks*))
          (rove:ok (null (sb-thread:mutex-owner *write-lock*)))
          (rove:ok (null (sb-thread:mutex-owner *wal-lock*)))
          (rove:ok (equal '(1) (backend-dirty-relations *backend*)))
          (rove:ok (= (if scalar-p 1 2) (length (backend-heap-undo-log *backend*))))
          (rove:ok (equal (if scalar-p '(44 0 0) '(44 0 44)) (loop for i from 1 to 3 collect (page-delete-xmax 0 i))))
          (rove:ok (zerop (visibilitymap-status 1 0)))
          (undo-heap-to-savepoint nil)
          (rove:ok (equal '(0 0 0) (loop for i from 1 to 3 collect (page-delete-xmax 0 i))))))))

(rove:deftest page-delete-retries-the-original-candidates-on-a-hot-page
    (with-page-delete-store
        (let ((prepare (symbol-function 'prepare-heap-claims))
              (writer *backend*)
              (attempts 0)
              (locked nil))
          (setf (backend-savepoints *backend*) (list :mark))
          (flet ((supersede (&rest arguments)
                   (multiple-value-prog1
                       (apply prepare arguments)
                     ;; Scalar edits share PREPARE. Inject a competing writer
                     ;; only into the original backend's attempts.
                     (when (eq writer *backend*)
                       (incf attempts)
                       (rove:ok (not (sb-thread:holding-mutex-p *write-lock*)))
                       (push (mapcar #'page-lock-block *held-heap-page-locks*) locked)
                       (when (<= attempts 2)
                         (let* ((other (+ 44 attempts)) (*backend* (make-backend :xid other)))
                           (heapam-set-xmax 1 0 (1+ attempts) other 0)))))))
            (unwind-protect
                 (progn
                   (setf (symbol-function 'prepare-heap-claims) #'supersede)
                   (rove:ok (heapam-delete-page-candidates 1 0 '(1) 44 0)))
              (setf (symbol-function 'prepare-heap-claims) prepare)))
          (rove:ok (equal locked '((0) nil nil)))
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
