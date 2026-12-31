;;;; Recoverable cleanup of owned files, open streams and shared temp scopes.

(in-package #:pg)

(declaim (notinline unlink-query-temp-file))

(defun unlink-query-temp-file (pathname)
  (delete-file pathname))

(defun forget-query-temp-file-space (pathname)
  (check-query-temp-owner-domain *query-temp-cleanup-owner*)
  (when *query-temp-space-sample*
    (let ((files (query-temp-space-sample-file-bytes *query-temp-space-sample*)))
      (when files
        (decf (query-temp-space-sample-live-bytes *query-temp-space-sample*)
              (gethash pathname files 0))
        (remhash pathname files))))
  (when *query-temp-quota*
    (let* ((quota *query-temp-quota*)
           (size (gethash pathname (query-temp-quota-file-sizes quota) 0)))
      (decf (query-temp-quota-used-bytes quota) size)
      (remhash pathname (query-temp-quota-file-sizes quota))
      (let ((streams nil))
        (maphash (lambda (stream path)
                   (when (equal path pathname)
                     (push stream streams)))
                 (query-temp-quota-stream-paths quota))
        (dolist (stream streams)
          (remhash stream (query-temp-quota-stream-paths quota))))))
  (values))

(defun report-query-temp-cleanup-failure (pathname condition)
  "Report a cleanup failure without replacing the exit being cleaned up."
  (handler-case
      (format *error-output* "pg-lisp: query temp cleanup failed for ~a: ~a~%" pathname condition)
    (serious-condition () nil))
  (values))

(defun call-with-query-temp-cleanup (pathname function)
  "Run cleanup and retain or report its failure without replacing the original exit."
  (check-query-temp-owner-domain *query-temp-cleanup-owner*)
  (labels ((failed (condition)
             (if *query-temp-cleanup-owner*
                 (setf (query-temp-cleanup-owner-failure-path *query-temp-cleanup-owner*) pathname
                       (query-temp-cleanup-owner-failure *query-temp-cleanup-owner*) condition)
                 (report-query-temp-cleanup-failure pathname condition))
             nil))
    (handler-case (funcall function)
      (sb-ext:timeout (condition) (failed condition))
      (error (condition) (failed condition)))))

(defun query-temp-file-absent-p (pathname)
  "Return true only when lstat confirms PATHNAME is absent."
  (handler-case
      (progn (sb-posix:lstat (namestring pathname)) nil)
    (sb-posix:syscall-error (condition)
      (if (= (sb-posix:syscall-errno condition) sb-posix:enoent)
          t
          (error condition)))))

(defun prune-query-temp-stream-entries ()
  "Discard entries with neither a stream nor a pathname left to delete."
  (when *query-temp-cleanup-owner*
    (setf (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*)
          (remove-if (lambda (entry)
                       (and (null (query-temp-stream-entry-stream entry))
                            (not (query-temp-stream-entry-delete-p entry))))
                     (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))))
  (values))

(defun discharge-query-temp-stream (stream)
  "Retire confirmed-closed stream references; keep paths still awaiting deletion."
  (when (and stream (not (query-temp-stream-open-p stream)))
    (when *query-temp-quota*
      (remhash stream (query-temp-quota-stream-paths *query-temp-quota*)))
    (when *query-temp-cleanup-owner*
      (dolist (entry (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))
        (when (eq stream (query-temp-stream-entry-stream entry))
          (setf (query-temp-stream-entry-stream entry) nil))))
    (prune-query-temp-stream-entries))
  (values))

(defun abort-query-temp-stream (stream pathname)
  "Make bounded abort-close attempts without a deadline, then discharge if closed.

Use the stream API; unresolved streams remain owned for later cleanup."
  (check-query-temp-owner-domain *query-temp-cleanup-owner*)
  (when stream
    (sb-sys:without-interrupts
      (sb-sys:with-deadline (:seconds nil :override t)
        (loop repeat 2
              while (query-temp-stream-open-p stream)
              do (call-with-query-temp-cleanup pathname (lambda () (close stream :abort t)))))))
  (discharge-query-temp-stream stream)
  (not (and stream (query-temp-stream-open-p stream))))

(defun pending-query-temp-stream-open-p (pathname)
  "Check other pending owners with the same quota for a possibly open stream."
  (let ((owners
          (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
            (loop for owner in *query-temp-pending-cleanups*
                  when (and (not (eq owner *query-temp-cleanup-owner*))
                            (eq (query-temp-cleanup-owner-quota owner) *query-temp-quota*))
                    collect owner))))
    (some (lambda (owner)
            (some (lambda (entry)
                    (and (equal pathname (query-temp-stream-entry-pathname entry))
                         (query-temp-entry-open-p entry)))
                  (query-temp-cleanup-owner-entries owner)))
          owners)))

(defun close-query-temp-file-streams (pathname)
  "Close this owner's streams and check all known streams before deleting PATHNAME.

A foreign pending owner can block deletion; this function does not close it."
  (check-query-temp-owner-domain *query-temp-cleanup-owner*)
  (when *query-temp-cleanup-owner*
    (dolist (entry (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))
      (when (equal pathname (query-temp-stream-entry-pathname entry))
        (abort-query-temp-stream (query-temp-stream-entry-stream entry) pathname))))
  (and (not (pending-query-temp-stream-open-p pathname))
       (or (null *query-temp-cleanup-owner*)
           (notany (lambda (entry)
                     (and (equal pathname (query-temp-stream-entry-pathname entry))
                          (query-temp-entry-open-p entry)))
                   (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*)))
       (or (null *query-temp-quota*)
           (loop for stream being the hash-keys of (query-temp-quota-stream-paths *query-temp-quota*)
                   using (hash-value path)
                 never (and (equal path pathname) (query-temp-stream-open-p stream))))))

(defun delete-query-temp-file (pathname)
  "Return true if PATHNAME is gone and the quota charge has been released.
A failed deletion retains ownership unless lstat confirms the file is absent."
  (prog1
      (sb-sys:without-interrupts
        (sb-sys:with-deadline (:seconds nil :override t)
          (when (and (close-query-temp-file-streams pathname)
                     (or (call-with-query-temp-cleanup
                          pathname (lambda () (unless (query-temp-file-absent-p pathname)
                                                (unlink-query-temp-file pathname))))
                         (call-with-query-temp-cleanup
                          pathname (lambda () (query-temp-file-absent-p pathname)))))
            (forget-query-temp-file-space pathname)
            (when *query-temp-cleanup-owner*
              (dolist (entry (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))
                (when (equal pathname (query-temp-stream-entry-pathname entry))
                  (setf (query-temp-stream-entry-delete-p entry) nil))))
            t)))
    (prune-query-temp-stream-entries)))

(defun cleanup-query-temp-files ()
  "Make bounded cleanup attempts for the current owner without a deadline.

Retain unresolved files and their charges.  Do not remove a configured shared
temporary directory."
  (check-query-temp-owner-domain *query-temp-cleanup-owner*)
  (sb-sys:without-interrupts
    (sb-sys:with-deadline (:seconds nil :override t)
      (loop repeat 2 do
        (dolist (entry (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))
          (when (query-temp-stream-entry-delete-p entry)
            (let ((pathname (query-temp-stream-entry-pathname entry)))
              (call-with-query-temp-cleanup pathname (lambda () (delete-query-temp-file pathname))))))
        (dolist (entry (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))
          (let ((stream (query-temp-stream-entry-stream entry))
                (path (query-temp-stream-entry-pathname entry)))
            (when (and stream (not (query-temp-stream-entry-delete-p entry)))
              (abort-query-temp-stream stream path)
              (unless (query-temp-stream-open-p stream)
                (remhash stream (query-temp-quota-stream-paths *query-temp-quota*)))))))
      (when (and (notany #'query-temp-stream-entry-delete-p
                         (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))
                 *query-temp-scope-directory* (null *query-temp-directory*))
        (call-with-query-temp-cleanup
         *query-temp-scope-directory*
         (lambda ()
           (uiop:delete-directory-tree *query-temp-scope-directory*
                                       :validate t :if-does-not-exist :ignore)))
        (when (call-with-query-temp-cleanup
               *query-temp-scope-directory*
               (lambda () (query-temp-file-absent-p *query-temp-scope-directory*)))
          (setf *query-temp-scope-directory* nil)))))
  (values))

(defun query-temp-owner-unresolved-p (owner)
  "Return whether OWNER still holds a stream, pathname or private directory."
  (or (some (lambda (entry)
              (or (query-temp-stream-entry-delete-p entry)
                  (query-temp-entry-open-p entry)))
            (query-temp-cleanup-owner-entries owner))
      (and (query-temp-cleanup-owner-directory owner)
           (null (query-temp-cleanup-owner-temporary-directory owner)))))

(defmacro with-query-temp-owner-files ((owner) &body body)
  "Restore the cleanup owner's quota and directories for BODY.
The caller must check authority before entry and choose when to save
the directory. Final cleanup can supersede an enclosing file scope."
  `(let* ((*query-temp-cleanup-owner* ,owner)
          (*query-temp-quota* (query-temp-cleanup-owner-quota *query-temp-cleanup-owner*))
          (*query-temp-scope-directory* (query-temp-cleanup-owner-directory *query-temp-cleanup-owner*))
          (*query-temp-directory* (query-temp-cleanup-owner-temporary-directory *query-temp-cleanup-owner*)))
     ,@body))

(defun run-query-temp-owner-cleanup (owner)
  "Clean OWNER while it remains reachable in the pending list.

The pending lock protects list and state changes, not file I/O. For an
adopted owner the domain lock remains held during I/O. An unresolved owner
returns to pending; a resolved owner leaves both lists."
  (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
    (check-query-temp-owner-domain owner)
    (assert (eq :cleaning (query-temp-cleanup-owner-state owner))))
  (with-query-temp-owner-files (owner)
    (setf (query-temp-cleanup-owner-failure owner) nil)
    (unwind-protect
         (call-with-query-temp-cleanup
          *query-temp-scope-directory* #'cleanup-query-temp-files)
      (setf (query-temp-cleanup-owner-directory owner) *query-temp-scope-directory*)
      (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
        (if (query-temp-owner-unresolved-p owner)
            (setf (query-temp-cleanup-owner-state owner) :pending)
            (progn
              (setf *query-temp-pending-cleanups*
                    (delete owner *query-temp-pending-cleanups* :test #'eq))
              (let ((domain (query-temp-cleanup-owner-domain owner)))
                (when domain
                  (setf (query-temp-cleanup-domain-owners domain)
                        (delete owner (query-temp-cleanup-domain-owners domain) :test #'eq)
                        (cdr (query-temp-cleanup-owner-domain-link owner)) nil)))
              (setf (cdr (query-temp-cleanup-owner-link owner)) nil
                    (query-temp-cleanup-owner-state owner) :resolved)))))
    (when (query-temp-cleanup-owner-failure owner)
      (report-query-temp-cleanup-failure
       (query-temp-cleanup-owner-failure-path owner) (query-temp-cleanup-owner-failure owner))))
  (values))

(defun finish-query-temp-scope ()
  "Finish the scope, publishing any outstanding resources before cleanup."
  (sb-sys:without-interrupts
    (sb-sys:with-deadline (:seconds nil :override t)
      (let ((owner *query-temp-cleanup-owner*))
        (when (claim-query-temp-owner-cleanup owner :finish-p t)
          (setf (query-temp-cleanup-owner-directory owner) *query-temp-scope-directory*)
          (run-query-temp-owner-cleanup owner)))))
  (values))

(defun retry-query-temp-owner-cleanup (owner)
  (sb-sys:without-interrupts
    (sb-sys:with-deadline (:seconds nil :override t)
      (when (claim-query-temp-owner-cleanup owner)
        (run-query-temp-owner-cleanup owner))))
  (values))

(defun retry-pending-query-temp-cleanup (&optional domain)
  "Retry this thread's unadopted owners, or DOMAIN's owners under its authority."
  (when domain
    (unless (and (query-temp-cleanup-domain-p domain)
                 (eq domain *query-temp-cleanup-domain*)
                 (sb-thread:holding-mutex-p (query-temp-cleanup-domain-lock domain)))
      (error "temporary cleanup retry requires domain authority")))
  ;; Ordinary cleanup belongs to this thread until it exits. Shutdown
  ;; can take over only afterward. Domain publication requires the lock
  ;; held above. An empty list rules out a retry in either case.
  (unless *query-temp-pending-cleanups*
    (return-from retry-pending-query-temp-cleanup (values)))
  (sb-sys:without-interrupts
    (sb-sys:with-deadline (:seconds nil :override t)
      (let ((owners
              (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
                (loop for owner in *query-temp-pending-cleanups*
                      when (and (query-temp-owner-retry-authorized-p owner domain)
                                (eq :pending (query-temp-cleanup-owner-state owner)))
                        collect owner))))
        (dolist (owner owners)
          (retry-query-temp-owner-cleanup owner)))))
  (values))

(defun call-with-entered-query-temp-owner (owner function &optional retry-pending-p)
  "Restore an authorized file scope. Only an active scope can write its
directory back. Once cleanup takes over, its result is authoritative."
  (with-query-temp-owner-files (owner)
    (let ((*query-temp-file-scope-active-p* t))
      (unwind-protect
           (progn
             (when retry-pending-p
               (retry-pending-query-temp-cleanup (query-temp-cleanup-owner-domain owner)))
             (funcall function))
        (when (eq :active (query-temp-cleanup-owner-state owner))
          (setf (query-temp-cleanup-owner-directory owner) *query-temp-scope-directory*))))))

(defun call-with-query-temp-owner (owner function &optional (retry-pending-p t))
  "Use an existing scope without cleaning it when FUNCTION returns.
Restore its directory and shared quota for this thread, retaining the directory
on exit unless cleanup has resolved the owner."
  (unless (or (query-temp-cleanup-owner-domain owner)
              (eq (query-temp-cleanup-owner-thread owner) sb-thread:*current-thread*))
    (error "temporary scope belongs to another thread"))
  (enter-query-temp-owner owner)
  (when (or *backend* (not (query-temp-cleanup-owner-domain owner)))
    (setf (query-temp-quota-limit (query-temp-cleanup-owner-quota owner))
          (effective-query-temp-file-limit *backend*)))
  (if (eq owner *query-temp-cleanup-owner*)
      (funcall function)
      (call-with-entered-query-temp-owner owner function retry-pending-p)))

(defun close-query-temp-owner (owner)
  "Transfer unresolved files to ordinary pending cleanup without losing charges."
  (call-with-query-temp-owner
   owner
   (lambda ()
     (case (query-temp-cleanup-owner-state owner)
       (:active (finish-query-temp-scope))
       (:pending (retry-query-temp-owner-cleanup owner))))
   (and (null (query-temp-cleanup-owner-domain owner))
        (eq :active (query-temp-cleanup-owner-state owner))))
  (values))

(defun ensure-query-temp-acquisition-ready ()
  "Require a scope owner and reject new files while its cleanup remains pending."
  (let ((owner *query-temp-cleanup-owner*))
    (unless owner (error "query temporary stream requires an active scope owner"))
    (enter-query-temp-owner owner)
    (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
      (unless (eq :active (query-temp-cleanup-owner-state owner))
        (error "query temporary stream requires an active scope owner"))
      (when (some (lambda (pending)
                    (query-temp-owner-retry-authorized-p
                     pending (query-temp-cleanup-owner-domain owner)))
                  *query-temp-pending-cleanups*)
        (ereport "58030" "previous temporary file cleanup remains incomplete"))))
  (values))

(defun query-temp-pending-cleanup-status (&optional (limit 10))
  "Return pending counts and up to LIMIT paths.

Unknown stream states count as open. Paths can repeat; TRUNCATED means some
paths were omitted."
  (check-type limit (integer 0 1000))
  (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
    (let ((records 0) (streams 0) (paths nil) (listed 0) (truncated nil))
      (dolist (owner *query-temp-pending-cleanups*)
        (incf records)
        (dolist (entry (query-temp-cleanup-owner-entries owner))
          (let ((open (query-temp-entry-open-p entry)))
            (when open (incf streams))
            (when (or open (query-temp-stream-entry-delete-p entry))
              (if (< listed limit)
                  (progn (push (query-temp-stream-entry-pathname entry) paths) (incf listed))
                  (setf truncated t))))))
      (list :records records :open-streams streams :paths (nreverse paths) :truncated truncated))))

(defun call-with-new-query-temp-files (function)
  "Own the outermost temporary files through every exit from FUNCTION.
An existing owner would keep the files alive after return. Allocate a
fresh owner here so even interrupted cleanup can be retried."
  (let* ((*query-temp-file-scope-active-p* t)
         (*query-temp-scope-directory* nil)
         (*query-temp-quota* (or *query-temp-quota* (backend-query-temp-quota *backend*)))
         (*query-temp-cleanup-owner* (make-query-temp-scope-owner *query-temp-quota*)))
    (setf (query-temp-cleanup-owner-temporary-directory *query-temp-cleanup-owner*)
          *query-temp-directory*)
    (sb-sys:without-interrupts
      (unwind-protect
           (progn
             (retry-pending-query-temp-cleanup)
             (sb-sys:with-local-interrupts (funcall function)))
        (finish-query-temp-scope)))))

(defmacro with-query-temp-files (&body body)
  "Reuse the caller's scope or own a fresh one. Compile BODY just once
even when it contains a large join, sort or index build loop."
  (let ((run (gensym "TEMP-FILE-BODY-")))
    `(flet ((,run () ,@body))
       (declare (dynamic-extent #',run))
       (if *query-temp-file-scope-active-p*
           (,run)
           (call-with-new-query-temp-files #',run)))))
