;;;; smgr-tests.lisp -- fork ownership and file lifecycle.

(in-package #:pg)

(cl-spec:defproperty displaced-octets-preserve-file-slices
    ((start (range integer 1 32)) (n (range integer 1 32768)))
  (:about port-transfer-file-bytes)
  (:trials (:normal 64))
  (uiop:with-temporary-file (:stream stream :direction :io :element-type '(unsigned-byte 8))
    (let* ((fd (sb-sys:fd-stream-fd stream))
           (source (make-array (+ start n 17) :element-type '(unsigned-byte 8) :initial-element 7))
           (span (make-array (+ n 17) :element-type '(unsigned-byte 8)
                                      :displaced-to source :displaced-index-offset start))
           (part (make-array (+ n 8) :element-type '(unsigned-byte 8) :fill-pointer n
                                     :displaced-to span :displaced-index-offset 3))
           (target (make-array (+ n 4) :element-type '(unsigned-byte 8) :initial-element 19))
           (sink (make-array (+ n 2) :element-type '(unsigned-byte 8)
                                     :displaced-to target :displaced-index-offset 2)))
      (dotimes (i n)
        (setf (aref part i) (mod (+ start i) 256)))
      (and (= n (port-transfer-file-bytes fd part n 5 t))
           (zerop (file-position stream))
           (= n (port-transfer-file-bytes fd sink (+ n 2) 5 nil))
           (zerop (file-position stream))
           (null (mismatch part target :start2 2 :end2 (+ n 2)))
           (every (lambda (index) (= 19 (aref target index)))
                  (list 0 1 (+ n 2) (+ n 3)))
           ;; START is relative to each view, including the nested backing offset.
           (progn (fill target 19)
                  (= n (port-transfer-file-bytes fd span n 7 t 3)))
           (= n (port-transfer-file-bytes fd sink (1+ n) 7 nil 1))
           (null (mismatch part target :start2 3 :end2 (+ n 3)))
           (every (lambda (index) (= 19 (aref target index)))
                  (list 0 1 2 (+ n 3)))
           (zerop (file-position stream))))))

(rove:deftest displaced-octet-file-io
    (unit-check-property 'displaced-octets-preserve-file-slices
                         :seed 7622 :profile :normal :expected-trials 64))

(rove:deftest positional-scalar-transfer-retries-and-fails-at-the-current-byte
    (let ((bytes (make-array 20 :element-type '(unsigned-byte 8)))
          (calls nil))
      (sb-sys:with-pinned-objects (bytes)
        (let ((base (sb-sys:vector-sap bytes)))
          (flet ((transfer (address count position)
                   (push (list (sb-sys:sap- address base) count position) calls)
                   (case (length calls)
                     (1 3)
                     (2 (sb-alien:set-errno sb-posix:eintr) -1)
                     (3 5)
                     (otherwise count))))
            (rove:ok (= 16 (port-transfer-file-span (sb-sys:sap+ base 2) 16 101 t #'transfer)))
            (rove:ok (equal (reverse calls) '((2 16 101) (5 13 104) (5 13 104) (10 8 109)))))
          (flet ((failure (address count position)
                   (declare (ignore address count))
                   (if (= position 101)
                       3
                       (progn (sb-alien:set-errno sb-posix:eio) -1)))
                 (no-progress (address count position)
                   (declare (ignore address count))
                   (if (= position 101) 3 0)))
            (let ((message (handler-case (port-transfer-file-span base 16 101 t #'failure)
                             (simple-error (e) (princ-to-string e)))))
              (rove:ok (equal message (format nil "positional file write failed at byte 104 (errno ~d)"
                                              sb-posix:eio))))
            (rove:ok (rove:signals (port-transfer-file-span base 16 101 t #'no-progress) 'simple-error))
            (rove:ok (= 3 (port-transfer-file-span base 16 101 nil #'no-progress))))))))

(cl-spec:defproperty smgr-fork-reopen-preserves-images
    ((seed (range integer 1 2147483647)))
  (:about smgr-reset-fork)
  (:trials (:normal 48))
  (with-test-temp-dir (root "pg-fork-model-")
    (with-test-wal-env ()
      (let ((*pgdata* root)
            (*wal-control-metadata* nil)
            (images (make-array 2 :initial-element nil))
            (node 831)
            (page (page-init (make-page))))
        (unwind-protect
             (progn
               (smgr-create node)
               (loop repeat 16
                     for i from 1
                     for state = seed then (mod (+ 12345 (* state 1103515245)) 2147483648)
                     for slot = (ldb (byte 1 14) state)
                     for fork = (if (zerop slot) :main :visibility)
                     for markers = (aref images slot)
                     always
                     (progn
                       (case (ldb (byte 3 19) state)
                         (0 (smgr-forget node))
                         (1 (smgr-close-all))
                         (2 (smgr-fsync-all))
                         (3 (smgr-fsync node fork))
                         (4 (smgr-reset-fork node fork)
                          (setf (aref images slot) nil))
                         (otherwise
                          (setf (aref page 100) i)
                          (if (and markers (logbitp 23 state))
                              (progn
                                (smgr-write node 0 page fork)
                                (setf (car markers) i))
                              (let ((block (smgr-extend node page fork)))
                                (assert (= block (length markers)))
                                (setf (aref images slot) (append markers (list i)))))))
                       (loop for f in '(:main :visibility)
                             for expected across images
                             always (and (= (length expected) (smgr-nblocks node f))
                                         (loop for marker in expected for block from 0
                                               always (= marker (aref (smgr-read node block f) 100))))))))
          (smgr-close-all))))))

(defun smgr-test-wait (condition)
  (unless (sb-ext:wait-for (funcall condition) :timeout 4)
    (error "storage barrier not reached ~S" (smgr-test-owners))))

(defun smgr-test-join (worker)
  (let ((result (sb-thread:join-thread worker :timeout 5 :default :timeout)))
    (when (eq :timeout result)
      (error "storage worker did not finish ~S" (smgr-test-owners)))
    (when (typep result 'error) (error result))
    result))

(defun smgr-test-worker (operation)
  "Use the same physical store in a helper thread. Keep WAL offline there
so the test can control file ownership independently of WAL publication."
  (let ((root *pgdata*) (streams *relation-streams*) (incarnation *wal-storage-incarnation*)
                        (capacity *smgr-clean-limit-pages*) (borrows *buf-borrowed-pages*))
    (sb-thread:make-thread
     (lambda ()
       (let ((*pgdata* root) (*relation-streams* streams)
                             (*wal-ready* nil) (*wal-control-metadata* nil)
                             (*wal-storage-incarnation* incarnation) (*smgr-clean-limit-pages* capacity)
                             (*buf-borrowed-pages* borrows))
         (handler-case (catch 'smgr-cancel (funcall operation))
           (error (condition) condition))))
     :name "smgr test worker")))

(defun smgr-test-page (marker)
  (let ((page (page-init (make-page))))
    (setf (aref page 100) marker)
    page))

(defmacro with-smgr-test-store (&body body)
  `(with-test-temp-dir (root "pg-smgr-race-")
     (with-test-wal-env ()
       (let ((*pgdata* root) (*wal-control-metadata* nil) (*wal-poisoned* nil)
                             (*wal-clean-read-token* nil) (*wal-pending-page-publication* nil)
                             (*wal-pending-page-publication-tail* nil)
                             (*wal-storage-incarnation* (list :test))
                             (*buf-borrowed-pages* (make-hash-table :test #'eq)))
         (unwind-protect
              (progn
                (smgr-create 1)
                (smgr-write 1 0 (smgr-test-page 11))
                ,@body)
           (smgr-close-all))))))

(defun smgr-test-gate (symbol operation during &optional (skip 0))
  "Stop a transfer within OPERATION after SKIP earlier calls to SYMBOL.
The second worker can use the same primitive while the first is paused."
  (let ((old (symbol-function symbol))
        (entered (sb-thread:make-semaphore))
        (release (sb-thread:make-semaphore))
        (worker nil))
    (flet ((gate (&rest arguments)
             (multiple-value-prog1
                 (apply old arguments)
               (when (zerop skip)
                 (setf (symbol-function symbol) old)
                 (assert (not (sb-thread:holding-mutex-p *smgr-lock*)))
                 (sb-thread:signal-semaphore entered)
                 (unless (sb-thread:wait-on-semaphore release :timeout 12)
                   (error "transfer not released ~S" (smgr-test-owners))))
               (decf skip))))
      (unwind-protect
           (progn
             (setf (symbol-function symbol) #'gate
                   worker (smgr-test-worker operation))
             (unless (sb-thread:wait-on-semaphore entered :timeout 4)
               (error "transfer did not reach ~S ~S" symbol (smgr-test-owners)))
             (funcall during worker))
        (setf (symbol-function symbol) old)
        (sb-thread:signal-semaphore release)
        (when worker (smgr-test-join worker))))))

(rove:deftest smgr-separate-forks-overlap
    (dolist (symbol '(smgr-read-page smgr-start-write))
      (with-smgr-test-store
          (smgr-create 2)
        (let ((reader (eq symbol 'smgr-read-page))
              (seen nil))
          (smgr-test-gate
           symbol
           (lambda ()
             (if reader
                 (setf seen (aref (smgr-read 1 0) 100))
                 (smgr-write 1 0 (smgr-test-page 12))))
           (lambda (owner)
             (let* ((file (with-smgr-lock (gethash '(1 :main) *relation-streams*)))
                    (waiter (smgr-test-worker (lambda () (smgr-read 1 0)))))
               (smgr-test-wait (lambda () (with-smgr-lock (= 2 (smgr-fork-users file)))))
               (rove:ok (eq owner (sb-thread:mutex-owner (smgr-fork-mutex file))))
               (sb-thread:interrupt-thread waiter (lambda () (throw 'smgr-cancel :cancelled)))
               (rove:ok (eq :cancelled (smgr-test-join waiter)))
               (rove:ok (= 1 (with-smgr-lock (smgr-fork-users file))))
               (rove:ok
                (equal '(13 14)
                       (smgr-test-join
                        (smgr-test-worker
                         (lambda ()
                           (smgr-write 1 0 (smgr-test-page 13) :visibility)
                           (smgr-write 2 0 (smgr-test-page 14))
                           (smgr-fsync 2)
                           (list (aref (smgr-read 1 0 :visibility) 100)
                                 (aref (smgr-read 2 0) 100)))))))
               (rove:ok (eq owner (sb-thread:mutex-owner (smgr-fork-mutex file)))))))
          (when reader (rove:ok (eql seen 11)))
          (rove:ok (= (if reader 11 12) (aref (smgr-read 1 0) 100)))
          (rove:ok (zerop *smgr-users*))))))

(rove:deftest smgr-interrupt-cannot-strand-a-pin
    (with-smgr-test-store
        (let ((old (symbol-function 'make-smgr-fork)) (observed nil))
          (unwind-protect
               (progn
                 (setf (symbol-function 'make-smgr-fork)
                       (lambda (&rest args)
                         (prog1 (apply old args)
                           (sb-thread:interrupt-thread
                            sb-thread:*current-thread*
                            (lambda ()
                              (setf observed (list *smgr-users* (sb-thread:holding-mutex-p *smgr-lock*)))
                              (throw 'smgr-cancel :cut))))))
                 (rove:ok (eq :cut (catch 'smgr-cancel (smgr-fsync 2) :unexpected))))
            (setf (symbol-function 'make-smgr-fork) old))
          (rove:ok (equal '(1 nil) observed))
          (rove:ok (zerop *smgr-users*))
          (rove:ok (not (gethash '(2 :main) *relation-streams*)))
          (sb-sys:without-interrupts
            (with-smgr-fork (file 1 :main)
              (rove:ok (not sb-sys:*interrupts-enabled*)))))))

(rove:deftest smgr-store-drain-waits-and-unwinds
    (dolist (mode '(:sync :close :cancel))
      (with-smgr-test-store
          (smgr-create 2)
        (let ((drainer nil) (reader nil) (old nil))
          (with-smgr-fork (held 1 :main)
            (setf old (smgr-fork-stream held)
                  drainer (smgr-test-worker
                           (lambda ()
                             (if (eq mode :sync) (smgr-fsync-all) (smgr-close-all))
                             :drained)))
            (smgr-test-wait (lambda () (with-smgr-lock *smgr-drain*)))
            (rove:ok (eq drainer (sb-thread:mutex-owner *smgr-lifecycle-lock*)))
            (rove:ok (open-stream-p old))
            (let ((ready (sb-thread:make-semaphore))
                  (wait (symbol-function 'smgr-wait-for-drain)))
              (unwind-protect
                   (progn
                     (setf (symbol-function 'smgr-wait-for-drain)
                           (lambda ()
                             (sb-thread:signal-semaphore ready)
                             (funcall wait))
                           reader (smgr-test-worker (lambda () (smgr-nblocks 2))))
                     (assert (sb-thread:wait-on-semaphore ready :timeout 4)))
                (setf (symbol-function 'smgr-wait-for-drain) wait)))
            (rove:ok (= 1 (with-smgr-lock *smgr-users*)))
            (when (eq mode :cancel)
              (sb-thread:interrupt-thread drainer (lambda () (throw 'smgr-cancel :aborted)))
              (rove:ok (eq :aborted (smgr-test-join drainer)))
              (rove:ok (zerop (smgr-test-join reader)))
              (rove:ok (null *smgr-drain*))))
          (unless (eq mode :cancel)
            (rove:ok (eq :drained (smgr-test-join drainer)))
            (rove:ok (zerop (smgr-test-join reader))))
          (rove:ok (eq (not (eq mode :close)) (open-stream-p old)))
          (rove:ok (= 11 (aref (smgr-read 1 0) 100)))
          (rove:ok (and (zerop *smgr-users*) (null *smgr-drain*)
                        (null (sb-thread:mutex-owner *smgr-lifecycle-lock*))))))))

(rove:deftest smgr-reopen-follows-reset-forget-and-fsync
    (dolist (mode '(:truncate :delete :sync))
      (with-smgr-test-store
          (smgr-write 1 0 (smgr-test-page 15) :visibility)
        (let* ((file (gethash '(1 :main) *relation-streams*))
               (old (smgr-fork-stream file))
               (opener nil))
          (smgr-test-gate
           (ecase mode
             (:truncate 'smgr-open-fork)
             (:delete 'smgr-close-fork)
             (:sync 'fsync-stream))
           (lambda ()
             (ecase mode
               (:truncate (smgr-reset-fork 1 :main))
               (:delete (smgr-forget 1 :delete t))
               (:sync (smgr-fsync 1))))
           (lambda (owner)
             (setf opener
                   (smgr-test-worker
                    (lambda ()
                      (when (eq mode :delete) (smgr-create 1))
                      (smgr-extend 1 (smgr-test-page 22)))))
             (smgr-test-wait (lambda () (with-smgr-lock (= 2 (smgr-fork-users file)))))
             (rove:ok (eq owner (sb-thread:mutex-owner (smgr-fork-mutex file))))
             (rove:ok (eq (eq mode :sync) (open-stream-p old))))
           (if (eq mode :truncate) 1 0))
          (let ((first (if (eq mode :sync) 1 0)))
            (rove:ok (= first (smgr-test-join opener)))
            (rove:ok (eq (eq mode :sync) (open-stream-p old)))
            (rove:ok (zerop *smgr-users*))
            (smgr-close-all)
            (rove:ok (= (1+ first) (smgr-nblocks 1)))
            (rove:ok (= 22 (aref (smgr-read 1 first) 100)))
            (if (eq mode :delete)
                (rove:ok (zerop (smgr-nblocks 1 :visibility)))
                (rove:ok (= 15 (aref (smgr-read 1 0 :visibility) 100)))))))))

(rove:deftest smgr-concurrent-fills-cannot-reuse-a-borrow
    (with-smgr-test-store
        (let ((*smgr-clean-limit-pages* 1)
              (*smgr-clean-read-spare* (make-page))
              (first nil))
          (smgr-create 2)
          (smgr-write 2 0 (smgr-test-page 22))
          (with-buf-page-handle (held)
            (smgr-test-gate
             'smgr-read-page
             (lambda ()
               (with-buf-read-page (page 1 0)
                 (setf first page)))
             (lambda (owner)
               (declare (ignore owner))
               (buf-acquire-read-page held 2 0)))
            (let ((second (buf-page-handle-page held)))
              (rove:ok (not (eq first second)))
              (rove:ok (equalp first (smgr-test-page 11)))
              (rove:ok (equalp second (smgr-test-page 22)))
              (rove:ok (buf-page-borrowed-p second))
              (with-buf-read-page (again 2 0)
                (rove:ok (eq again second)))))
          (rove:ok (zerop (hash-table-count *buf-borrowed-pages*))))))

(rove:deftest smgr-partial-write-retires-the-old-cache-entry
    (with-smgr-test-store
        (with-buf-read-page (held 1 0)
          (let ((old (symbol-function 'write-page)))
            (unwind-protect
                 (progn
                   (setf (symbol-function 'write-page)
                         (lambda (stream block page)
                           (assert (zerop block))
                           (assert (file-position stream 100))
                           (write-byte (aref page 100) stream)
                           (finish-output stream)
                           (throw 'smgr-cancel :cut)))
                   (rove:ok (eq :cut (catch 'smgr-cancel (smgr-write 1 0 (smgr-test-page 33))))))
              (setf (symbol-function 'write-page) old)))
          (rove:ok (zerop *smgr-users*))
          (with-buf-read-page (current 1 0)
            (rove:ok (= 11 (aref held 100)))
            (rove:ok (= 33 (aref current 100)))))))

(rove:deftest smgr-cold-read-rechecks-home-and-wal
    (dolist (mode '(:active :pending :retired :corrupt :reopen :eof :truncate))
      (dolist (scratch (list nil (make-page)))
        (with-smgr-test-store
            (let* ((*wal-ready* t)
                   (*wal-end-lsn* 30)
                   (old (symbol-function 'smgr-unpin-fork))
                   (ran nil)
                   (block (if (eq mode :eof) 1 0))
                   (key (wal-page-key 1 block))
                   (new (smgr-test-page 33)))
              (when (eq mode :corrupt) (smgr-write 1 0 (make-page)))
              (flet ((supersede (file)
                       (funcall old file)
                       (setf (symbol-function 'smgr-unpin-fork) old
                             ran t)
                       ;; Between release of the file position and reacquiring WAL.
                       (assert (and (zerop *smgr-users*)
                                    (not (sb-thread:holding-mutex-p *wal-lock*))))
                       (ecase mode
                         (:active (wal-buffer-write 1 0 new))
                         (:pending
                          (let ((pages (make-hash-table :test #'equal)))
                            (setf (gethash key pages) new
                                  *wal-pending-page-publication*
                                  (%make-wal-page-publication
                                   :pages pages :contributors *wal-page-cache-xids*
                                   :state :pending :incarnation *wal-storage-incarnation*
                                   :timeline *wal-insert-timeline* :terminal-end 20)
                                  *wal-pending-page-publication-tail* *wal-pending-page-publication*)))
                         (:retired
                          (wal-buffer-write 1 0 new)
                          (smgr-write 1 0 new)
                          (with-wal-page-state-lock (wal-clear-page-cache)))
                         (:corrupt (smgr-write 1 0 new))
                         (:reopen
                          (smgr-forget 1 :delete t)
                          (smgr-create 1)
                          (smgr-write 1 0 new))
                         (:eof (assert (= 1 (smgr-extend 1 new))))
                         (:truncate (smgr-reset-fork 1 :main)))))
                (unwind-protect
                     (progn
                       (setf (symbol-function 'smgr-unpin-fork) #'supersede)
                       (with-buf-read-page (page 1 block :main scratch)
                         (rove:ok ran)
                         (rove:ok (if (eq mode :truncate) (null page) (equalp new page))))
                       (with-buf-read-page (page 1 block)
                         (rove:ok (if (eq mode :truncate) (null page) (equalp new page))))
                       (rove:ok (zerop (hash-table-count *buf-borrowed-pages*))))
                  (setf (symbol-function 'smgr-unpin-fork) old)
                  (with-wal-page-state-lock (wal-clear-page-cache)))))))))

(rove:deftest smgr-rejects-late-write-admission
    (dolist (mode '(:scalar :vector :reopen :reset :close))
      (with-smgr-test-store
          (let ((page (smgr-test-page 21)) (next (smgr-test-page 34)))
            (multiple-value-bind (ignored file version) (smgr-write 1 0 page)
              (declare (ignore ignored))
              (ecase mode
                (:scalar (smgr-write 1 0 next))
                (:vector (smgr-write-page-run 1 0 :main next 1))
                (:reopen (smgr-forget 1) (smgr-write 1 0 next))
                (:reset (smgr-reset-fork 1 :main))
                (:close (smgr-close-all)))
              (rove:ok (not (smgr-admit-written-clean-page (wal-page-key 1 0) (make-page)
                                                           page 0 *wal-storage-incarnation* file version)))
              (with-buf-read-page (current 1 0)
                (rove:ok (case mode
                           (:close (equalp page current))
                           (:reset (null current))
                           (otherwise (equalp next current))))))))))

(rove:deftest smgr-scratch-honors-a-clean-interval
    (with-smgr-test-store
        (let* ((*wal-ready* t)
               (scratch (make-page))
               (token (with-wal-page-state-lock (wal-clean-token-under-lock))))
          (with-smgr-lock (smgr-ensure-clean-domain-locked *wal-storage-incarnation*))
          (let ((*lock-observation* (make-lock-observation)))
            (with-buf-read-page (page 1 0 :main scratch)
              (rove:ok (eq scratch page))
              (rove:ok (= 11 (aref page 100))))
            (let ((data (lock-observation-snapshot *lock-observation*)))
              (rove:ok (zerop (reduce #'+ (third (assoc :wal-page data)))))
              (rove:ok (= 1 (reduce #'+ (third (assoc :smgr-io data)))))))
          ;; An empty terminal can replace the cache and later recycle the
          ;; same map without an intervening dirty install.
          (with-wal-page-state-lock
            (let ((pages *wal-page-cache*) (contributors *wal-page-cache-xids*))
              (wal-install-dirty-cache-replacement-under-lock (make-wal-page-map 4) (make-wal-page-map 4))
              (wal-install-dirty-cache-replacement-under-lock pages contributors)
              (rove:ok (null *wal-clean-read-token*))
              (rove:ok (not (eq token (wal-clean-token-under-lock))))))
          (with-buf-read-page (held 1 0)
            (with-buf-read-page (hit 1 0 :main scratch)
              (rove:ok (eq hit held))
              (rove:ok (buf-page-borrowed-p hit)))))))

(rove:deftest smgr-scratch-drops-a-page-superseded-during-transfer
    (with-smgr-test-store
        (let ((pages *wal-page-cache*) (contributors *wal-page-cache-xids*)
                                       (store nil) (result nil))
          ;; Both helper threads see the global token and the same isolated
          ;; maps. The driver thread has its own dynamically bound token.
          (flet ((run (function)
                   (let ((*backend* (make-backend :xid 44))
                         (*wal-ready* t) (*wal-poisoned* nil) (*wal-dirty-store* nil)
                         (*wal-pending-page-publication* nil) (*wal-pending-page-publication-tail* nil)
                         (*wal-page-cache* pages) (*wal-page-cache-xids* contributors))
                     (funcall function))))
            (with-smgr-lock (smgr-ensure-clean-domain-locked *wal-storage-incarnation*))
            (unwind-protect
                 (smgr-test-gate
                  'smgr-read-page
                  (lambda ()
                    (run (lambda ()
                           (with-wal-page-state-lock (assert (wal-clean-token-under-lock)))
                           (with-buf-read-page (page 1 0 :main (make-page))
                             (setf result (aref page 100))))))
                  (lambda (reader)
                    (let ((file (with-smgr-lock (gethash '(1 :main) *relation-streams*))))
                      (rove:ok (eq reader (sb-thread:mutex-owner (smgr-fork-mutex file))))
                      (rove:ok (not (eq reader (sb-thread:mutex-owner *wal-lock*))))
                      (smgr-test-join
                       (smgr-test-worker
                        (lambda ()
                          (run (lambda ()
                                 (assert *wal-clean-read-token*)
                                 (wal-buffer-write 1 0 (smgr-test-page 66))
                                 (setf store *wal-dirty-store*)
                                 (assert (null *wal-clean-read-token*))))))))))
              (let ((*wal-dirty-store* store))
                (with-wal-page-state-lock (wal-clear-page-cache)))))
          (rove:ok (eql result 66))
          (rove:ok (= 11 (aref (smgr-read 1 0) 100)))
          (rove:ok (zerop (hash-table-count *buf-borrowed-pages*))))))

(rove:deftest smgr-interrupted-io-owner-unblocks-close
    (with-smgr-test-store
        (let ((file (gethash '(1 :main) *relation-streams*)))
          (smgr-test-gate
           'smgr-read-page
           (lambda () (smgr-read 1 0))
           (lambda (owner)
             (let ((closer (smgr-test-worker (lambda () (smgr-close-all) :closed))))
               (smgr-test-wait (lambda () (with-smgr-lock *smgr-drain*)))
               (rove:ok (eq owner (sb-thread:mutex-owner (smgr-fork-mutex file))))
               (sb-thread:interrupt-thread owner (lambda () (throw 'smgr-cancel :cut)))
               (rove:ok (eq :cut (smgr-test-join owner)))
               (rove:ok (eq :closed (smgr-test-join closer))))))
          (rove:ok (and (zerop *smgr-users*) (null *smgr-drain*) (null (smgr-fork-stream file))))
          (rove:ok (= 11 (aref (smgr-read 1 0) 100))))))

(rove:deftest smgr-scratch-identifies-the-exact-wal-page
    (with-smgr-test-store
        (loop for (node fork) in '((1 :main) (1073741824 :main) (1 :visibility))
              do
                 (unless (= node 1) (smgr-create node))
                 (smgr-write node 0 (smgr-test-page 17) fork)
                 (let ((*wal-ready* t) (handle (make-buf-page-handle)))
                   (unwind-protect
                        (with-buf-read-page (page node 0 fork (make-page) handle)
                          (flet ((current (n f)
                                   (with-write-lock
                                     (with-wal-page-state-lock
                                       (buf-clean-source-current-p handle page n 0 f)))))
                            (rove:ok (current node fork))
                            (rove:ok (not (current (1+ node) fork)))
                            (rove:ok (not (current node (if (eq fork :main) :visibility :main))))
                            (wal-buffer-write node 0 (smgr-test-page 27) fork)
                            (rove:ok (not (current node fork)))
                            (rove:ok (= 17 (aref page 100)))))
                     (with-wal-page-state-lock (wal-clear-page-cache)))))))

(rove:deftest smgr-writer-copies-current-read-ahead
    (with-smgr-test-store
        (let* ((*wal-ready* t)
               (*smgr-clean-limit-pages* 0)
               (scratch (make-page))
               (*smgr-read-window* (make-smgr-read-window scratch 4))
               (*smgr-claim-window* *smgr-read-window*)
               (read-home (symbol-function 'smgr-read-home-page))
               (reads 0))
          (dotimes (i 4) (smgr-write 1 i (smgr-test-page (+ i 10))))
          (with-buf-read-page (held 1 0 :main scratch)
            (rove:ok (eq scratch held))
            (rove:ok (smgr-window-covers-p *smgr-read-window* 2))
            (flet ((current ()
                     (with-smgr-lock (smgr-main-window-hit-locked *smgr-claim-window* 1 2))))
              (rove:ok (current))
              (let ((*smgr-drain* t)) (rove:ok (not (current))))
              (let ((*pgdata* nil)) (rove:ok (not (current)))))
            (unwind-protect
                 (progn
                   (setf (symbol-function 'smgr-read-home-page)
                         (lambda (&rest args) (incf reads) (apply read-home args)))
                   (let ((owned (buf-read 1 2)))
                     (rove:ok (= 12 (aref owned 100)))
                     (setf (aref owned 100) 99))
                   (rove:ok (= 12 (aref (buf-read 1 2) 100)))
                   (rove:ok (zerop reads))
                   (rove:ok (zerop (smgr-read-window-previous-block *smgr-read-window*)))
                   (wal-buffer-write 1 1 (smgr-test-page 31))
                   (rove:ok (= 31 (aref (buf-read 1 1) 100)))
                   (smgr-write 1 2 (smgr-test-page 52))
                   (rove:ok (= 52 (aref (buf-read 1 2) 100)))
                   (rove:ok (= 1 reads))
                   (rove:ok (= 10 (aref held 100))))
              (setf (symbol-function 'smgr-read-home-page) read-home)
              (with-wal-page-state-lock (wal-clear-page-cache)))))))

(rove:deftest smgr-read-ahead-rechecks-fork-and-wal
    (with-smgr-test-store
        (let* ((*wal-ready* t)
               (*smgr-clean-limit-pages* 4)
               (window (make-sequential-scan-window 10))
               (samples (make-lock-observation)))
          (dotimes (i 10) (smgr-write 1 i (smgr-test-page (+ i 10))))
          (flet ((fetch (node block)
                   (with-buf-page-handle (handle)
                     (let ((page (buf-acquire-scan-page handle node block window)))
                       (and page (aref page 100))))))
            (let ((*lock-observation* samples))
              (rove:ok (= 10 (fetch 1 0)))
              (rove:ok (null (smgr-read-window-bytes window)))
              (rove:ok (= 11 (fetch 1 1)))
              (rove:ok (smgr-read-window-bytes window))
              (rove:ok (= 12 (fetch 1 2))))
            (rove:ok (= 2 (reduce #'+ (third (assoc :smgr-io (lock-observation-snapshot samples))))))
            ;; The remaining private bytes are no longer the newest source.
            (wal-buffer-write 1 3 (smgr-test-page 33))
            (unwind-protect
                 (progn
                   (rove:ok (= 33 (fetch 1 3)))
                   ;; A dirty sibling forbids a clean WAL interval. Block 4
                   ;; is still current in the window, without another file pin.
                   (let ((*lock-observation* (make-lock-observation)))
                     (rove:ok (= 14 (fetch 1 4)))
                     (let ((data (lock-observation-snapshot *lock-observation*)))
                       (rove:ok (zerop (reduce #'+ (third (assoc :smgr-io data))))))))
              (with-wal-page-state-lock (wal-clear-page-cache)))
            (smgr-write 1 5 (smgr-test-page 55))
            (rove:ok (= 55 (fetch 1 5)))
            (smgr-create 2)
            (dotimes (i 10) (smgr-write 2 i (smgr-test-page (+ i 20))))
            (rove:ok (= 55 (fetch 1 5)))
            (rove:ok (= 16 (fetch 1 6)))
            (rove:ok (= 27 (fetch 2 7)))
            (smgr-reset-fork 1 :main)
            (rove:ok (null (fetch 1 7)))))))
