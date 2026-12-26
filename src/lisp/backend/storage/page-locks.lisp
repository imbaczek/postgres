;;;; page-locks.lisp -- watch heap page versions through private edits.

(in-package #:pg)

(defstruct (page-lock (:constructor make-page-lock (incarnation streams node fork block mutex)))
  "One outstanding physical content or extension key. A retired file has no
valid generation, but the mutex stays common to its queued users and any
replacement at the same address."
  (incarnation nil :read-only t)
  (streams nil :read-only t)
  (node nil :read-only t)
  (fork nil :read-only t)
  (block nil :read-only t)
  (mutex nil :read-only t)
  (users 0)
  (generation 0))

(defvar *pinned-page-locks* nil
  "One entry per page with outstanding proposals. Under *SMGR-LOCK*.
This list is bounded by the current writers, independent of the file size.")

(defun page-lock-store-p (lock)
  (declare (special *wal-storage-incarnation*))
  (and (eq (page-lock-incarnation lock) *wal-storage-incarnation*)
       (eq (page-lock-streams lock) *relation-streams*)))

(defun find-live-page-lock (node fork block)
  "Return the current generation's pin and any mutex still in use.
Newer pins come first. The registry mutex protects both answers."
  (loop for owner in *pinned-page-locks*
        when (and (eql node (page-lock-node owner))
                  (eql block (page-lock-block owner))
                  (eq fork (page-lock-fork owner))
                  (page-lock-store-p owner))
          return (values (and (page-lock-generation owner) owner)
                         (page-lock-mutex owner))))

(defun pin-page-lock (node fork block)
  "Caller masks interrupts until the matching cleanup is installed."
  (declare (special *wal-storage-incarnation*))
  (with-smgr-lock
    (multiple-value-bind (lock mutex) (find-live-page-lock node fork block)
      (unless lock
        (setf lock (make-page-lock *wal-storage-incarnation* *relation-streams* node fork block
                                   (or mutex (sb-thread:make-mutex :name (if (eq block :extension)
                                                                             "pg heap extension"
                                                                             "pg page content")))))
        (push lock *pinned-page-locks*))
      (incf (page-lock-users lock))
      lock)))

(defun call-with-page-lock-pin (node fork block function)
  "Keep the version alive from before the owned read through publication.
Pinning neither holds a file open nor grants access to the page contents."
  (sb-sys:without-interrupts
    (let ((lock (pin-page-lock node fork block)))
      (unwind-protect
           (sb-sys:with-local-interrupts (funcall function lock))
        (sb-sys:with-deadline (:seconds nil :override t)
          (with-smgr-lock
            (when (zerop (decf (page-lock-users lock)))
              (setf *pinned-page-locks* (delete lock *pinned-page-locks* :test #'eq)))))))))

(defun current-page-generation (lock)
  "A changed page admits a retry. A replacement file does not inherit
the candidate TIDs from its predecessor."
  (or (with-smgr-lock
        (and (page-lock-store-p lock) (page-lock-generation lock)))
      (ereport "40001" "relation storage changed during page update")))

(defvar *held-heap-page-locks* nil
  "Innermost first. A multi-page UPDATE owns extension below its source pages.")

(defun call-with-heap-page-content (lock function &optional try-earlier-p)
  "Serialize a private edit through publication. A queued editor must
still belong to this storage identity. Only UPDATE can add a page while
holding one. Its newly discovered insertion target may precede the sources.
Return :BUSY without waiting for such a target if it is already locked."
  (declare (special *wal-lock*))
  (let* ((outer (first *held-heap-page-locks*))
         (block (page-lock-block lock))
         (mutex (page-lock-mutex lock)))
    (assert (not (sb-thread:holding-mutex-p *wal-lock*)))
    (when (sb-thread:holding-mutex-p mutex)
      (ereport "40001" "relation storage changed during page update"))
    (when outer
      (assert (and (integerp block)
                   (eql (page-lock-node lock) (page-lock-node outer))
                   (eq :extension (page-lock-block (car (last *held-heap-page-locks*)))))))
    (flet ((edit ()
             (current-page-generation lock)
             (let ((*held-heap-page-locks* (cons lock *held-heap-page-locks*)))
               (funcall function))))
      (cond ((eq block :extension)
             (with-observed-mutex (:heap-extension mutex) (edit)))
            ((and outer (integerp (page-lock-block outer)) (< block (page-lock-block outer)))
             (assert try-earlier-p)
             (with-observed-mutex (:page-content mutex :wait-p nil)
               (return-from call-with-heap-page-content (edit)))
             :busy)
            (t (with-observed-mutex (:page-content mutex) (edit)))))))

(defun call-with-heap-page-lock (node block function &optional try-earlier-p)
  "Reuse the caller's pin when a scalar claim edits its tuple header or
an UPDATE inserts into one of its own source pages. A retired pin cannot
be replaced partway through either operation."
  (let ((held (find block *held-heap-page-locks* :key #'page-lock-block)))
    (if held
        (progn
          (assert (eql node (page-lock-node held)))
          (current-page-generation held)
          (funcall function))
        (call-with-page-lock-pin
         node :main block
         (lambda (lock) (call-with-heap-page-content lock function try-earlier-p))))))

(defmacro with-heap-page-lock ((node block) &body body)
  `(call-with-heap-page-lock ,node ,block (lambda () ,@body)))

(defun invalidate-page-locks-locked (&optional node fork first (count 1))
  "Notify outstanding proposals before the addressed bytes change.
Without FIRST retire the fork, or the whole stream table on close."
  (dolist (lock *pinned-page-locks*)
    (when (and (eq (page-lock-streams lock) *relation-streams*)
               (or (not node) (and (eql (page-lock-node lock) node) (eq (page-lock-fork lock) fork))))
      (cond ((null first) (setf (page-lock-generation lock) nil))
            ((and (page-lock-generation lock) (integerp (page-lock-block lock))
                  (<= first (page-lock-block lock)) (< (page-lock-block lock) (+ first count)))
             (incf (page-lock-generation lock)))))))

(defun note-wal-page-change (key)
  "Caller holds WAL. A proposal registers before its first WAL read.
If a change sees no pins, any new proposal will read the resulting page
or a later one."
  (when *pinned-page-locks*
    (with-smgr-lock
      (invalidate-page-locks-locked (first key) (second key) (third key)))))
