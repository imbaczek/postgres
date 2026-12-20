;;;; Local PGDATA ownership and PostgreSQL-compatible process discovery metadata.
(in-package #:pg)

(defvar *postmaster-data-lock* nil)

(defvar *postmaster-pid-stream* nil)

(defvar *postmaster-pid-directory* nil)

(defvar *postmaster-start-time* nil)

(defvar *postmaster-start-timestamp* nil
  "PostgreSQL epoch microseconds when this postmaster initializes its owned PGDATA.")

(defun postmaster-start-timestamp ()
  "Return the initialized PgStartTime analogue without sampling the query clock."
  (or *postmaster-start-timestamp*
      (ereport "55000" "postmaster startup timestamp is not initialized")))

(defvar *postmaster-pid-host* nil)

(defvar *postmaster-pid-port* nil)

(defvar *postmaster-pid-inode* nil)

(defun postmaster-data-path (name)
  (merge-pathnames name *postmaster-pid-directory*))

(defun postmaster-pid-text (status)
  (unless (member status '("starting" "ready   " "stopping" "standby ") :test #'equal)
    (error "invalid postmaster process status"))
  (let* ((directory (namestring *postmaster-pid-directory*))
         (canonical (if (> (length directory) 1) (string-right-trim "/" directory) directory)))
    (format nil "~d~%~a~%~d~%~d~%~%~a~%~%~a~%"
            (sb-posix:getpid) canonical *postmaster-start-time*
            *postmaster-pid-port* *postmaster-pid-host* status)))

(defun postmaster-parse-pid (line)
  ;; Parse a signed PID and return its absolute value, or NIL for zero or a
  ;; magnitude greater than 2147483647.  Malformed input signals an error;
  ;; the file reader handles that without swallowing interruptions.
  (let ((pid (parse-integer line)))
    (and (not (zerop pid)) (<= (abs pid) 2147483647) (abs pid))))

(defun postmaster-existing-pid ()
  "Read bounded regular PID metadata without following links or blocking on a FIFO."
  (let* ((path (postmaster-data-path "postmaster.pid"))
         (fd (port-open-file (namestring path)
                             (logior sb-posix:o-rdonly sb-posix:o-nonblock sb-posix:o-nofollow)))
         (stream nil))
    (unwind-protect
         (progn
           (unless (sb-posix:s-isreg (sb-posix:stat-mode (sb-posix:fstat fd)))
             (error "postmaster.pid is not a regular file"))
           (setf stream (sb-sys:make-fd-stream fd :input t :element-type 'character
                                                  :external-format :utf-8 :auto-close t))
           (unless (<= 1 (sb-posix:stat-size (sb-posix:fstat fd)) 16384) (error "invalid postmaster.pid length"))
           (let* ((line (read-line stream nil ""))
                  (pid (handler-case-noninterrupt (postmaster-parse-pid line) (condition nil))))
             (unless pid (error "invalid process ID in postmaster.pid"))
             pid))
      (if stream (close stream) (sb-posix:close fd)))))

(defun postmaster-pid-is-live-p (pid)
  "Follow C's ancestor exceptions; do not infer PID reuse from elapsed time."
  (let ((grandparent (ignore-errors (parse-integer (or (uiop:getenv "PG_GRANDPARENT_PID") "")))))
    (unless (member pid (list (sb-posix:getpid) (sb-posix:getppid) grandparent))
      (port-process-signalable-p pid))))

(defun postmaster-pid-owned-p ()
  "Compare the current PID path with the open file without resolving it twice.
The PID pathname must still name our inode even when the stream is live."
  (when *postmaster-pid-stream*
    (let ((named (handler-case (sb-posix:lstat (postmaster-data-path "postmaster.pid"))
                   (sb-posix:syscall-error (e)
                     (unless (member (sb-posix:syscall-errno e) (list sb-posix:enoent sb-posix:enotdir))
                       (error e))))))
      (when (and named (= (sb-posix:stat-ino named) *postmaster-pid-inode*))
        (let ((opened (sb-posix:fstat (sb-sys:fd-stream-fd *postmaster-pid-stream*))))
          (and (= (sb-posix:stat-ino opened) *postmaster-pid-inode*)
               (= (sb-posix:stat-dev named) (sb-posix:stat-dev opened))))))))

(defvar *postmaster-ownership-contexts*
  ;; Dynamically scoped ownership objects active on the current thread.
  nil)

(defstruct (postmaster-ownership (:constructor %make-postmaster-ownership))
  (directory nil :read-only t)
  (identity nil :read-only t)
  (lock nil :read-only t)
  (pid-stream nil :read-only t)
  (pid-inode nil :read-only t)
  (thread nil :read-only t) active-p)

(defun postmaster-ownership-device (owner)
  (port-data-directory-identity-device (postmaster-ownership-identity owner)))

(defun postmaster-ownership-inode (owner)
  (port-data-directory-identity-inode (postmaster-ownership-identity owner)))

(defmethod print-object ((owner postmaster-ownership) stream)
  (print-unreadable-object (owner stream :type t :identity t)))

(defun postmaster-check-ownership-identities (owner)
  (let ((directory (postmaster-ownership-directory owner))
        (lock (postmaster-ownership-lock owner))
        (pid-stream (postmaster-ownership-pid-stream owner)))
    (unless (and (eq lock *postmaster-data-lock*)
                 (eq pid-stream *postmaster-pid-stream*)
                 (equal directory *postmaster-pid-directory*)
                 (equal directory (uiop:ensure-directory-pathname (truename *pgdata*)))
                 (eql (postmaster-ownership-pid-inode owner) *postmaster-pid-inode*))
      (error "postmaster ownership lost its published context"))
    (port-check-data-directory-identity (postmaster-ownership-identity owner)
                                        directory lock pid-stream)
    (unless (and (postmaster-pid-owned-p) (eql (sb-posix:getpid) (postmaster-existing-pid)))
      (error "postmaster PID no longer identifies this process")))
  owner)

(defun postmaster-check-ownership (owner)
  ;; Only the exact object in the active dynamic scope on its creator thread
  ;; has authority.  Check identities on both sides of the passive flock proof;
  ;; the proof does not reacquire the lock.  An ordinary failed observation
  ;; revokes the object and reports the original condition.  Fatal, cancellation,
  ;; and latched WAL errors propagate unchanged.
  (unless (and (postmaster-ownership-p owner) (postmaster-ownership-active-p owner)
               (eq sb-thread:*current-thread* (postmaster-ownership-thread owner))
               (member owner *postmaster-ownership-contexts* :test #'eq))
    (error "postmaster ownership scope ended or changed thread"))
  (sb-sys:without-interrupts
    (let ((result (sb-sys:with-local-interrupts
                    (handler-case-noninterrupt
                     (progn
                       (postmaster-check-ownership-identities owner)
                       (physical-file-check-exclusive-flock (postmaster-ownership-lock owner) owner)
                       (postmaster-check-ownership-identities owner)
                       t)
                     (condition condition)))))
      (unless (eq t result)
        (setf (postmaster-ownership-active-p owner) nil)
        (error result))
      (unless (postmaster-ownership-active-p owner)
        (error "postmaster ownership was revoked during inspection"))))
  owner)

(defun call-with-postmaster-ownership (function)
  ;; Borrow the postmaster's published streams for this call.  Check ownership
  ;; before entering and again on normal return, then revoke it on every exit.
  ;; Cleanup does not close the streams or replace the reason for unwinding.
  (unless (and *postmaster-data-lock* (open-stream-p *postmaster-data-lock*)
               *postmaster-pid-stream* (open-stream-p *postmaster-pid-stream*)
               (postmaster-pid-owned-p))
    (error "postmaster ownership requires published lock and PID streams"))
  (let* ((directory (uiop:ensure-directory-pathname (truename *pgdata*)))
         (identity (port-capture-data-directory-identity directory *postmaster-data-lock*
                                                         *postmaster-pid-stream*))
         (owner (%make-postmaster-ownership
                 :directory directory :identity identity :lock *postmaster-data-lock*
                 :pid-stream *postmaster-pid-stream* :pid-inode *postmaster-pid-inode*
                 :thread sb-thread:*current-thread* :active-p t)))
    (let ((*postmaster-ownership-contexts* (cons owner *postmaster-ownership-contexts*)))
      (unwind-protect
           (progn
             (postmaster-check-ownership owner)
             (multiple-value-prog1 (funcall function owner)
               (postmaster-check-ownership owner)))
        (setf (postmaster-ownership-active-p owner) nil)))))

(defun postmaster-update-pid-status (status)
  "Update the owned inode in place; observers may see a partial metadata read."
  (unless (postmaster-pid-owned-p) (error "postmaster.pid ownership was lost"))
  (file-position *postmaster-pid-stream* 0)
  (write-string (postmaster-pid-text status) *postmaster-pid-stream*)
  (fsync-stream *postmaster-pid-stream*)
  status)

(defun postmaster-note-listener (listener)
  "Publish the actual bound TCP endpoint, then the ready status."
  (multiple-value-bind (address port) (sb-bsd-sockets:socket-name listener)
    (setf *postmaster-pid-host*
          (if (every #'zerop address) "*"
              (format nil "~{~d~^.~}" (coerce address 'list)))
          *postmaster-pid-port* port)
    (postmaster-update-pid-status "ready   ")))

(defun postmaster-remove-pid-file ()
  "Remove our PID file and sync its directory, then close and clear its stream.
Close and clear the PID stream even when removal or sync fails.  This function
leaves the separate data ownership lock to its owner."
  (when *postmaster-pid-stream*
    (let ((stream *postmaster-pid-stream*))
      (unwind-protect
           (when (postmaster-pid-owned-p)
             (delete-file (postmaster-data-path "postmaster.pid"))
             (fsync-directory *postmaster-pid-directory*))
        (unwind-protect
             (close stream)
          (when (eq stream *postmaster-pid-stream*)
            (setf *postmaster-pid-stream* nil))))))
  (values))

(defun postmaster-create-pid-file ()
  "The stable local flock excludes cooperating Lisp contenders during stale PID reclamation."
  (let ((path (postmaster-data-path "postmaster.pid")))
    (when (probe-file path)
      (let ((inode (sb-posix:stat-ino (sb-posix:stat path)))
            (pid (postmaster-existing-pid)))
        (when (postmaster-pid-is-live-p pid)
          (error "postmaster.pid already exists for live process ~d" pid))
        (unless (= inode (sb-posix:stat-ino (sb-posix:stat path)))
          (error "postmaster.pid changed during stale owner inspection"))
        (delete-file path)
        (fsync-directory *postmaster-pid-directory*)))
    (let ((fd (port-open-file (namestring path)
                              (logior sb-posix:o-rdwr sb-posix:o-creat sb-posix:o-excl) #o600)))
      (setf *postmaster-pid-stream*
            (sb-sys:make-fd-stream fd :input t :output t :element-type 'character
                                      :external-format :utf-8 :buffering :full :auto-close t)
            *postmaster-pid-inode* (sb-posix:stat-ino (sb-posix:fstat fd))))
    (pushnew 'postmaster-remove-pid-file sb-ext:*exit-hooks*)
    (postmaster-update-pid-status "starting")
    (fsync-directory *postmaster-pid-directory*)))

(defun postmaster-check-data-directory (&key existing-only)
  "Check PGDATA ownership and permissions, creating it only when allowed.
EXISTING-ONLY requires the directory to be present."
  (unless (probe-file *pgdata*)
    (when existing-only (error "offline recovery requires an existing data directory"))
    (ensure-directories-exist
     (merge-pathnames "parent" (uiop:pathname-parent-directory-pathname *pgdata*)))
    (handler-case
        (sb-posix:mkdir (namestring *pgdata*) #o700)
      (sb-posix:syscall-error (condition)
        (unless (= (sb-posix:syscall-errno condition) sb-posix:eexist)
          (error condition)))))
  (port-validate-data-directory *pgdata*)
  (truename *pgdata*))

(defun postmaster-open-data-lock (&key existing-only)
  (port-open-private-lock-file (postmaster-data-path ".pg_lisp.lock")
                               :existing-only existing-only))

(defun postmaster-own-data-directory (host port &key startup-before-pid startup-check startup-reconcile startup-observer existing-only)
  "Own PGDATA before any database storage initialization or recovery mutation.
EXISTING-ONLY requires an existing directory and private ownership lock.
Call read-only STARTUP-BEFORE-PID with the flock held before the startup
timestamp or PID metadata changes.  A failure leaves stale PID evidence intact.
Call STARTUP-CHECK synchronously with the local flock held and owned PID created,
before publishing *POSTMASTER-DATA-LOCK*. The check must be read-only.
Run STARTUP-RECONCILE after publishing ownership and before returning to startup,
where stage cleanup, authentication completion, storage, listeners, and workers follow.
If a callback fails or exits nonlocally, clear ownership and the timestamp,
remove the owned PID, and close the lock even if PID cleanup fails."
  ;; STARTUP-OBSERVER is read-only and receives the borrowed flocked stream
  ;; with :before-pid and :owned-pid before global lock publication.  It cannot
  ;; be combined with the legacy PID checks.  Each call must leave the stream open.
  (declare (ignore host))
  (when *postmaster-data-lock* (error "this process already owns a data directory"))
  (when (and startup-observer (or startup-before-pid startup-check))
    (error "startup observer cannot be combined with legacy PID checks"))
  (postmaster-check-data-directory :existing-only existing-only)
  (let ((lock nil) (success nil))
    (unwind-protect
         (progn
           (setf *postmaster-pid-directory* (truename *pgdata*)
                 *postmaster-pid-host* "" *postmaster-pid-port* port
                 *postmaster-start-time* (port-current-process-start-time))
           (sb-sys:without-interrupts
             (setf lock (postmaster-open-data-lock :existing-only existing-only)))
           (port-acquire-data-directory-lock lock)
           (if startup-observer
               (progn
                 (funcall startup-observer lock :before-pid)
                 (unless (open-stream-p lock)
                   (error "startup observer closed the data-directory lock")))
               (when startup-before-pid (funcall startup-before-pid)))
           (setf *postmaster-start-timestamp* (postgres-current-timestamp))
           (postmaster-create-pid-file)
           (if startup-observer
               (progn
                 (funcall startup-observer lock :owned-pid)
                 (unless (open-stream-p lock)
                   (error "startup observer closed the data-directory lock")))
               (when startup-check (funcall startup-check)))
           (setf *postmaster-data-lock* lock)
           (when startup-reconcile (funcall startup-reconcile))
           (setf success t)
           *postmaster-pid-directory*)
      (unless success
        (when (eq *postmaster-data-lock* lock)
          (setf *postmaster-data-lock* nil))
        (setf *postmaster-start-timestamp* nil)
        (unwind-protect
             (when *postmaster-pid-stream* (postmaster-remove-pid-file))
          (when lock (close lock)))))))
