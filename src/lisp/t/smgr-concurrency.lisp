;;;; Paired cold SELECTs in the disposable JOIN/DDL server.

(in-package #:pg)

(defvar *smgr-test-release* nil)
(defvar *smgr-test-started* nil)
(defvar *smgr-test-other* nil)
(defvar *smgr-test-reader* nil)

(defvar *smgr-test-writer* nil)
(defvar *smgr-test-written* nil)

(defun smgr-test-arm (first second)
  "Force a real home read for both heaps. Signal only after a successful
transfer with no registry or WAL ownership and the right fork mutex."
  (assert (null *smgr-test-reader*))
  (let* ((tables (database-tables (gethash "postgres" (catalog-databases *catalog*))))
         (a (pg-class-relfilenode (gethash first tables)))
         (b (pg-class-relfilenode (gethash second tables)))
         (old (symbol-function 'smgr-read-home-page))
         (write (symbol-function 'smgr-finish-write))
         (written (sb-thread:make-semaphore))
         (release (sb-thread:make-semaphore))
         (started (sb-thread:make-semaphore))
         (other (sb-thread:make-semaphore)))
    (with-smgr-lock
      (smgr-invalidate-clean-relation-locked a)
      (smgr-invalidate-clean-relation-locked b))
    (setf *smgr-test-reader* old
          *smgr-test-writer* write
          *smgr-test-written* written
          (symbol-function 'smgr-finish-write)
          (lambda (file block count)
            (multiple-value-prog1
                (funcall write file block count)
              (when (and (zerop block) (equal (smgr-fork-key file) (list b :main)))
                (assert (and (sb-thread:holding-mutex-p (smgr-fork-mutex file))
                             (not (sb-thread:holding-mutex-p *smgr-lock*))))
                (sb-thread:signal-semaphore written))))
          *smgr-test-release* release
          *smgr-test-started* started
          *smgr-test-other* other
          (symbol-function 'smgr-read-home-page)
          (lambda (file block &optional scratch)
            (let ((page (funcall old file block scratch)))
              (destructuring-bind (node kind) (smgr-fork-key file)
                (when (and page (zerop block) (eq kind :main) (or (= node a) (= node b)))
                  (assert (and (sb-thread:holding-mutex-p (smgr-fork-mutex file))
                               (not (sb-thread:holding-mutex-p *smgr-lock*))
                               (not (sb-thread:holding-mutex-p *wal-lock*))))
                  (if (= node a)
                      (progn
                        (sb-thread:signal-semaphore started)
                        (unless (sb-thread:wait-on-semaphore release :timeout 20)
                          (error "paused SELECT exceeded its deadline")))
                      (progn
                        ;; The following DML may read the same page under WAL.
                        (setf (symbol-function 'smgr-read-home-page) old)
                        (sb-thread:signal-semaphore other)))))
              page))))
  :armed)

(defun smgr-test-release ()
  (setf (symbol-function 'smgr-read-home-page) (shiftf *smgr-test-reader* nil)
        (symbol-function 'smgr-finish-write) (shiftf *smgr-test-writer* nil))
  (unwind-protect
       (progn
         (assert (sb-thread:try-semaphore *smgr-test-other*))
         (assert (sb-thread:try-semaphore *smgr-test-written*)))
    (sb-thread:signal-semaphore *smgr-test-release*))
  :overlapped)

(defun smgr-test-owners ()
  (flet ((owner (mutex)
           (let ((thread (sb-thread:mutex-owner mutex)))
             (when thread (sb-thread:thread-name thread)))))
    (list :wal (owner *wal-lock*) :registry (owner *smgr-lock*)
          :lifecycle (owner *smgr-lifecycle-lock*) :users *smgr-users*
          :forks (sb-thread:with-mutex (*smgr-lock* :wait-p nil)
                   (loop for file being the hash-values of *relation-streams*
                         when (plusp (smgr-fork-users file))
                           collect (list (smgr-fork-key file) (smgr-fork-users file)
                                         (owner (smgr-fork-mutex file))))))))
