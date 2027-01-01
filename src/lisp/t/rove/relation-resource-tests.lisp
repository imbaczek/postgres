(in-package #:pg)

(declaim (special *relation-lock-object-limit* *relation-lock-owner-limit* *relation-resource-requests*))

(defun call-with-relation-resource-fixture (function &key (objects 8) (owners 16))
  (let ((*relation-lock-object-limit* objects)
        (*relation-lock-owner-limit* owners)
        (*relation-resource-requests* (make-hash-table :test #'eq))
        (*relation-writers* (make-hash-table :test #'eql))
        (*relation-readers* (make-hash-table :test #'eql))
        (*relation-builders* (make-hash-table :test #'eql))
        (*relation-reader-blockers* (make-hash-table :test #'eql))
        (*relation-build-groups* (make-hash-table :test #'eq))
        (*relation-maintainers* (make-hash-table :test #'eql))
        (*recovery-reader-xids* (make-hash-table :test #'eql))
        (*active-xids* nil)
        (*wal-xid-first-lsn* (make-hash-table :test #'eql))
        (*logical-capture-xid-modes* (make-hash-table :test #'eql))
        (*logical-binary-required-xids* (make-hash-table :test #'eql))
        (*backend* nil))
    (funcall function)))

(defun relation-resource-error (function)
  (handler-case (progn (funcall function) nil)
    (pg-error (condition) condition)))

(defun call-with-reader-slot-fixture (function)
  (call-with-relation-resource-fixture
   (lambda ()
     (let ((*relation-reader-slots* (vector (make-relation-reader-slot) (make-relation-reader-slot)))
           (*open-relation-reader-slots* nil)
           (*recovery-reader-xid-counter* 0))
       (funcall function)))
   :objects 8 :owners 8))

(cl-spec:defproperty local-reader-transfer-keeps-grants
    ((a (range integer 1 4)) (b (range integer 1 4)) (shared (range integer 0 1)))
  (:about transfer-relation-readers)
  (:trials (:normal 64))
  (call-with-reader-slot-fixture
   (lambda ()
     (let* ((left (make-backend :pid 1))
            (right (make-backend :pid 2))
            (nodes (loop for i from 1 to a collect i))
            (x (try-local-relation-reader left nodes))
            (y (try-local-relation-reader right (loop for i from 1 to b collect (+ i (* 4 shared))))))
       (fill nodes 9)
       (and (minusp x) (minusp y) (/= x y)
            (not (try-local-relation-reader (make-backend :pid 3) '(7)))
            (equal (list (if (zerop shared) (max a b) (+ a b)) (+ a b))
                   (multiple-value-list (relation-resource-footprint)))
            (not *open-relation-reader-slots*)
            (eq left (gethash x *recovery-reader-xids*))
            (eq right (gethash y *recovery-reader-xids*))
            (not (gethash 9 *relation-readers*))
            (loop for i from 1 to a always (member x (gethash i *relation-readers*)))
            (loop for i from 1 to b always (member y (gethash (+ i (* 4 shared)) *relation-readers*)))
            (progn (release-xid x left) (release-xid y right)
                   (and (xid-wrap-users-empty-p)
                        (equal '(0 0) (multiple-value-list (relation-resource-footprint))))))))))

(rove:deftest local-reader-admission-and-transfer
    (unit-check-property 'local-reader-transfer-keeps-grants)
  (call-with-reader-slot-fixture
   (lambda ()
     (let ((backend (make-backend :pid 1)))
       (dolist (node-set '(nil (1 2 3 4 5)))
         (rove:ok (null (try-local-relation-reader backend node-set))))
       (let ((*relation-lock-object-limit* 7))
         (rove:ok (null (try-local-relation-reader backend '(1)))))
       (let ((*relation-lock-owner-limit* 7))
         (rove:ok (null (try-local-relation-reader backend '(1)))))
       (let ((*relation-lock-waiter-count* 1))
         (rove:ok (null (try-local-relation-reader backend '(1)))))
       (let ((xid (try-local-relation-reader backend '(2 3))))
         (rove:ok (not (xid-wrap-users-empty-p)))
         (rove:ok (null (backend-local-reader-slot backend)))
         (rove:ok (relation-user-active-p xid))
         (rove:ok (null (try-local-relation-reader (make-backend :pid 2) '(1))))
         (release-xid xid backend))
       (let* ((xid (try-local-relation-reader backend '(1)))
              (checkpoint (capture-savepoint-relation-access backend))
              (*backend* backend))
         (rove:ok (equal '(1) (first checkpoint)))
         (setf (backend-xid backend) 42)
         (register-relation-writer 2 42)
         (rove:ok (equal (list xid) (gethash 2 *relation-writers*)))
         (restore-savepoint-relation-access backend checkpoint)
         (rove:ok (null (gethash 2 *relation-writers*)))
         (release-xid xid backend))))))

(rove:deftest local-reader-retirement-races-with-transfer
    (call-with-reader-slot-fixture
     (lambda ()
       (let ((backend (make-backend :pid 1)))
         (dotimes (trial 32)
           (let* ((xid (try-local-relation-reader backend '(1 2)))
                  (ready (sb-thread:make-semaphore))
                  (worker (sb-thread:make-thread
                           (lambda ()
                             (sb-thread:wait-on-semaphore ready)
                             (release-local-relation-reader backend xid)))))
             (sb-thread:signal-semaphore ready)
             (when (oddp trial) (sb-thread:thread-yield))
             (let ((active (relation-user-active-p xid)))
               (rove:ok (eq active (not (sb-thread:join-thread worker))))
               (when active (release-xid xid backend)))
             (rove:ok (and (not (backend-virtual-reader-xid backend))
                           (not (backend-local-reader-slot backend))
                           (xid-wrap-users-empty-p)
                           (equal '(0 0) (multiple-value-list (relation-resource-footprint)))))))))))

(rove:deftest relation-release-preserves-other-owners
    (call-with-relation-resource-fixture
     (lambda ()
       (register-relation-accesses '(1 2) '(3 4) 11)
       (register-relation-accesses '(1 2 5) '(3 4 6) -1)
       (register-relation-accesses '(2) '(4) 22)
       (release-relation-writer-xid -1)
       (loop for table in (list *relation-writers* *relation-readers*)
             for first in '(1 3)
             do (rove:ok (= 2 (hash-table-count table)))
                (rove:ok (equal '(11) (gethash first table)))
                (rove:ok (equal '(11 22) (sort (copy-list (gethash (1+ first) table)) #'<)))))))

(cl-spec:defproperty relation-admission-keeps-modes-and-quota
    ((writers (range integer 0 15)) (readers (range integer 0 15))
                                    (limit (range integer 1 5)))
  (:about register-relation-accesses)
  (:trials (:normal 200))
  (call-with-relation-resource-fixture
   (lambda ()
     (flet ((nodes (mask)
              (loop for i downfrom 3 to 0 when (logbitp i mask) append (list i i))))
       (let* ((writes (nodes writers))
              (reads (nodes readers))
              (needed (logcount (logior readers writers)))
              (failure (relation-resource-error
                        (lambda () (register-relation-accesses writes reads -42)))))
         (and (equal writes (nodes writers))
              (equal reads (nodes readers))
              (zerop (hash-table-count *relation-resource-requests*))
              (if (> needed limit)
                  (and failure (equal "53200" (pg-error-sqlstate failure))
                       (zerop (hash-table-count *relation-writers*))
                       (zerop (hash-table-count *relation-readers*)))
                  (and (null failure)
                       (equal (list needed needed) (multiple-value-list (relation-resource-footprint)))
                       (loop for i below 4
                             always (and (equal (gethash i *relation-writers*)
                                                (when (logbitp i writers) '(-42)))
                                         (equal (gethash i *relation-readers*)
                                                (when (logbitp i readers) '(-42)))))))))))
   :objects limit :owners limit))

(rove:deftest generated-relation-admission-modes-and-quota
    (unit-check-property 'relation-admission-keeps-modes-and-quota :seed 52 :expected-trials 200))

(rove:deftest relation-resource-multi-relation-admission-is-atomic
    (call-with-relation-resource-fixture
     (lambda ()
       (register-relation-readers '(1) 11)
       (let ((condition (relation-resource-error
                         (lambda () (register-relation-accesses '(2) '(3) 12)))))
         (rove:ok (typep condition 'pg-error))
         (when condition
           (rove:ok (string= "53200" (pg-error-sqlstate condition)))
           (rove:ok (string= "out of shared memory" (pg-error-message condition))))
         (rove:ok (null (gethash 2 *relation-writers*)))
         (rove:ok (null (gethash 3 *relation-readers*))))
       (release-relation-writer-xid 11)
       (register-relation-accesses '(2) '(3) 12)
       (rove:ok (equal '(12) (gethash 2 *relation-writers*)))
       (rove:ok (equal '(12) (gethash 3 *relation-readers*))))
     :objects 2 :owners 4))

(rove:deftest relation-resource-budget-is-shared-and-reusable
    (call-with-relation-resource-fixture
     (lambda ()
       (register-relation-readers '(1 2 3) 11)
       (rove:ok (equal '(3 3) (multiple-value-list (relation-resource-footprint))))
       (rove:ok (relation-resource-error (lambda () (register-relation-reader 4 12))))
       (release-relation-writer-xid 11)
       (register-relation-readers '(4 5 6) 12)
       (rove:ok (equal '(3 3) (multiple-value-list (relation-resource-footprint))))
       (release-relation-writer-xid 12)
       (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint)))))
     :objects 3 :owners 6))

(rove:deftest relation-resource-owner-budget-reuses-repeated-and-upgraded-access
    (call-with-relation-resource-fixture
     (lambda ()
       (dotimes (attempt 3)
         (declare (ignorable attempt))
         (register-relation-reader 1 11)
         (register-relation-writer 1 11))
       (register-relation-reader 1 12)
       (rove:ok (equal '(1 2) (multiple-value-list (relation-resource-footprint))))
       (rove:ok (relation-resource-error (lambda () (register-relation-reader 1 13))))
       (rove:ok (not (member 13 (gethash 1 *relation-readers*))))
       (release-relation-writer-xid 11)
       (register-relation-reader 1 13)
       (rove:ok (equal '(1 2) (multiple-value-list (relation-resource-footprint)))))
     :objects 8 :owners 2))

(rove:deftest relation-resource-build-failure-publishes-no-gates
    (call-with-relation-resource-fixture
     (lambda ()
       (let ((published nil))
         (register-relation-reader 1 11)
         (rove:ok
          (relation-resource-error
           (lambda ()
             (acquire-relation-build-locks
              '(2 3) 12 t
              (lambda (relations token)
                (declare (ignore relations token))
                (setf published t))))))
         (rove:ok (not published))
         (rove:ok (zerop (hash-table-count *relation-builders*)))
         (rove:ok (zerop (hash-table-count *relation-reader-blockers*)))
         (rove:ok (zerop (hash-table-count *relation-build-groups*)))))
     :objects 2 :owners 8))

(rove:deftest relation-resource-build-owner-reuses-existing-transaction-access
    (call-with-relation-resource-fixture
     (lambda ()
       (register-relation-reader 1 11)
       (let ((token (acquire-relation-build-locks '(1) 11 t)))
         (unwind-protect
              (progn
                (register-relation-writer 1 11)
                (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint)))))
           (release-relation-build-locks '(1) token)))
       (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint))))
       (release-relation-writer-xid 11)
       (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint)))))
     :objects 1 :owners 1))

(rove:deftest relation-resource-maintenance-shares-the-object-budget
    (call-with-relation-resource-fixture
     (lambda ()
       (register-relation-reader 1 11)
       (rove:ok (relation-resource-error
                 (lambda ()
                   (multiple-value-bind (relations token) (acquire-relation-maintenance-locks '(2))
                     (release-relation-maintenance-locks relations token)))))
       (rove:ok (zerop (hash-table-count *relation-maintainers*)))
       (release-relation-writer-xid 11)
       (multiple-value-bind (relations token) (acquire-relation-maintenance-locks '(2))
         (unwind-protect
              (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint))))
           (release-relation-maintenance-locks relations token)))
       (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint)))))
     :objects 1 :owners 2))

(rove:deftest vacuum-target-admission-rejects-locked-or-replaced-storage
    (call-with-relation-resource-fixture
     (lambda ()
       (let* ((*catalog* (make-catalog))
              (database (make-database :name "test" :oid 80))
              (table (make-pg-class :name "job" :oid 21 :relfilenode 71)))
         (setf (gethash "test" (catalog-databases *catalog*)) database
               (gethash "job" (database-tables database)) table)
         (with-relation-maintenance-locks ('(71))
           (rove:ok (eq :busy (vacuum-database-table database table 71 :skip-busy-p t)))
           (rove:ok (= 1 (hash-table-count *relation-maintainers*)))
           (rove:ok (zerop (hash-table-count *relation-resource-requests*))))
         ;; A policy commit after selection keeps TABLE and its heap generation.
         (setf (pg-class-autovacuum-options table) '(:autovacuum_enabled nil))
         (incf (pg-class-definition-revision table))
         (rove:ok (eq :stale (vacuum-database-table database table 71 :skip-busy-p t
                                                                      :definition-revision 0
                                                                      :autovacuum-age +autovacuum-freeze-max-age+)))
         (setf (gethash "job" (database-tables database))
               (make-pg-class :name "job" :oid 22 :relfilenode 72))
         (rove:ok (eq :stale (vacuum-database-table database table 71 :skip-busy-p t
                                                                      :autovacuum-age +autovacuum-freeze-max-age+)))
         (let ((failure (handler-case (vacuum-database-table database table 71 :skip-busy-p t)
                          (pg-error (error) error))))
           (rove:ok (and (typep failure 'pg-error) (equal (pg-error-sqlstate failure) "42P01"))))
         (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint))))))
     :objects 2 :owners 2))

(rove:deftest mandatory-vacuum-picks-oldest-live-incarnation
    (let* ((*catalog* (make-catalog))
           (retry-after (make-hash-table :test #'equal))
           (first-db (make-database :name "first" :oid 100))
           (other-db (make-database :name "other" :oid 200))
           (view (make-pg-class :name "view" :oid 101 :relfrozenxid 3))
           (heap (make-pg-class :name "heap" :oid 102 :relfilenode 500 :relfrozenxid 40))
           (toast-owner (make-pg-class :name "toast" :oid 201 :relfilenode 501 :relfrozenxid 70
                                       :toast (make-pg-toast :relfrozenxid 39))))
      (setf (gethash "first" (catalog-databases *catalog*)) first-db
            (gethash "other" (catalog-databases *catalog*)) other-db
            (gethash "heap" (database-tables first-db)) heap
            (gethash "view" (database-tables first-db)) view
            (gethash "toast" (database-tables other-db)) toast-owner)
      (let ((job (mandatory-vacuum-candidate 100 retry-after 10 60)))
        (rove:ok (eq (first job) other-db))
        (rove:ok (eq (second job) toast-owner))
        (setf (gethash (fourth job) retry-after) 20)
        (rove:ok (null (mandatory-vacuum-candidate 100 retry-after 10 60)))
        (rove:ok (eq heap (second (mandatory-vacuum-candidate 101 retry-after 10 60))))
        (rove:ok (eq toast-owner (second (mandatory-vacuum-candidate 101 retry-after 20 60)))))
      (rove:testing "An expired retry cannot overtake another overdue heap in the round"
                    (let ((attempted (make-hash-table :test #'equal)))
                      (flet ((pick (now)
                               (next-mandatory-vacuum-job 101 39 retry-after now attempted 60)))
                        (rove:ok (eq toast-owner (second (pick 20))))
                        (rove:ok (eq heap (second (pick 100))))
                        (rove:ok (null (pick 200)))
                        (rove:ok (eq toast-owner (second (pick 201)))))))
      (rove:testing "A local TOAST deadline opens the mandatory round independently"
                    (setf (pg-class-autovacuum-options toast-owner)
                          (list :autovacuum_freeze_max_age 150000 :toast.autovacuum_freeze_max_age 100000))
                    (let ((attempted (make-hash-table :test #'equal)))
                      (multiple-value-bind (oldest deadline) (catalog-compute-oldest-relfrozenxid)
                        (rove:ok (= deadline 100039))
                        (rove:ok (null (next-mandatory-vacuum-job
                                        deadline oldest retry-after 201 attempted 200000 deadline)))
                        (rove:ok (eq toast-owner
                                     (second (next-mandatory-vacuum-job
                                              (1+ deadline) oldest retry-after 201 attempted 200000 deadline)))))))
      (rove:testing "Missing TOAST metadata remains eligible through the scheduler prefilter"
                    (setf (pg-class-autovacuum-options toast-owner) nil
                          (pg-toast-relfrozenxid (pg-class-toast toast-owner)) nil)
                    (let ((attempted (make-hash-table :test #'equal)))
                      (multiple-value-bind (oldest deadline) (catalog-compute-oldest-relfrozenxid)
                        (rove:ok (= oldest +first-normal-xid+))
                        (rove:ok (null deadline))
                        (rove:ok (eq toast-owner
                                     (second (next-mandatory-vacuum-job
                                              (+ +first-normal-xid+ 200001) oldest retry-after 201 attempted
                                              200000 deadline)))))))))

(rove:deftest ordinary-vacuum-applies-base-and-scale-thresholds
    (let* ((table (make-pg-class :statistics (make-pg-table-statistics :row-count 100)))
           (counters (make-maintenance-counters :dead 70 :inserted 1020)))
      (rove:ok (null (ordinary-vacuum-score table counters)))
      (incf (maintenance-counters-dead counters))
      (rove:ok (> (ordinary-vacuum-score table counters) 1))
      (decf (maintenance-counters-dead counters))
      (incf (maintenance-counters-inserted counters))
      (rove:ok (> (ordinary-vacuum-score table counters) 1))))

(cl-spec:defproperty relation-resource-footprint-deduplicates-ownership
    ((count (range integer 0 80)) (offset (range integer 0 15)))
  (:about relation-resource-footprint)
  (:trials (:normal 200))
  (call-with-relation-resource-fixture
   (lambda ()
     (let ((pairs nil))
       (dotimes (index count)
         (let ((node (mod (+ offset index) 9))
               (owner (1+ (mod (+ offset (* index 3)) 7))))
           (register-relation-reader node owner)
           (register-relation-writer node owner)
           (push (list node owner) pairs)))
       (multiple-value-bind (objects owners) (relation-resource-footprint)
         (and (= objects (length (remove-duplicates (mapcar #'first pairs))))
              (= owners (length (remove-duplicates pairs :test #'equal)))))))
   :objects nil :owners nil))

(rove:deftest generated-relation-resource-footprint
    (unit-check-property 'relation-resource-footprint-deduplicates-ownership :expected-trials 200))

(cl-spec:defproperty relation-admission-matches-distinct-pairs
    ((count (range integer 0 30)) (limit (range integer 0 15)))
  (:about relation-resource-check-under-lock)
  (:trials (:normal 200))
  (call-with-relation-resource-fixture
   (lambda ()
     (let ((pairs (list '(1 1) '(2 1))))
       (dotimes (index count)
         (let ((node (mod index 5)) (actor (1+ (mod index 3))))
           (push actor (gethash node *relation-readers*))
           (push actor (gethash node *relation-writers*))
           (pushnew (list node actor) pairs :test #'equal)))
       (let ((objects (length (remove-duplicates (mapcar #'first pairs))))
             (owners (length pairs)))
         (flet ((fits (object-limit owner-limit)
                  (let ((*relation-lock-object-limit* object-limit)
                        (*relation-lock-owner-limit* owner-limit))
                    (null (relation-resource-error
                           (lambda ()
                             (sb-thread:with-mutex (*relation-lock-mutex*)
                               (relation-resource-check-under-lock '(1 2) 1))))))))
           (and (eq (<= objects limit) (fits limit nil))
                (eq (<= owners limit) (fits nil limit))
                (fits objects owners))))))))

(rove:deftest generated-relation-admission
    (unit-check-property 'relation-admission-matches-distinct-pairs :expected-trials 200))

(rove:deftest relation-resource-gate-before-xid-reuses-the-later-owner
    (call-with-relation-resource-fixture
     (lambda ()
       (let* ((*backend* (make-backend))
              (token nil))
         (unwind-protect
              (progn
                (multiple-value-bind (relations acquired)
                    (acquire-relation-maintenance-locks '(1))
                  (declare (ignore relations))
                  (setf token acquired))
                (rove:ok (null (backend-xid *backend*)))
                (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint))))
                (setf (backend-xid *backend*) 11)
                (register-relation-reader 1 11)
                (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint)))))
           (when token (release-relation-maintenance-locks '(1) token))
           (release-relation-writer-xid 11))))
     :objects 1 :owners 1))

(rove:deftest relation-resource-partial-gate-release-keeps-remaining-owner
    (call-with-relation-resource-fixture
     (lambda ()
       (register-relation-readers '(1 2) 11)
       (let ((token (acquire-relation-build-locks '(1 2) 11 t)))
         (unwind-protect
              (progn
                (release-relation-build-locks '(1) token)
                (rove:ok (null (gethash token *relation-build-groups*)))
                (rove:ok (equal '(2 2) (multiple-value-list (relation-resource-footprint)))))
           (release-relation-build-locks '(1 2) token)))
       (release-relation-writer-xid 11)
       (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint)))))
     :objects 2 :owners 2))

(rove:deftest savepoint-releases-only-younger-transaction-gates
    (call-with-relation-resource-fixture
     (lambda ()
       (let ((*backend* (make-backend :xid 11)))
         (unwind-protect
              (progn
                (acquire-transaction-relation-locks '(1))
                (let ((saved (capture-savepoint-relation-access *backend*)))
                  (acquire-transaction-relation-locks '(1 2))
                  (acquire-transaction-relation-locks '(3))
                  (rove:ok (equal '(3 3) (multiple-value-list (relation-resource-footprint))))
                  (restore-savepoint-relation-access *backend* saved)
                  (rove:ok (transaction-held-relation-lock-p 1 *backend*))
                  (rove:ok (equal '(11) (gethash 1 *relation-writers*)))
                  (dolist (node '(2 3))
                    (rove:ok (not (transaction-held-relation-lock-p node *backend*)))
                    (rove:ok (null (gethash node *relation-writers*))))
                  (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint))))))
           (release-transaction-relation-locks *backend*)
           (release-relation-writer-xid 11))
         (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint))))))))

(rove:deftest relation-resource-transaction-gate-and-writer-publish-one-owner
    (call-with-relation-resource-fixture
     (lambda ()
       (let ((*backend* (make-backend :xid 11)))
         (unwind-protect
              (progn
                (acquire-transaction-relation-locks '(1))
                (rove:ok (equal '(11) (gethash 1 *relation-writers*)))
                (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint)))))
           (release-transaction-relation-locks *backend*)
           (release-relation-writer-xid 11)))
       (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint)))))
     :objects 1 :owners 1))

(rove:deftest relation-resource-callback-failure-releases-every-published-gate
    (dolist (kind '(:build :maintenance))
      (call-with-relation-resource-fixture
       (lambda ()
         (register-relation-reader 1 11)
         (let ((callback (lambda (relations token)
                           (declare (ignore relations token))
                           (error "fixture ownership publication error"))))
           (rove:ok
            (handler-case
                (progn
                  (ecase kind
                    (:build (acquire-relation-build-locks '(2) 12 t callback))
                    (:maintenance (acquire-relation-maintenance-locks '(2) callback)))
                  nil)
              (simple-error () t))))
         (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint))))
         (rove:ok (zerop (hash-table-count *relation-builders*)))
         (rove:ok (zerop (hash-table-count *relation-maintainers*))))
       :objects 2 :owners 4)))

(rove:deftest relation-resource-virtual-reader-and-maintenance-reuse-owner
    (call-with-relation-resource-fixture
     (lambda ()
       (let ((*backend* (make-backend :virtual-reader-xid -1)))
         (setf (gethash -1 *recovery-reader-xids*) t)
         (register-relation-reader 1 -1)
         (multiple-value-bind (relations token) (acquire-relation-maintenance-locks '(1))
           (unwind-protect
                (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint))))
             (release-relation-maintenance-locks relations token)))
         (release-relation-writer-xid -1 *backend*)
         (rove:ok (null (backend-virtual-reader-xid *backend*))))
       (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint)))))
     :objects 1 :owners 1))

(rove:deftest relation-resource-cancelled-published-builder-restores-capacity
    (call-with-relation-resource-fixture
     (lambda ()
       (let* ((*active-xids* '(11))
              (variables '(*relation-readers* *relation-writers* *relation-builders*
                           *relation-reader-blockers* *relation-build-groups* *relation-maintainers*
                           *relation-lock-object-limit* *relation-lock-owner-limit* *relation-resource-requests*
                           *active-xids* *backend*))
              (bindings (mapcar #'symbol-value variables))
              (published (sb-thread:make-semaphore))
              (outcome nil)
              (worker nil))
         (register-relation-reader 1 11)
         (unwind-protect
              (progn
                (setf worker
                      (sb-thread:make-thread
                       (lambda ()
                         (handler-case
                             (progv variables bindings
                               (let ((token
                                       (acquire-relation-build-locks
                                        '(1) 22 t
                                        (lambda (relations token)
                                          (declare (ignore relations token))
                                          (sb-thread:signal-semaphore published)))))
                                 (unwind-protect (setf outcome :unexpected-return)
                                   (release-relation-build-locks '(1) token))))
                           (error (condition) (setf outcome (princ-to-string condition)))))
                       :name "relation-resource-cancelled-builder"))
                (unless (sb-thread:wait-on-semaphore published :timeout 5)
                  (error "builder did not publish its waiting gate"))
                (rove:ok (equal '(1 2) (multiple-value-list (relation-resource-footprint))))
                (sb-thread:interrupt-thread worker (lambda () (error "fixture builder cancelled")))
                (sb-thread:join-thread worker :timeout 5 :default :timeout)
                (rove:ok (not (sb-thread:thread-alive-p worker)))
                (rove:ok (and (stringp outcome) (search "fixture builder cancelled" outcome)))
                (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint))))
                (rove:ok (zerop (hash-table-count *relation-builders*))))
           (when (and worker (sb-thread:thread-alive-p worker))
             (sb-thread:interrupt-thread worker (lambda () (error "fixture cleanup")))
             (sb-thread:join-thread worker :timeout 5 :default :timeout))
           (release-relation-writer-xid 11))))
     :objects 1 :owners 2))

(rove:deftest cancel-backend-wakes-a-registered-relation-wait
    ;; Normal relation waits also wake on a 100 ms interrupt poll. A private
    ;; queue distinguishes an actual notification from that fallback.
    (let* ((waiter (make-backend :executing t))
           (mutex (sb-thread:make-mutex))
           (queue (sb-thread:make-waitqueue))
           (*relation-lock-mutex* mutex)
           (*relation-lock-cv* queue)
           (*relation-lock-waiter-count* 1)
           (*relation-wait-dependencies* (make-hash-table :test #'eq))
           (ready (sb-thread:make-semaphore))
           (release (sb-thread:make-semaphore)))
      (setf (gethash waiter *relation-wait-dependencies*) '(11))
      (dolist (busy '(nil t))
        (let ((worker (sb-thread:make-thread
                       (lambda ()
                         (sb-thread:with-mutex (mutex)
                           (sb-thread:signal-semaphore ready)
                           (if busy
                               (when (sb-thread:wait-on-semaphore release :timeout 5) :released)
                               (when (sb-thread:condition-wait queue mutex :timeout 5) :notified)))))))
          (unwind-protect
               (progn
                 (assert (sb-thread:wait-on-semaphore ready :timeout 5))
                 ;; Rendezvous after entry into the CV in the first case.
                 ;; In the second the owner keeps the mutex through cancel.
                 (unless busy (sb-thread:with-mutex (mutex)))
                 (cancel-backend waiter)
                 (when busy (sb-thread:signal-semaphore release))
                 (rove:ok (eq (if busy :released :notified)
                              (sb-thread:join-thread worker :timeout 6 :default :timeout)))
                 (let ((*backend* waiter))
                   (rove:ok (equal "57014" (pg-error-sqlstate
                                            (relation-resource-error #'check-for-interrupts))))
                   (rove:ok (not (backend-cancel-pending waiter)))))
            (when (sb-thread:thread-alive-p worker)
              (sb-thread:signal-semaphore release)
              (sb-thread:join-thread worker :timeout 6 :default nil)))))))

(defun call-with-relation-resource-waiter (function observer)
  (let* ((variables '(*relation-readers* *relation-writers* *relation-builders*
                      *relation-reader-blockers* *relation-build-groups* *relation-maintainers*
                      *relation-lock-object-limit* *relation-lock-owner-limit* *relation-resource-requests*
                      *recovery-reader-xids* *active-xids* *backend*))
         (bindings (mapcar #'symbol-value variables))
         (outcome (list :running))
         (worker (sb-thread:make-thread
                  (lambda ()
                    (handler-case
                        (progv variables bindings
                          (funcall function)
                          (setf (car outcome) :returned))
                      (error (condition) (setf (car outcome) condition))))
                  :name "queued-relation-resource-test")))
    (unwind-protect (funcall observer worker outcome)
      (when (sb-thread:thread-alive-p worker)
        (sb-thread:interrupt-thread worker (lambda () (error "fixture request cancelled"))))
      (sb-thread:join-thread worker :timeout 5 :default :timeout)
      (when (sb-thread:thread-alive-p worker)
        (error "fixture request did not stop"))
      (release-relation-writer-xid 22))))

(rove:deftest relation-build-waits-for-local-reader
    (call-with-reader-slot-fixture
     (lambda ()
       (let* ((backend (make-backend :pid 1))
              (first (try-local-relation-reader backend '(1 2 3 7))))
         (release-xid first backend)
         (rove:ok (null (backend-virtual-reader-xid backend)))
         (let ((xid (try-local-relation-reader backend '(8)))
               (open *open-relation-reader-slots*))
           (rove:ok (/= first xid))
           (call-with-relation-resource-waiter
            (lambda ()
              (let ((*open-relation-reader-slots* open))
                (with-relation-build-lock (8 t)
                  (assert (null (gethash xid *recovery-reader-xids*))))))
            (lambda (worker outcome)
              (rove:ok (loop repeat 1000
                               thereis (sb-thread:with-mutex (*relation-lock-mutex*)
                                         (and (gethash 8 *relation-reader-blockers*)
                                              (plusp *relation-lock-waiter-count*)
                                              (member xid (gethash 8 *relation-readers*))))
                             do (sleep 0.005)))
              (rove:ok (eq backend (gethash xid *recovery-reader-xids*)))
              (rove:ok (= 1 (hash-table-count *relation-readers*)))
              (release-xid xid backend)
              (sb-thread:join-thread worker :timeout 5 :default :timeout)
              (rove:ok (eq (car outcome) :returned)))))))))

(defun await-relation-resource-request ()
  (loop repeat 1000
        when (sb-thread:with-mutex (*relation-lock-mutex*)
               (and (= 1 (hash-table-count *relation-resource-requests*))
                    (= 1 *relation-lock-waiter-count*)))
          do (return-from await-relation-resource-request t)
        do (sleep 0.005))
  (error "fixture request did not reserve ownership and enter the wait queue"))

(defun maintenance-test-responses (sql)
  "Exercise the executor below the independent restricted-login SQL gate."
  (let ((ast (first (parse-statements sql))))
    (nth-value 1
               (call-with-logical-ddl-response-collection
                (lambda ()
                  (ecase (getf ast :type)
                    (:vacuum (exec-vacuum nil ast))
                    (:analyze (exec-analyze nil ast))))))))

(defun install-maintenance-test-tree (db)
  (let* ((bound (make-partition-bound :parent-oid 7100 :attnum 1 :oid 7101 :name "leaf"
                                      :lower 0 :upper 10))
         (columns (vector (make-pg-column :attnum 1 :name "id" :type :int8)))
         (parent (make-pg-class :oid 7100 :name "tree" :row-type-oid 7102 :columns columns
                                :partitioning (build-range-descriptor 7100 1 :int8 1 (list bound))))
         (leaf (make-pg-class :oid 7101 :name "leaf" :columns columns
                              :relfilenode 7101 :partition-bound bound)))
    (setf (gethash "tree" (database-tables db)) parent
          (gethash "leaf" (database-tables db)) leaf)))

(rove:deftest denied-partition-maintenance-never-reserves-a-gate
    (call-with-relation-resource-fixture
     (lambda ()
       (with-test-catalog (db)
         (install-maintenance-test-tree db)
         (let ((role (make-pg-role :oid 30001 :name "reader" :login-p t
                                   :memberships '((40001 6337 30001 10 nil nil t)))))
           (setf (gethash "reader" (catalog-roles *catalog*)) role
                 (backend-startup-user *backend*) "reader")
           (dolist (command '("ANALYZE" "VACUUM" "VACUUM FULL" "VACUUM ANALYZE"))
             (let* ((analyze-p (equal command "ANALYZE"))
                    (operation (if analyze-p "analyze" "vacuum"))
                    (tag (string-upcase operation)))
               (dolist (only-p '(nil t))
                 (let* ((sql (format nil "~a ~:[~;ONLY ~]tree" command only-p))
                        (responses (maintenance-test-responses sql))
                        (expected (loop for name in (if only-p '("tree") '("tree" "leaf"))
                                        collect (format nil "permission denied to ~a \"~a\", skipping it"
                                                        operation name))))
                   (when (and only-p (not analyze-p))
                     (setf expected (append expected '("VACUUM ONLY of partitioned table \"tree\" has no effect"))))
                   (rove:ok (equal (append (mapcar (lambda (text)
                                                     (list :notice nil text "WARNING" "01000" nil nil)) expected)
                                           (list (list :command-complete nil tag)))
                                   responses))))))
           (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint)))))))
     :objects 0 :owners 0))

(rove:deftest maintenance-rechecks-a-revocation-after-gate-wait
    (dolist (command '("ANALYZE" "VACUUM" "VACUUM FULL" "VACUUM ANALYZE" "ANALYZE ONLY"))
      (call-with-relation-resource-fixture
       (lambda ()
         (with-test-catalog (db)
           (let* ((catalog *catalog*)
                  (role (make-pg-role :oid 30001 :name "reader" :login-p t
                                      :memberships '((40001 6337 30001 10 nil t nil))))
                  (name (if (equal command "ANALYZE ONLY") "tree" "leaf"))
                  (sql (format nil "~a ~a" command name))
                  (operation (if (char= (char command 0) #\A) "analyze" "vacuum"))
                  (token (acquire-relation-build-locks '(7101) 11 t))
                  (responses nil))
             (install-maintenance-test-tree db)
             (setf (gethash "reader" (catalog-roles catalog)) role
                   (backend-startup-user *backend*) "reader")
             (unwind-protect
                  (call-with-relation-resource-waiter
                   (lambda ()
                     (let ((*catalog* catalog))
                       (setf responses (maintenance-test-responses sql))))
                   (lambda (worker outcome)
                     (await-relation-resource-request)
                     (with-write-catalog-locks
                       (let ((revoked (copy-pg-role role)))
                         (setf (pg-role-memberships revoked) nil
                               (gethash "reader" (catalog-roles catalog)) revoked)))
                     (release-relation-build-locks '(7101) token)
                     (setf token nil)
                     (sb-thread:join-thread worker :timeout 5 :default :timeout)
                     (rove:ok (eq :returned (car outcome)))
                     (rove:ok (equal (list (list :notice nil
                                                 (format nil "permission denied to ~a \"~a\", skipping it" operation name)
                                                 "WARNING" "01000" nil nil)
                                           (list :command-complete nil (string-upcase operation)))
                                     responses))
                     (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint))))))
               (when token (release-relation-build-locks '(7101) token)))))))))

(rove:deftest relation-resource-mixed-request-keeps-both-modes-after-wait
    (call-with-relation-resource-fixture
     (lambda ()
       (let ((token (acquire-relation-build-locks '(2) 11 t)))
         (unwind-protect
              (call-with-relation-resource-waiter
               (lambda () (register-relation-accesses '(1 1) '(2 1 2) 22))
               (lambda (worker outcome)
                 (await-relation-resource-request)
                 (rove:ok (equal '(2 3) (multiple-value-list (relation-resource-footprint))))
                 (rove:ok (sb-thread:with-mutex (*relation-lock-mutex*)
                            (and (zerop (hash-table-count *relation-writers*))
                                 (zerop (hash-table-count *relation-readers*)))))
                 (release-relation-build-locks '(2) token)
                 (sb-thread:join-thread worker :timeout 5 :default :timeout)
                 (rove:ok (eq :returned (car outcome)))
                 (rove:ok (zerop (hash-table-count *relation-resource-requests*)))
                 (rove:ok (equal '(22) (gethash 1 *relation-writers*)))
                 (rove:ok (equal '(22) (gethash 1 *relation-readers*)))
                 (rove:ok (equal '(22) (gethash 2 *relation-readers*)))
                 (rove:ok (equal '(2 2) (multiple-value-list (relation-resource-footprint))))))
           (release-relation-build-locks '(2) token))))
     :objects 2 :owners 3))

(rove:deftest relation-readers-refresh-toast-storage-after-drop
    (let* ((table (make-pg-class :relfilenode 101))
           (index (make-pg-index :relfilenode 102))
           (path (make-select-scan-path :kind :index-scan :index index))
           (spec (list :table table :path path))
           (relations (list spec)))
      (flet ((capture () (select-relation-reader-relfilenodes relations)))
        (rove:ok (equal '(101 102) (capture)))
        (setf (pg-class-toast table)
              (make-pg-toast :oid 100 :relfilenode 103 :index-relfilenode 104))
        (multiple-value-bind (nodes toast toast-nodes) (select-relation-reader-nodes spec)
          (rove:ok (equal '(101 103 104 102) nodes))
          (rove:ok (eq toast (pg-class-toast table)))
          (rove:ok (equal '(103 104) toast-nodes))
          (rove:ok (not (get-properties spec '(:registered-toast :registered-toast-nodes)))
                   "a cached scan captures TOAST without changing the shared spec"))
        (rove:ok (equal '(101 103 104 102) (capture)))
        (rove:ok (equal '(103 104) (getf spec :registered-toast-nodes)))
        (setf (pg-class-toast table) nil)
        (rove:ok (equal '(101 102) (capture)))
        (rove:ok (null (getf spec :registered-toast)))
        (rove:ok (null (getf spec :registered-toast-nodes))))))

(cl-spec:defproperty relation-access-set-preserves-order
    ((size (range integer 0 16)) (period (range integer 1 11)))
  (:about relation-access-set)
  (:trials (:normal 64))
  (let* ((nodes (loop for i below size collect (mod i period)))
         (before (copy-list nodes))
         (result (relation-access-set nodes)))
    (and (equal nodes before)
         (equal result (remove-duplicates before :test #'=))
         (or (> size (min 4 period)) (eq result nodes)))))

(rove:deftest parameter-scan-rechecks-revoked-bindings
    (call-with-relation-resource-fixture
     (lambda ()
       (let* ((*catalog* (make-catalog))
              (*backend* (make-backend :database "postgres"))
              (*backend-mutex-spins* 64)
              (*catalog-read-token* nil)
              (*catalog-durable-generation* 7)
              (*physical-recovery-state* nil)
              (db (make-database :name "postgres" :oid 1))
              (table (make-pg-class :oid 9001 :name "scan_table" :columns #()
                                    :relfilenode 101 :indexes '(9002)))
              (index (make-pg-index :table-oid 9001 :oid 9002 :name "scan_index"
                                    :relfilenode 102 :columns '(1) :valid-p t))
              (path (make-select-scan-path :kind :index-scan :index index))
              (spec (list :table table :columns (pg-class-columns table) :path path))
              (nodes (parameter-scan-reader-nodes spec))
              (*prepared-routine-bindings*
                (make-prepared-routine-bindings :search-path (effective-sql-search-path)))
              (cached (make-extended-parameter-scan
                       :bindings *prepared-routine-bindings* :generation 7
                       :relations (list spec) :nodes nodes
                       :plan (%make-query-plan :prepared (list :targets nil)))))
         (setf (gethash "postgres" (catalog-databases *catalog*)) db
               (gethash "scan_table" (database-tables db)) table
               (gethash "scan_index" (database-indexes db)) index)
         (observe-prepared-relation "scan_table" table)
         (flet ((scan ()
                  (call-with-current-parameter-scan
                   cached (lambda (&rest args) (declare (ignore args)) :ran))))
           ;; A dependency check can succeed even though the access path
           ;; is stale. Never promote that token on a failed registration.
           (setf (pg-index-valid-p index) nil)
           (rove:ok (null (scan)))
           (rove:ok (null (extended-parameter-scan-read-token cached)))
           (rove:ok (null (scan)) "a retry still checks the invalid index")
           (with-write-lock (setf (pg-index-valid-p index) t))
           (rove:ok (eq :ran (scan)))
           (let ((token (extended-parameter-scan-read-token cached)))
             (rove:ok (catalog-read-token-current-p token))
             ;; The original reader is still registered. Reacquiring this
             ;; nonrecursive mutex would signal a recursive lock error.
             (with-catalog-read-lock
               (rove:ok (registered-parameter-scan-current-p cached spec nodes token)))
             (rove:ok (eq :ran (scan)))
             (rove:ok (eq token (extended-parameter-scan-read-token cached)))
             (let ((*catalog* (make-catalog)))
               (rove:ok (not (catalog-read-token-current-p token))))
             (setf (gethash "search_path" (backend-settings *backend*)) "pg_catalog")
             (rove:ok (null (scan)))
             (remhash "search_path" (backend-settings *backend*)))
           (let ((register (symbol-function 'register-relation-readers))
                 (registrations 0))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'register-relation-readers)
                          (lambda (files xid)
                            (with-write-lock
                              (when (= 2 (incf registrations))
                                (incf (pg-class-definition-revision table))))
                            (funcall register files xid)))
                    (rove:ok (eq :ran (scan)) "unrelated write permits full revalidation")
                    (rove:ok (null *catalog-read-token*))
                    (rove:ok (null (scan)) "a changed definition blocks execution")
                    (rove:ok (= 2 registrations))
                    (rove:ok (= 7 *catalog-durable-generation*)))
               (setf (symbol-function 'register-relation-readers) register))))))))

(rove:deftest parameter-scan-verifies-each-storage-identity
    (unit-check-property 'relation-access-set-preserves-order)
  (let* ((table (make-pg-class :relfilenode 101))
         (index (make-pg-index :relfilenode 102))
         (path (make-select-scan-path :kind :index-scan :index index))
         (spec (list :table table :path path))
         (plain (parameter-scan-reader-nodes spec))
         (toast (make-pg-toast :oid 100 :relfilenode 103 :index-relfilenode 104)))
    (rove:ok (parameter-scan-storage-current-p spec plain))
    (setf (pg-class-toast table) toast)
    (rove:ok (not (parameter-scan-storage-current-p spec plain)))
    (select-relation-reader-relfilenodes (list spec))
    (let ((nodes (parameter-scan-reader-nodes spec)))
      (rove:ok (equal nodes '(101 102 103 104)))
      (rove:ok (parameter-scan-storage-current-p spec nodes))
      (setf (pg-class-relfilenode table) 201)
      (rove:ok (not (parameter-scan-storage-current-p spec nodes)))
      (setf (pg-class-relfilenode table) 101 (pg-index-relfilenode index) 202)
      (rove:ok (not (parameter-scan-storage-current-p spec nodes)))
      (setf (pg-index-relfilenode index) 102 (pg-toast-relfilenode toast) 203)
      (rove:ok (not (parameter-scan-storage-current-p spec nodes)))
      (setf (pg-toast-relfilenode toast) 103 (pg-toast-index-relfilenode toast) 204)
      (rove:ok (not (parameter-scan-storage-current-p spec nodes)))
      (setf (pg-class-toast table)
            (make-pg-toast :oid 100 :relfilenode 103 :index-relfilenode 104))
      (rove:ok (not (parameter-scan-storage-current-p spec nodes)))
      (setf (pg-class-toast table) nil)
      (rove:ok (not (parameter-scan-storage-current-p spec nodes))))))

(rove:deftest relation-resource-queued-writer-reserves-capacity-and-transfers-on-grant
    (call-with-relation-resource-fixture
     (lambda ()
       (let ((token (acquire-relation-build-locks '(1) 11 t)))
         (unwind-protect
              (call-with-relation-resource-waiter
               (lambda () (register-relation-writer 1 22))
               (lambda (worker outcome)
                 (await-relation-resource-request)
                 (rove:ok (equal '(1 2) (multiple-value-list (relation-resource-footprint))))
                 (let ((condition (relation-resource-error
                                   (lambda () (register-relation-reader 2 33)))))
                   (rove:ok (typep condition 'pg-error))
                   (when condition (rove:ok (string= "53200" (pg-error-sqlstate condition)))))
                 (release-relation-build-locks '(1) token)
                 (sb-thread:join-thread worker :timeout 5 :default :timeout)
                 (rove:ok (eq :returned (car outcome)))
                 (rove:ok (zerop (hash-table-count *relation-resource-requests*)))
                 (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint))))))
           (release-relation-build-locks '(1) token)))
       (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint)))))
     :objects 2 :owners 2))

(rove:deftest relation-resource-queued-reader-cancellation-releases-the-whole-request
    (call-with-relation-resource-fixture
     (lambda ()
       (let ((token (acquire-relation-build-locks '(1) 11 t)))
         (unwind-protect
              (call-with-relation-resource-waiter
               (lambda () (register-relation-readers '(1 2) 22))
               (lambda (worker outcome)
                 (await-relation-resource-request)
                 (rove:ok (equal '(2 3) (multiple-value-list (relation-resource-footprint))))
                 (rove:ok (zerop (hash-table-count *relation-readers*)))
                 (sb-thread:interrupt-thread worker (lambda () (error "fixture reader cancelled")))
                 (sb-thread:join-thread worker :timeout 5 :default :timeout)
                 (rove:ok (typep (car outcome) 'simple-error))
                 (rove:ok (sb-thread:with-mutex (*relation-lock-mutex*)
                            (= 0 *relation-lock-waiter-count*)))
                 (rove:ok (zerop (hash-table-count *relation-resource-requests*)))
                 (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint))))))
           (release-relation-build-locks '(1) token)))
       (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint)))))
     :objects 2 :owners 4))

(rove:deftest concurrent-index-snapshot-cohort-follows-copies-and-skips-newer-snapshots
    (let* ((*active-snapshot-set* (make-hash-table :test #'eq))
           (*active-snapshots* 0)
           (*active-xids* (list 90))
           (*next-xid* 100)
           (*wal-ready* nil)
           (*physical-recovery-state* nil)
           (*backend* (make-backend :database "postgres"))
           (other (make-backend :database "other"))
           (old-registration (make-snapshot-registration))
           (copy-registration (make-snapshot-registration))
           (late-registration (make-snapshot-registration))
           (other-registration (make-snapshot-registration))
           (old (make-snapshot 0 :register old-registration))
           (clone (copy-snapshot old))
           (other-snapshot (let ((*backend* other))
                             (make-snapshot 0 :register other-registration)))
           (reference (make-snapshot 0))
           (late (make-snapshot 0 :register late-registration)))
      (unwind-protect
           (progn
             (rove:ok (= (snapshot-xmin other-snapshot) (snapshot-xmin reference)))
             (sb-thread:with-mutex (*xid-lock*)
               (register-active-snapshot clone copy-registration))
             (release-snapshot-registration old-registration)
             (rove:ok (= (snapshot-xmin late) (snapshot-xmin reference)))
             (sb-thread:with-mutex (*snapshot-count-lock*)
               (rove:ok
                (equal (list clone)
                       (funcall (symbol-function 'concurrent-index-older-snapshots)
                                reference))
                "only the retained pin on the old horizon can block validation")))
        (mapc #'release-snapshot-registration
              (list old-registration copy-registration late-registration other-registration)))))

(rove:deftest online-index-writer-wait-detects-ddl-upgrade-cycle
    (call-with-relation-resource-fixture
     (lambda ()
       (let* ((*backend* (make-backend))
              (writer (get-current-reader-xid))
              (builder (make-backend))
              (dependencies (make-hash-table :test #'eq)))
         ;; Let the DDL waiter check the cycle before the index builder does.
         (setf (gethash "deadlock_timeout" (backend-settings *backend*)) 20
               (gethash "deadlock_timeout" (backend-settings builder)) 10000)
         ;; PROGV also lets the pre-fix suite load and fail on the missing behavior.
         (progv '(*relation-wait-dependencies*) (list dependencies)
           (register-relation-writer 1 writer)
           (unwind-protect
                (call-with-relation-resource-waiter
                 (lambda ()
                   (let ((*backend* builder))
                     (progv '(*relation-wait-dependencies*) (list dependencies)
                       (with-relation-maintenance-locks ((list 1) :kind :concurrent-index)
                         (wait-for-xid writer)))))
                 (lambda (worker outcome)
                   (unless (loop repeat 1000
                                 when (sb-thread:with-mutex (*relation-lock-mutex*)
                                        (gethash builder dependencies))
                                   return t
                                 do (sleep 0.005))
                     (error "online index waiter did not register its dependency"))
                   (let ((condition
                           (relation-resource-error
                            (lambda ()
                              (with-relation-build-locks ((list 1) t)
                                (error "ordinary DDL crossed the online gate"))))))
                     (rove:ok (and condition
                                   (equal "40P01" (pg-error-sqlstate condition)))))
                   (release-xid writer *backend*)
                   (sb-thread:join-thread worker :timeout 5 :default :timeout)
                   (rove:ok (eq :returned (car outcome)))
                   (rove:ok (zerop (hash-table-count dependencies)))))
             (when (backend-virtual-reader-xid *backend*)
               (release-xid writer *backend*))))))))

(rove:deftest queued-ordinary-ddl-keeps-online-index-dml-admissible
    (call-with-relation-resource-fixture
     (lambda ()
       (multiple-value-bind (relations token)
           (funcall (symbol-function 'acquire-relation-maintenance-locks)
                    '(1) nil :concurrent-index)
         (unwind-protect
              (call-with-relation-resource-waiter
               (lambda ()
                 (let ((builder (acquire-relation-build-locks '(1) 22 t)))
                   (release-relation-build-locks '(1) builder)))
               (lambda (worker outcome)
                 (await-relation-resource-request)
                 (sb-thread:with-mutex (*relation-lock-mutex*)
                   (rove:ok (relation-reader-admissible-p 1 33))
                   (rove:ok (relation-writer-admissible-p 1 33))
                   (rove:ok (null (gethash 1 *relation-builders*))))
                 (release-relation-maintenance-locks relations token)
                 (sb-thread:join-thread worker :timeout 5 :default :timeout)
                 (rove:ok (eq :returned (car outcome)))))
           (release-relation-maintenance-locks relations token))))
     :objects 1 :owners 2))

(rove:deftest relation-resource-queued-gates-release-capacity-before-publication
    (dolist (kind '(:build :maintenance))
      (call-with-relation-resource-fixture
       (lambda ()
         (let ((token (acquire-relation-build-locks '(1) 11 t)))
           (unwind-protect
                (call-with-relation-resource-waiter
                 (lambda ()
                   (ecase kind
                     (:build
                      (let ((acquired (acquire-relation-build-locks '(1) 22 t)))
                        (release-relation-build-locks '(1) acquired)))
                     (:maintenance
                      (multiple-value-bind (relations acquired)
                          (acquire-relation-maintenance-locks '(1))
                        (release-relation-maintenance-locks relations acquired)))))
                 (lambda (worker outcome)
                   (await-relation-resource-request)
                   (rove:ok (equal '(1 2) (multiple-value-list (relation-resource-footprint))))
                   (rove:ok (= 1 (hash-table-count *relation-builders*)))
                   (rove:ok (zerop (hash-table-count *relation-maintainers*)))
                   (sb-thread:interrupt-thread worker (lambda () (error "fixture gate cancelled")))
                   (sb-thread:join-thread worker :timeout 5 :default :timeout)
                   (rove:ok (typep (car outcome) 'simple-error))
                   (rove:ok (zerop (hash-table-count *relation-resource-requests*)))
                   (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint))))))
             (release-relation-build-locks '(1) token))))
       :objects 1 :owners 2)))

(rove:deftest relation-resource-exhaustion-precedes-the-conflict-wait
    (call-with-relation-resource-fixture
     (lambda ()
       (let ((token (acquire-relation-build-locks '(1) 11 t)))
         (unwind-protect
              (call-with-relation-resource-waiter
               (lambda () (register-relation-writer 1 22))
               (lambda (worker outcome)
                 (sb-thread:join-thread worker :timeout 5 :default :timeout)
                 (rove:ok (typep (car outcome) 'pg-error))
                 (when (typep (car outcome) 'pg-error)
                   (rove:ok (string= "53200" (pg-error-sqlstate (car outcome)))))
                 (rove:ok (zerop (hash-table-count *relation-resource-requests*)))
                 (rove:ok (equal '(1 1) (multiple-value-list (relation-resource-footprint))))))
           (release-relation-build-locks '(1) token))))
     :objects 1 :owners 1))

(rove:deftest relation-resource-pending-and-granted-owner-is-charged-once
    (call-with-relation-resource-fixture
     (lambda ()
       (register-relation-reader 2 22)
       (let ((token (acquire-relation-build-locks '(1) 11 t)))
         (unwind-protect
              (call-with-relation-resource-waiter
               (lambda () (register-relation-readers '(1 2) 22))
               (lambda (worker outcome)
                 (declare (ignore outcome))
                 (await-relation-resource-request)
                 (rove:ok (equal '(2 3) (multiple-value-list (relation-resource-footprint))))
                 (sb-thread:interrupt-thread worker (lambda () (error "fixture same owner cancelled")))
                 (sb-thread:join-thread worker :timeout 5 :default :timeout)
                 (rove:ok (equal '(2 2) (multiple-value-list (relation-resource-footprint))))))
           (release-relation-build-locks '(1) token)))
       (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint)))))
     :objects 2 :owners 3))

(cl-spec:defproperty relation-resource-pending-and-granted-union
    ((count (range integer 0 50)) (offset (range integer 0 15)))
  (:about relation-resource-footprint)
  (:trials (:normal 200))
  (call-with-relation-resource-fixture
   (lambda ()
     (let ((pairs nil) (tokens nil))
       (dotimes (index count)
         (let* ((node (mod (+ offset index) 9))
                (owner (1+ (mod (+ offset (* index 3)) 7)))
                (token (make-relation-gate-token owner)))
           (when (evenp index) (register-relation-reader node owner))
           (sb-thread:with-mutex (*relation-lock-mutex*)
             (setf (gethash token *relation-resource-requests*) (list node node)))
           (push token tokens)
           (push (list node owner) pairs)))
       (let* ((expected (list (length (remove-duplicates (mapcar #'first pairs)))
                              (length (remove-duplicates pairs :test #'equal))))
              (queued (multiple-value-list (relation-resource-footprint))))
         (dolist (pair pairs) (register-relation-writer (first pair) (second pair)))
         (sb-thread:with-mutex (*relation-lock-mutex*)
           (dolist (token tokens) (remhash token *relation-resource-requests*)))
         (and (equal expected queued)
              (equal expected (multiple-value-list (relation-resource-footprint)))))))
   :objects nil :owners nil))

(rove:deftest generated-relation-resource-pending-union
    (unit-check-property 'relation-resource-pending-and-granted-union :expected-trials 200))

(rove:deftest relation-resource-queued-gate-grant-and-callback-throw-release-reservations
    (dolist (kind '(:build :maintenance))
      (dolist (exit '(:return :throw))
        (call-with-relation-resource-fixture
         (lambda ()
           (let ((token (acquire-relation-build-locks '(1) 11 t))
                 (at-grant nil) (queued-at-grant nil) (result nil))
             (unwind-protect
                  (call-with-relation-resource-waiter
                   (lambda ()
                     (let ((callback
                             (lambda (relations acquired)
                               (declare (ignore relations acquired))
                               (setf at-grant (multiple-value-list (relation-resource-footprint-under-lock))
                                     queued-at-grant (hash-table-count *relation-resource-requests*))
                               (when (eq exit :throw) (throw :queued-gate-exit :thrown)))))
                       (setf result
                             (catch :queued-gate-exit
                               (ecase kind
                                 (:build
                                  (let ((acquired (acquire-relation-build-locks '(1) 22 t callback)))
                                    (unwind-protect :returned
                                      (release-relation-build-locks '(1) acquired))))
                                 (:maintenance
                                  (multiple-value-bind (relations acquired)
                                      (acquire-relation-maintenance-locks '(1) callback)
                                    (unwind-protect :returned
                                      (release-relation-maintenance-locks relations acquired)))))))))
                   (lambda (worker outcome)
                     (await-relation-resource-request)
                     (release-relation-build-locks '(1) token)
                     (sb-thread:join-thread worker :timeout 5 :default :timeout)
                     (rove:ok (eq :returned (car outcome)))
                     (rove:ok (eq (if (eq exit :throw) :thrown :returned) result))
                     (rove:ok (equal '(1 1) at-grant))
                     (rove:ok (eql 0 queued-at-grant))
                     (rove:ok (zerop (hash-table-count *relation-resource-requests*)))
                     (rove:ok (equal '(0 0) (multiple-value-list (relation-resource-footprint))))))
               (release-relation-build-locks '(1) token))))
         :objects 1 :owners 2))))
