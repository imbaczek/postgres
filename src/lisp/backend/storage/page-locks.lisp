;;;; page-locks.lisp -- watch heap page versions through private edits.

(in-package #:pg)

(defstruct (page-lock (:constructor make-page-lock (incarnation streams node fork block)))
  "Active writers pin the identity while building private copies. The mutex
is needed only to accept and install an edit. A retired file has no current
generation, even if a new file reuses its node and block."
  (incarnation nil :read-only t)
  (streams nil :read-only t)
  (node nil :read-only t)
  (fork nil :read-only t)
  (block nil :read-only t)
  (mutex (sb-thread:make-mutex :name "pg page content") :read-only t)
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
  "Find a nonretired pin in this storage domain. Caller holds *SMGR-LOCK*."
  (loop for owner in *pinned-page-locks*
        when (and (eql node (page-lock-node owner))
                  (eql block (page-lock-block owner))
                  (eq fork (page-lock-fork owner))
                  (page-lock-generation owner)
                  (page-lock-store-p owner))
          return owner))

(defun pin-page-lock (node fork block)
  "Caller masks interrupts until the matching cleanup is installed."
  (declare (special *wal-storage-incarnation*))
  (with-smgr-lock
    (let ((lock (or (find-live-page-lock node fork block)
                    (let ((new (make-page-lock *wal-storage-incarnation* *relation-streams* node fork block)))
                      (push new *pinned-page-locks*)
                      new))))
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

(defun invalidate-page-locks-locked (&optional node fork first (count 1))
  "Notify outstanding proposals before the addressed bytes change.
Without FIRST retire the fork, or the whole stream table on close."
  (dolist (lock *pinned-page-locks*)
    (when (and (eq (page-lock-streams lock) *relation-streams*)
               (or (not node) (and (eql (page-lock-node lock) node) (eq (page-lock-fork lock) fork))))
      (cond ((null first) (setf (page-lock-generation lock) nil))
            ((and (page-lock-generation lock)
                  (<= first (page-lock-block lock)) (< (page-lock-block lock) (+ first count)))
             (incf (page-lock-generation lock)))))))

(defun note-wal-page-change (key)
  "Caller holds WAL. A proposal registers before its first WAL read.
If a change sees no pins, any new proposal will read the resulting page
or a later one."
  (when *pinned-page-locks*
    (with-smgr-lock
      (invalidate-page-locks-locked (first key) (second key) (third key)))))
