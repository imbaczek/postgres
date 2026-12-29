;;;; Exercise index-only eligibility on real heap, VM and B-tree pages.

(in-package #:pg)

(defun call-with-index-only-visibility-test (function)
  (call-with-bitmap-heap
   (lambda (table path)
     (let* ((*wal-ready* t)
            (index (select-scan-path-index path)))
       (with-statement-snapshot (snapshot (lambda (token)
                                            (register-active-snapshot *current-snapshot* token)))
         (call-with-btree-relation-read-lease
          (pg-index-relfilenode index)
          (lambda (lease)
            (funcall function table index snapshot lease))))))
   2))

(rove:deftest index-only-visibility-admission
    (call-with-index-only-visibility-test
     (lambda (table index snapshot lease)
       (let ((node (pg-class-relfilenode table)))
         (visibilitymap-mark-visible node 0)
         (visibilitymap-mark-visible node 1 t)
         (flet ((open-proof () (open-index-only-visibility table index snapshot lease)))
           (let ((*wal-ready* nil)) (rove:ok (null (open-proof))))
           (let ((*current-snapshot* (copy-snapshot snapshot))) (rove:ok (null (open-proof))))
           (let ((*physical-recovery-state* '(:standby t))) (rove:ok (null (open-proof))))
           (let ((*statement-snapshot-registrations* nil)) (rove:ok (null (open-proof))))
           (rove:ok (null (open-index-only-visibility table index snapshot nil)))
           (rove:ok (null (open-index-only-visibility table index (copy-snapshot snapshot) lease)))
           (call-with-btree-relation-read-lease
            (+ 100 (pg-index-relfilenode index))
            (lambda (other)
              (rove:ok (null (open-index-only-visibility table index snapshot other)))))
           (let ((proof (open-proof)))
             (unwind-protect
                  (progn
                    (rove:ok (index-only-page-visible-p proof 0))
                    (rove:ok (index-only-page-visible-p proof 1))
                    (rove:ok (= 1 (index-only-visibility-reads proof)))
                    (rove:ok (not (index-only-page-visible-p proof 2)))
                    (rove:ok (not (index-only-page-visible-p proof +vm-heap-blocks-per-page+)))
                    (rove:ok (= 2 (index-only-visibility-reads proof)))
                    (let ((*physical-recovery-state* '(:standby t)))
                      (rove:ok (not (index-only-page-visible-p proof 0))))
                    (let ((*current-snapshot* (copy-snapshot snapshot)))
                      (rove:ok (not (index-only-page-visible-p proof 0))))
                    (let ((*wal-storage-incarnation* (list :new)))
                      (rove:ok (not (index-only-page-visible-p proof 0))))
                    (incf (pg-class-heap-generation table))
                    (rove:ok (not (index-only-page-visible-p proof 0))))
               (close-index-only-visibility proof))
             (rove:ok (null (buf-page-handle-page (index-only-visibility-handle proof))))))))))

(rove:deftest index-only-visibility-lease-boundary
    (call-with-index-only-visibility-test
     (lambda (table index snapshot lease)
       (let ((node (pg-class-relfilenode table)))
         (flet ((open-proof () (open-index-only-visibility table index snapshot lease)))
           (let ((missing (open-proof)))
             (unwind-protect
                  (rove:ok (not (index-only-page-visible-p missing 0)))
               (close-index-only-visibility missing)))
           (visibilitymap-mark-visible node 0)
           (let ((proof (open-proof)))
             (unwind-protect
                  (progn
                    (rove:ok (index-only-page-visible-p proof 0))
                    (release-btree-read-lease lease)
                    (rove:ok (null (open-proof)))
                    (visibilitymap-clear node 0)
                    (call-with-btree-relation-read-lease
                     (pg-index-relfilenode index)
                     (lambda (next)
                       (let ((fresh (open-index-only-visibility table index snapshot next)))
                         (unwind-protect
                              (progn
                                (rove:ok (not (index-only-page-visible-p fresh 0)))
                                ;; Even if VACUUM has since certified the page, the
                                ;; old TID may refer to a now-recycled line pointer.
                                (visibilitymap-mark-visible node 0 t)
                                (rove:ok (= 3 (visibilitymap-status node 0)))
                                (rove:ok (not (index-only-page-visible-p proof 0))))
                           (close-index-only-visibility fresh))))))
               (close-index-only-visibility proof))
             (rove:ok (not (index-only-page-visible-p proof 0)))))))))

(rove:deftest index-only-visibility-publication
    (call-with-index-only-visibility-test
     (lambda (table index snapshot lease)
       (let ((node (pg-class-relfilenode table)))
         (visibilitymap-mark-visible node 0 t)
         (rove:ok
          (eq :discard
              (catch 'stop
                (with-wal-page-batch
                  (visibilitymap-clear node 0)
                  (assert (zerop (visibilitymap-status node 0)))
                  (assert (not (open-index-only-visibility table index snapshot lease)))
                  (throw 'stop :discard)))))
         (rove:ok (= 3 (visibilitymap-status node 0)))
         (with-visibilitymap-page-batch (node 0 0) t)
         (rove:ok (zerop (visibilitymap-status node 0)))
         (let ((proof (open-index-only-visibility table index snapshot lease)))
           (unwind-protect
                (progn
                  (rove:ok (not (index-only-page-visible-p proof 0)))
                  (rove:ok (= 1 (index-only-visibility-reads proof))))
             (close-index-only-visibility proof)))))))

(rove:deftest index-only-visibility-writer-wait
    (call-with-index-only-visibility-test
     (lambda (table index snapshot lease)
       (visibilitymap-mark-visible (pg-class-relfilenode table) 0)
       (let* ((proof (open-index-only-visibility table index snapshot lease))
              (state (btree-read-lease-lock-state lease))
              (entered (sb-thread:make-semaphore))
              (release (sb-thread:make-semaphore))
              (writer (btree-admission-test-worker *btree-relation-locks* state :write entered release)))
         (unwind-protect
              (progn
                (rove:ok (sb-ext:wait-for (= 1 (fifth (btree-admission-test-owners state))) :timeout 5))
                (rove:ok (index-only-page-visible-p proof 0))
                (rove:ok (zerop (sb-thread:semaphore-count entered)))
                (release-btree-read-lease lease)
                (rove:ok (sb-thread:wait-on-semaphore entered :timeout 5))
                (rove:ok (not (index-only-page-visible-p proof 0))))
           (close-index-only-visibility proof)
           (release-btree-read-lease lease)
           (sb-thread:signal-semaphore release)
           (rove:ok (eq :done (sb-thread:join-thread writer :timeout 5 :default :timeout))))
         (rove:ok (equal '(0 0 0 nil 0 nil) (btree-admission-test-owners state)))))))

(rove:deftest index-only-visibility-registration-reuse
    (call-with-index-only-visibility-test
     (lambda (table index snapshot lease)
       (visibilitymap-mark-visible (pg-class-relfilenode table) 0)
       (let ((token (first *statement-snapshot-registrations*))
             (proof (open-index-only-visibility table index snapshot lease)))
         (unwind-protect
              (progn
                (rove:ok (index-only-page-visible-p proof 0))
                (release-snapshot-registration token)
                (rove:ok (not (index-only-page-visible-p proof 0)))
                (register-active-snapshot snapshot token)
                (rove:ok (not (index-only-page-visible-p proof 0))))
           (close-index-only-visibility proof))))))
