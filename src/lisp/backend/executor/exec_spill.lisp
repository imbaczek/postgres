;;;; exec_spill.lisp -- bounded-memory executor spill files and row stores.

(in-package #:pg)

;; As in PostgreSQL's temp_file_limit, NIL means unlimited. The command line
;; can set a per-query cap; nested spill scopes share one quota.
(defparameter *query-temp-file-limit-bytes* nil
  "Maximum live temporary-file bytes per backend, or NIL for no limit.")

(defvar *query-temp-files* nil)
(defvar *query-temp-file-scope-active-p* nil)
(defvar *query-temp-quota* nil)
(defstruct query-temp-space-sample
  file-bytes
  (live-bytes 0)
  (peak-bytes 0))
(defvar *query-temp-space-sample* nil
  "Live spill-file high-water accounting for one EXPLAIN ANALYZE execution.")
(defvar *query-temp-test-pause-initialized-p* nil)
(defvar *query-temp-test-pause-done-p* nil)
(defvar *query-temp-test-ready-file* nil)
(defvar *query-temp-test-release-file* nil)
(defstruct (query-temp-quota (:constructor make-query-temp-quota (limit)))
  limit
  (used-bytes 0)
  private-owner
  file-size-map
  stream-path-map)

(defun query-temp-quota-file-sizes (quota)
  "Keep fileless spools free of tracking tables. Publish one map per shared quota."
  (or (query-temp-quota-file-size-map quota)
      (let ((new (make-hash-table :test #'equal)))
        (or (sb-ext:compare-and-swap (query-temp-quota-file-size-map quota) nil new) new))))

(defun query-temp-quota-stream-paths (quota)
  "Track stream identity separately from pathname equality."
  (or (query-temp-quota-stream-path-map quota)
      (let ((new (make-hash-table :test #'eq)))
        (or (sb-ext:compare-and-swap (query-temp-quota-stream-path-map quota) nil new) new))))

(defun effective-query-temp-file-limit (backend)
  "Use the backend override in KiB, falling back to the server byte limit."
  (let ((limit (and backend (gethash "temp_file_limit" (backend-settings backend)))))
    (if limit
        (unless (minusp limit) (* 1024 limit))
        *query-temp-file-limit-bytes*)))

(defun backend-query-temp-quota (backend)
  "Share one quota across BACKEND's portals, refreshing its limit on reuse.
A scope without a backend gets a private quota."
  (let ((limit (effective-query-temp-file-limit backend)))
    (if backend
        (let ((quota (or (backend-temp-quota backend)
                         ;; Publish one shared quota even if two scopes initialize it.
                         (let ((new (make-query-temp-quota limit)))
                           (or (sb-ext:compare-and-swap (backend-temp-quota backend) nil new)
                               new)))))
          (setf (query-temp-quota-limit quota) limit)
          quota)
        (make-query-temp-quota limit))))

(defun refresh-backend-query-temp-quota (backend)
  "Apply a setting change to any live spill scopes of BACKEND."
  (let ((quota (and backend (backend-temp-quota backend))))
    (when quota
      (setf (query-temp-quota-limit quota) (effective-query-temp-file-limit backend)))))

(defstruct query-temp-stream-entry
  "Scope ownership of a temporary stream and, when required, its pathname."
  pathname stream delete-p)

(defstruct (query-temp-cleanup-domain
            (:constructor make-query-temp-cleanup-domain (lock identity)))
  "Authority for adopted owners. Hold LOCK and establish IDENTITY in the
current context before using them. The domain list tracks active and unresolved
cleanup owners; the pending registry tracks :pending and :cleaning owners.
When both locks are needed, take the domain lock before the pending lock."
  (lock nil :read-only t)
  (identity nil :read-only t)
  owners)

(defvar *query-temp-cleanup-domain* nil)

(defstruct query-temp-cleanup-owner
  "Retain a scope's streams, paths, quota and private directory through cleanup.

The creating thread remains recorded as provenance. Unadopted owners are
retried by that thread; adopted owners are retried under their domain's
authority. Unresolved files retain their quota charges until deletion."
  thread domain domain-link unused-private-p quota entries directory temporary-directory link state failure-path failure)

(defvar *query-temp-cleanup-owner* nil)

(defvar *query-temp-pending-cleanups* nil)

(defvar *query-temp-pending-cleanup-lock*
  (sb-thread:make-mutex :name "pg pending query temp cleanup"))

(defun make-query-temp-scope-owner (quota)
  "Create the scope owner and its pending-list link before running the body."
  (let* ((owner (make-query-temp-cleanup-owner
                 :thread sb-thread:*current-thread* :quota quota :state :active))
         (link (list owner)))
    (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
      (let ((private (query-temp-quota-private-owner quota)))
        (when private
          (when (query-temp-cleanup-owner-domain private)
            (error "domain temporary quota cannot be shared by another owner"))
          (setf (query-temp-cleanup-owner-unused-private-p private) nil
                (query-temp-quota-private-owner quota) nil)))
      (setf (query-temp-cleanup-owner-link owner) link))
    owner))

(defun check-query-temp-cleanup-domain (domain identity)
  (unless (and (query-temp-cleanup-domain-p domain)
               (eq identity (query-temp-cleanup-domain-identity domain))
               (sb-thread:holding-mutex-p (query-temp-cleanup-domain-lock domain)))
    (error "temporary cleanup domain identity or lock is invalid"))
  domain)

(defun call-with-query-temp-cleanup-domain (domain identity function)
  "Establish DOMAIN in this context after checking IDENTITY and its held lock."
  (check-query-temp-cleanup-domain domain identity)
  (let ((*query-temp-cleanup-domain* domain))
    (funcall function)))

(defun check-query-temp-owner-domain (owner)
  (when owner
    (let ((domain (query-temp-cleanup-owner-domain owner)))
      (when domain
        (unless (and (eq domain *query-temp-cleanup-domain*)
                     (sb-thread:holding-mutex-p (query-temp-cleanup-domain-lock domain))
                     (or (eq :resolved (query-temp-cleanup-owner-state owner))
                         (member owner (query-temp-cleanup-domain-owners domain) :test #'eq)))
          (error "temporary scope requires its cleanup domain authority")))))
  (values))

(defun enter-query-temp-owner (owner)
  ;; Only the creator can adopt an unused private owner. An ordinary
  ;; owner on that thread can never acquire a domain after its first use.
  (when (and owner
             (or (not (eq sb-thread:*current-thread* (query-temp-cleanup-owner-thread owner)))
                 (query-temp-cleanup-owner-unused-private-p owner)
                 (query-temp-cleanup-owner-domain owner)))
    (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
      (check-query-temp-owner-domain owner)
      (setf (query-temp-cleanup-owner-unused-private-p owner) nil)))
  (values))

(defun make-private-query-temp-scope-owner (limit)
  "Create a fresh owner and quota that can be adopted before first use."
  (let* ((quota (make-query-temp-quota limit))
         (owner (make-query-temp-scope-owner quota)))
    (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
      (setf (query-temp-quota-private-owner quota) owner
            (query-temp-cleanup-owner-unused-private-p owner) t
            (query-temp-cleanup-owner-temporary-directory owner) *query-temp-directory*))
    owner))

(defun adopt-query-temp-owner-by-domain (owner domain)
  "Adopt an unused private owner created by this thread under DOMAIN authority.
Adoption must precede entering the owner or acquiring files. Its quota stays
private, and its creating thread remains recorded."
  (unless (and (eq domain *query-temp-cleanup-domain*)
               (query-temp-cleanup-domain-p domain)
               (sb-thread:holding-mutex-p (query-temp-cleanup-domain-lock domain)))
    (error "temporary cleanup adoption requires domain authority"))
  (let ((link (list owner)))
    (sb-sys:without-interrupts
      (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
        (unless (and (query-temp-cleanup-owner-p owner)
                     (eq (query-temp-cleanup-owner-thread owner) sb-thread:*current-thread*)
                     (not (eq owner *query-temp-cleanup-owner*))
                     (eq :active (query-temp-cleanup-owner-state owner))
                     (query-temp-cleanup-owner-unused-private-p owner)
                     (eq owner (query-temp-quota-private-owner (query-temp-cleanup-owner-quota owner)))
                     (null (query-temp-cleanup-owner-domain owner))
                     (null (query-temp-cleanup-owner-entries owner))
                     (null (query-temp-cleanup-owner-directory owner)))
          (error "temporary cleanup adoption needs an unused private owner"))
        (setf (query-temp-cleanup-owner-domain owner) domain
              (query-temp-cleanup-owner-domain-link owner) link
              (query-temp-cleanup-owner-unused-private-p owner) nil
              (cdr link) (query-temp-cleanup-domain-owners domain)
              (query-temp-cleanup-domain-owners domain) link))))
  owner)

(defun query-temp-cleanup-domain-empty-p (domain)
  (assert (sb-thread:holding-mutex-p (query-temp-cleanup-domain-lock domain)))
  (null (query-temp-cleanup-domain-owners domain)))

(defun query-temp-cleanup-domain-resource-counts (domain &optional cost)
  "Count DOMAIN's retained resources under its lock, including pending cleanup.
Add the counts to COST when supplied. Count each pathname once and retain
quota charges until cleanup discharges them. Fileless owners need no path set."
  (assert (sb-thread:holding-mutex-p (query-temp-cleanup-domain-lock domain)))
  (let ((owners 0) (entries 0) (streams 0) (directories 0) (bytes 0)
                   (paths nil))
    (flet ((record-path (path)
             (unless paths (setf paths (make-hash-table :test #'equal)))
             (setf (gethash path paths) t)))
      (dolist (owner (query-temp-cleanup-domain-owners domain))
        (incf owners)
        (when (query-temp-cleanup-owner-directory owner) (incf directories))
        (let ((quota (query-temp-cleanup-owner-quota owner)))
          (incf bytes (query-temp-quota-used-bytes quota))
          (when (query-temp-quota-file-size-map quota)
            (maphash (lambda (path size) (declare (ignore size)) (record-path path))
                     (query-temp-quota-file-size-map quota))))
        (dolist (entry (query-temp-cleanup-owner-entries owner))
          (incf entries)
          (when (query-temp-entry-open-p entry) (incf streams))
          (when (query-temp-stream-entry-delete-p entry)
            (record-path (query-temp-stream-entry-pathname entry))))))
    (incf (getf cost :cleanup-owners 0) owners)
    (incf (getf cost :cleanup-entries 0) entries)
    (incf (getf cost :open-streams 0) streams)
    (incf (getf cost :private-directories 0) directories)
    (incf (getf cost :temporary-bytes 0) bytes)
    (incf (getf cost :temporary-paths 0) (if paths (hash-table-count paths) 0))
    cost))

(defun query-temp-owner-retry-authorized-p (owner domain)
  (if domain
      (eq domain (query-temp-cleanup-owner-domain owner))
      (and (null (query-temp-cleanup-owner-domain owner))
           (eq (query-temp-cleanup-owner-thread owner) sb-thread:*current-thread*))))

(defun claim-query-temp-owner-cleanup (owner &key finish-p)
  "Claim a retry, or finish the active scope when FINISH-P is true.
A cleaning or resolved owner cannot be claimed again."
  (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
    (check-query-temp-owner-domain owner)
    (case (query-temp-cleanup-owner-state owner)
      (:active
       (when finish-p
         (when (member owner *query-temp-pending-cleanups* :test #'eq)
           (error "active temporary owner is already pending cleanup"))
         (setf (query-temp-cleanup-owner-unused-private-p owner) nil)
         ;; A fileless scope has nothing to publish or retry. Adopted
         ;; owners still need removal from their domain's owner list.
         (unless (or (query-temp-cleanup-owner-domain owner)
                     (query-temp-cleanup-owner-entries owner)
                     (query-temp-cleanup-owner-directory owner)
                     *query-temp-scope-directory*
                     (query-temp-cleanup-owner-failure owner))
           (setf (query-temp-cleanup-owner-state owner) :resolved)
           (return-from claim-query-temp-owner-cleanup nil))
         (setf (query-temp-cleanup-owner-state owner) :cleaning
               (cdr (query-temp-cleanup-owner-link owner)) *query-temp-pending-cleanups*
               *query-temp-pending-cleanups* (query-temp-cleanup-owner-link owner))
         t))
      (:pending
       (when (query-temp-owner-retry-authorized-p owner (query-temp-cleanup-owner-domain owner))
         (setf (query-temp-cleanup-owner-state owner) :cleaning)
         t)))))

(defun retry-query-temp-owner-cleanup (owner)
  (sb-sys:without-interrupts
    (sb-sys:with-deadline (:seconds nil :override t)
      (when (claim-query-temp-owner-cleanup owner)
        (run-query-temp-owner-cleanup owner))))
  (values))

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
      (let ((*query-temp-cleanup-owner* owner)
            (*query-temp-quota* (query-temp-cleanup-owner-quota owner))
            (*query-temp-scope-directory* (query-temp-cleanup-owner-directory owner))
            (*query-temp-directory* (query-temp-cleanup-owner-temporary-directory owner))
            (*query-temp-file-scope-active-p* t)
            (*query-temp-files* nil))
        (unwind-protect
             (progn
               (when retry-pending-p
                 (retry-pending-query-temp-cleanup (query-temp-cleanup-owner-domain owner)))
               (funcall function))
          (unless (eq (query-temp-cleanup-owner-state owner) :resolved)
            (setf (query-temp-cleanup-owner-directory owner) *query-temp-scope-directory*))))))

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

(defun create-query-temp-scope-directory (directory)
  "Create a private directory exclusively; do not adopt an existing name."
  (sb-posix:mkdir (namestring directory) #o700)
  directory)

(defun query-temp-scope-directory ()
  "Return the configured directory or create and publish a private scope directory."
  (enter-query-temp-owner *query-temp-cleanup-owner*)
  (or *query-temp-scope-directory*
      (if *query-temp-directory*
          ;; The configured directory can be bound inside the scope.
          ;; Publish its borrowed status before exposing the pathname.
          (let ((path (uiop:ensure-directory-pathname (pathname *query-temp-directory*))))
            (setf (query-temp-cleanup-owner-temporary-directory *query-temp-cleanup-owner*) path
                  *query-temp-scope-directory* path))
          (let* ((instance (or *query-temp-instance-directory* (initialize-query-temp-storage)))
                 (scope (merge-pathnames
                         (format nil "session-~d-query-~d/"
                                 *query-temp-session-id* (next-query-temp-sequence))
                         instance)))
            (query-temp-private-directory instance)
            (sb-sys:without-interrupts
              (create-query-temp-scope-directory scope)
              (setf (query-temp-cleanup-owner-temporary-directory *query-temp-cleanup-owner*) nil
                    *query-temp-scope-directory* scope
                    (query-temp-cleanup-owner-directory *query-temp-cleanup-owner*) scope))))))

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

(defun query-temp-stream-open-p (stream)
  "Treat an unknown stream state as open for cleanup."
  (handler-case (open-stream-p stream)
    (serious-condition () t)))

(defun query-temp-entry-open-p (entry)
  "Return whether ENTRY still has a stream that may be open."
  (let ((stream (query-temp-stream-entry-stream entry)))
    (and stream (query-temp-stream-open-p stream))))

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
  "Delete PATHNAME only after its streams close, then release its quota charge.

A failed deletion retains ownership unless lstat confirms the file is absent."
  (sb-sys:without-interrupts
    (sb-sys:with-deadline (:seconds nil :override t)
      (when (and (close-query-temp-file-streams pathname)
                 (or (call-with-query-temp-cleanup
                      pathname (lambda () (unless (query-temp-file-absent-p pathname)
                                            (unlink-query-temp-file pathname))))
                     (call-with-query-temp-cleanup
                      pathname (lambda () (query-temp-file-absent-p pathname)))))
        (setf *query-temp-files* (delete pathname *query-temp-files* :test #'equal))
        (forget-query-temp-file-space pathname)
        (when *query-temp-cleanup-owner*
          (dolist (entry (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))
            (when (equal pathname (query-temp-stream-entry-pathname entry))
              (setf (query-temp-stream-entry-delete-p entry) nil)))))))
  (prune-query-temp-stream-entries)
  (values))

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

(defun run-query-temp-owner-cleanup (owner)
  "Clean OWNER while it remains reachable in the pending list.

The pending lock protects list and state changes, not file I/O. For an
adopted owner the domain lock remains held during I/O. An unresolved owner
returns to pending; a resolved owner leaves both lists."
  (sb-thread:with-mutex (*query-temp-pending-cleanup-lock*)
    (check-query-temp-owner-domain owner)
    (assert (eq :cleaning (query-temp-cleanup-owner-state owner))))
  (let ((*query-temp-cleanup-owner* owner)
        (*query-temp-quota* (query-temp-cleanup-owner-quota owner))
        (*query-temp-scope-directory* (query-temp-cleanup-owner-directory owner))
        (*query-temp-directory* (query-temp-cleanup-owner-temporary-directory owner))
        (*query-temp-files* nil))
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
  (let* ((*query-temp-files* nil)
         (*query-temp-file-scope-active-p* t)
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

(defun query-temp-file-pathname ()
  (ensure-query-temp-acquisition-ready)
  (let* ((sequence (next-query-temp-sequence))
         (directory (query-temp-scope-directory))
         (name (format nil "pg-query-~36r-~36r-~36r.tmp"
                       (get-universal-time) (sb-posix:getpid) sequence)))
    (merge-pathnames name directory)))

(defun register-query-temp-file (pathname)
  (unless *query-temp-file-scope-active-p*
    (error "Query spill files must be created inside WITH-QUERY-TEMP-FILES"))
  (push pathname *query-temp-files*)
  (when *query-temp-quota*
    (setf (gethash pathname (query-temp-quota-file-sizes *query-temp-quota*)) 0))
  pathname)

(defun register-query-temp-stream-path (stream pathname)
  "Record the stream's path for quota accounting and lookup.

The scope entry, not this mapping alone, owns the stream."
  (setf (gethash stream (query-temp-quota-stream-paths *query-temp-quota*)) pathname))

(defun open-and-register-query-temp-file (pathname opener &key creates-p)
  "Reserve ownership before calling OPENER and publish its stream before registration.
CREATES-P transfers ownership of the new pathname as well as the stream.
OPENER owns partial acquisition until it returns a stream."
  (declare (dynamic-extent opener))
  (ensure-query-temp-acquisition-ready)
  ;; Allocate tracking tables before OPENER can create a file or return a stream.
  (when *query-temp-quota*
    (query-temp-quota-file-sizes *query-temp-quota*)
    (query-temp-quota-stream-paths *query-temp-quota*))
  (let ((entry (make-query-temp-stream-entry :pathname pathname))
        (registered-p nil))
    (push entry (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))
    (sb-sys:without-interrupts
      (unwind-protect
           (let ((stream (funcall opener pathname)))
             (when stream
               (setf (query-temp-stream-entry-stream entry) stream
                     (query-temp-stream-entry-delete-p entry) creates-p)
               (when creates-p (register-query-temp-file pathname))
               (register-query-temp-stream-path stream pathname)
               (setf registered-p t))
             stream)
        (unless registered-p
          (abort-query-temp-stream (query-temp-stream-entry-stream entry) pathname)
          (prune-query-temp-stream-entries))))))

(defun open-unique-query-temp-file (opener)
  (unless *query-temp-file-scope-active-p*
    (error "Query spill files must be created inside WITH-QUERY-TEMP-FILES"))
  (loop repeat 100
        for pathname = (query-temp-file-pathname)
        for stream = (open-and-register-query-temp-file pathname opener :creates-p t)
        when stream
          do (return-from open-unique-query-temp-file (values pathname stream)))
  (error "Could not create a unique query spill file"))

(defun open-query-temp-output (&optional bivalent-p hash-spill-p)
  (open-unique-query-temp-file
   (lambda (path)
     (if hash-spill-p
         (open-hash-spill-stream path :output)
         (open path :direction :output :if-exists nil
                    :if-does-not-exist :create :external-format :utf-8
                    :element-type (if bivalent-p :default 'character))))))

(defun open-query-temp-io (&optional hash-spill-p)
  (open-unique-query-temp-file
   (lambda (path)
     (if hash-spill-p
         (open-hash-spill-stream path :io)
         (open path :direction :io :element-type '(unsigned-byte 8)
                    :if-exists nil :if-does-not-exist :create)))))

(defun open-query-temp-input (pathname &optional bivalent-p hash-spill-p)
  (open-and-register-query-temp-file
   pathname
   (lambda (path)
     (if hash-spill-p
         (open-hash-spill-stream path :input)
         (open path :direction :input :external-format :utf-8
                    :element-type (if bivalent-p :default 'character))))))

(defun query-temp-path-for-stream (stream)
  "Looking up an unrelated stream must not allocate a quota table."
  (let ((paths (and *query-temp-quota* (query-temp-quota-stream-path-map *query-temp-quota*))))
    (when paths (gethash stream paths))))

(defun query-temp-owned-stream-pathname (stream)
  "Find STREAM's path in explicit ownership or the quota lookup."
  (or (when *query-temp-cleanup-owner*
        (let ((entry (find stream (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*)
                           :key #'query-temp-stream-entry-stream :test #'eq)))
          (when entry (query-temp-stream-entry-pathname entry))))
      (query-temp-path-for-stream stream)))

(defun finish-query-temp-stream (stream normal-p)
  "Close normally on success, or make guarded abort cleanup on abnormal exit.

Normal close errors propagate; a still-open stream remains owned."
  (check-query-temp-owner-domain *query-temp-cleanup-owner*)
  (when stream
    (if normal-p
        (unwind-protect (close stream) (discharge-query-temp-stream stream))
        (abort-query-temp-stream stream (query-temp-owned-stream-pathname stream))))
  (values))

(defun call-with-query-temp-stream-cleanup (function closer)
  "Call FUNCTION with cleanup installed and tell CLOSER whether it returned normally."
  (let ((normal-p nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (multiple-value-prog1 (sb-sys:with-local-interrupts (funcall function))
             (setf normal-p t))
        (funcall closer normal-p)))))

(defmacro with-query-temp-input ((stream pathname &optional bivalent-p hash-spill-p) &body body)
  "Open an owned input stream for BODY and attempt closure on every exit.

The scope retains ownership if closure cannot be confirmed."
  (let ((normal (gensym "NORMAL-")))
    `(let ((,stream nil))
       (call-with-query-temp-stream-cleanup
        (lambda ()
          (sb-sys:without-interrupts
            (setf ,stream (open-query-temp-input ,pathname ,bivalent-p ,hash-spill-p)))
          ,@body)
        (lambda (,normal) (finish-query-temp-stream ,stream ,normal))))))

(defmacro with-query-temp-output ((pathname stream &optional bivalent-p on-open) &body body)
  "Own an output stream before opening it; the surrounding file scope owns PATHNAME.

ON-OPEN records the pathname for narrower cleanup before interrupts resume.
Normal close errors propagate; abnormal cleanup preserves the original exit."
  (let ((normal (gensym "NORMAL-")))
    `(let ((,pathname nil) (,stream nil))
       (declare (ignorable ,pathname))
       (call-with-query-temp-stream-cleanup
        (lambda ()
          (sb-sys:without-interrupts
            (multiple-value-setq (,pathname ,stream)
              (open-query-temp-output ,@(when bivalent-p (list bivalent-p))))
            ,@(when on-open `((funcall ,on-open ,pathname))))
          ,@body)
        (lambda (,normal) (finish-query-temp-stream ,stream ,normal))))))

(defun query-temp-character-utf8-size (character)
  (let ((code (char-code character)))
    (cond
      ((<= code #x7f) 1)
      ((<= code #x7ff) 2)
      ((<= code #xffff) 3)
      (t 4))))

(defun query-temp-string-utf8-size (string start end)
  (loop for index from start below end
        sum (query-temp-character-utf8-size (char string index))))

(defun query-temp-check-space (pathname bytes)
  (when (and pathname *query-temp-quota*)
    (let* ((quota *query-temp-quota*)
           (limit (query-temp-quota-limit quota))
           (used (query-temp-quota-used-bytes quota)))
      (when (and limit (> (+ used bytes) limit))
        (ereport "53400"
                 "temporary file size exceeds temp_file_limit (~d bytes)"
                 limit))))
  (values))

(defun query-temp-account-space (pathname bytes &optional stream)
  (when (and pathname stream)
    (charge-statement-resource statement-resource-usage-spill-written-bytes bytes))
  (when (and pathname *query-temp-space-sample*)
    (let* ((sample *query-temp-space-sample*)
           (files (or (query-temp-space-sample-file-bytes sample)
                      (setf (query-temp-space-sample-file-bytes sample)
                            (make-hash-table :test #'equal)))))
      (incf (gethash pathname files 0) bytes)
      (setf (query-temp-space-sample-peak-bytes sample)
            (max (query-temp-space-sample-peak-bytes sample)
                 (incf (query-temp-space-sample-live-bytes sample) bytes)))))
  (when (and pathname *query-temp-quota*)
    (incf (query-temp-quota-used-bytes *query-temp-quota*) bytes)
    (incf (gethash pathname
                   (query-temp-quota-file-sizes *query-temp-quota*)
                   0)
          bytes)
    (query-temp-test-pause-after-write stream))
  (values))

(defun query-temp-test-pause-after-write (&optional stream)
  "Test hook used to SIGKILL the server after it has written a spill record."
  (unless *query-temp-test-pause-initialized-p*
    (setf *query-temp-test-ready-file*
          (sb-ext:posix-getenv "PG_QUERY_TEMP_TEST_READY_FILE")
          *query-temp-test-release-file*
          (sb-ext:posix-getenv "PG_QUERY_TEMP_TEST_RELEASE_FILE")
          *query-temp-test-pause-initialized-p* t))
  (when (and *query-temp-test-ready-file*
             *query-temp-test-release-file*
             (not *query-temp-test-pause-done-p*))
    (setf *query-temp-test-pause-done-p* t)
    (when stream
      (finish-output stream))
    (with-open-file (stream *query-temp-test-ready-file*
                            :direction :output
                            :if-exists :supersede
                            :if-does-not-exist :create)
      (write-line "spill-written" stream))
    (loop until (probe-file *query-temp-test-release-file*)
          do (sleep 0.01)))
  (values))

(defclass query-temp-limited-character-stream
    (sb-gray:fundamental-character-output-stream)
  ((stream :initarg :stream :reader query-temp-limited-underlying-stream)
   (pathname :initarg :pathname :reader query-temp-limited-pathname)))

(defmethod sb-gray:stream-write-char
    ((stream query-temp-limited-character-stream) character)
  (let* ((pathname (query-temp-limited-pathname stream))
         (bytes (query-temp-character-utf8-size character)))
    (query-temp-check-space pathname bytes)
    (write-char character (query-temp-limited-underlying-stream stream))
    (query-temp-account-space
     pathname bytes (query-temp-limited-underlying-stream stream)))
  character)

(defmethod sb-gray:stream-write-string
    ((stream query-temp-limited-character-stream) string
     &optional (start 0) end)
  (let* ((end (or end (length string)))
         (pathname (query-temp-limited-pathname stream))
         (bytes (query-temp-string-utf8-size string start end)))
    (query-temp-check-space pathname bytes)
    (write-string string (query-temp-limited-underlying-stream stream)
                  :start start :end end)
    (query-temp-account-space
     pathname bytes (query-temp-limited-underlying-stream stream)))
  string)
