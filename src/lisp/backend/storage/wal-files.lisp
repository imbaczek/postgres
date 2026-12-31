;;;; WAL paths, directory synchronization, segment lookup and archive restore.

(in-package #:pg)

(defun wal-directory ()
  (pgdata-resolve-path "pg_wal/" *pgdata*))

;; Private staging observation hook; OBSERVER may be NIL.  Otherwise it receives
;; (event operation name fd &optional destination).  Events are :created,
;; :opened-existing, :written, :before-unlink, :unlinked, :before-install and
;; :installed.  NAME identifies the path involved in the event; DESTINATION names
;; the installed path for install events.  :written reports synced bytes, which
;; may already have matched without a write.
;;
;; FD is borrowed and valid only during the callback.  It may be NIL after a
;; prefix stream closes; an observer needing the inode later must dup it at
;; :created.  File creation, file sync plus :written, and namespace changes are
;; paired with their events while interrupts are masked.
;; A callback may exit nonlocally; the caller's cleanup still owns its resources.
;; An event does not itself certify directory durability or grant source-file authority.
(defun wal-staging-observe (observer event operation name fd &optional destination)
  (when observer (funcall observer event operation name fd destination)))

(defun wal-parent-directory (directory)
  (let* ((path (pathname directory))
         (parts (pathname-directory path))
         (parent-parts (if (and parts
                                (not (eq (car (last parts)) :absolute)))
                           (butlast parts)
                           parts)))
    (if (equal parts parent-parts)
        path
        (make-pathname :directory parent-parts
                       :name nil :type nil :version nil
                       :defaults path))))

(defun wal-ensure-directory-durable (directory &optional borrowed-fd mode)
  "Create DIRECTORY's path and sync each parent entry.
MODE applies only to a newly created leaf. A borrowed FD instead names an
existing context directory whose binding is checked before syncing it."
  (when borrowed-fd
    (unless (and (typep borrowed-fd '(integer 0 2147483647))
                 (physical-image-context-p *physical-image-context*)
                 (member borrowed-fd
                         (cons (physical-image-context-root-fd *physical-image-context*)
                               (mapcar #'cdr (physical-image-context-children *physical-image-context*))))
                 (equal (pathname directory) (physical-image-fd-path borrowed-fd)))
      (error "existing WAL directory differs from its borrowed descriptor"))
    (physical-image-check-context *physical-image-context*)
    (physical-image-check-children *physical-image-context*)
    (physical-image-check-directory borrowed-fd)
    (sb-posix:fsync borrowed-fd)
    (return-from wal-ensure-directory-durable (pathname directory)))
  (let* ((path (pathname directory))
         (parent (wal-parent-directory path)))
    (unless (equal path parent)
      (wal-ensure-directory-durable parent)
      (if mode
          (handler-case
              (sb-posix:mkdir (namestring path) mode)
            (sb-posix:syscall-error (condition)
              (unless (= (sb-posix:syscall-errno condition) sb-posix:eexist)
                (error condition))))
          (ensure-directories-exist (merge-pathnames "wal-directory-dummy" path)))
      (fsync-directory parent))
    path))

(defun wal-segment-filename (segment timeline namespace)
  "Encode the C timeline/log/segment identity with the native .wal suffix."
  (unless (and (typep segment '(integer 0 1099511627775))
               (typep timeline '(integer 1 4294967295))
               (eq namespace :timeline))
    (error "invalid native WAL segment identity"))
  (let ((per-id (floor (ash 1 32) +wal-segment-size+)))
    (format nil "~8,'0X~8,'0X~8,'0X.wal"
            timeline (floor segment per-id) (mod segment per-id))))

(defun wal-parse-segment-name (name namespace)
  "Decode a canonical timeline-qualified WAL filename stem."
  (when (and (eq namespace :timeline) (stringp name) (= (length name) 24)
             (every (lambda (char) (find char "0123456789ABCDEF")) name))
    (let* ((timeline (parse-integer name :start 0 :end 8 :radix 16))
           (log (parse-integer name :start 8 :end 16 :radix 16))
           (low (parse-integer name :start 16 :end 24 :radix 16))
           (per-id (floor (ash 1 32) +wal-segment-size+)))
      (when (and (plusp timeline) (< low per-id))
        (values timeline (+ (* log per-id) low))))))

(defun wal-segment-path (segment &optional (timeline *wal-insert-timeline*)
                                   (namespace *wal-segment-namespace*))
  (merge-pathnames (wal-segment-filename segment timeline namespace) (wal-directory)))

(defun wal-shell-file-command (template filename path setting &key restart-file)
  "Expand the file, path, and literal-percent escapes in a WAL shell command.
The setting supplies shell quoting. Expand each replacement exactly once."
  (with-output-to-string (command)
    (loop for offset below (length template)
          for character = (char template offset)
          do (cond
               ((char/= character #\%) (write-char character command))
               ((= (incf offset) (length template))
                (error "incomplete ~a placeholder" setting))
               (t
                (case (char template offset)
                  (#\% (write-char #\% command))
                  (#\f (write-string filename command))
                  (#\p (write-string path command))
                  (#\r
                   (unless restart-file (error "unsupported ~a placeholder" setting))
                   (write-string restart-file command))
                  (otherwise (error "unsupported ~a placeholder" setting))))))))

(defun wal-run-cancellable-restore-shell (command directory check)
  (let ((process nil) (finished nil))
    (unwind-protect
         (progn
           (funcall check)
           (sb-sys:without-interrupts
             ;; With no inherited stdin, SBCL gives the shell its own process group.
             (setf process (sb-ext:run-program "/bin/sh" (list "-c" command)
                                               :directory directory :input nil :output nil
                                               :error nil :wait nil)))
           (loop while (sb-ext:process-alive-p process)
                 do (funcall check) (sleep 0.05))
           (sb-ext:process-wait process)
           (setf finished t)
           (+ (if (eq (sb-ext:process-status process) :signaled) 128 0)
              (sb-ext:process-exit-code process)))
      (when process
        (unless finished
          (sb-ext:process-kill process sb-posix:sigkill :process-group)
          (sb-ext:process-wait process))
        (sb-ext:process-close process)))))

(defun wal-run-restore-command (template name directory-fd &key directory check restart-file
                                                             (setting "restore_command"))
  "Run a restore command with an absolute output path through the held descriptor.
When CHECK signals cancellation, terminate and reap the owned shell."
  (let* ((output (format nil "/proc/~d/fd/~d/~a" (sb-posix:getpid) directory-fd name))
         (command (wal-shell-file-command template name output setting :restart-file restart-file)))
    (if check
        (wal-run-cancellable-restore-shell command directory check)
        (nth-value 2
                   (uiop:run-program (list "/bin/sh" "-c" command) :directory directory
                                                                   :output nil :error-output nil :ignore-error-status t)))))

(defvar *wal-offline-segment-fallback* nil)

(defun wal-read-segment-path (segment &optional (timeline *wal-insert-timeline*)
                                        (namespace *wal-segment-namespace*))
  ;; The offline fallback applies only when the local segment is absent.
  (let ((path (wal-segment-path segment timeline namespace)))
    (if (and *wal-offline-segment-fallback* (not *physical-image-context*)
             (handler-case (progn (sb-posix:lstat (namestring path)) nil)
               (sb-posix:syscall-error (condition)
                 (if (= (sb-posix:syscall-errno condition) sb-posix:enoent)
                     t
                     (error condition)))))
        (or (funcall *wal-offline-segment-fallback* path) path)
        path)))

(defun wal-control-path ()
  (pgdata-resolve-path "global/pg_wal_control" *pgdata*))

(defun wal-replication-slot-directory ()
  (merge-pathnames "pg_replslot/" *pgdata*))

(defun wal-replication-slot-path (name)
  (slot-state-path (wal-replication-slot-directory) name))

(defun wal-segment-and-offset (lsn)
  (floor lsn +wal-segment-size+))

(defun wal-segment-entry-names (&optional (directory (wal-directory)))
  "Return raw WAL entry names, including dangling links.

Follow a symlink at DIRECTORY itself. Enumeration errors are reported."
  (remove-if-not (lambda (name)
                   (and (> (length name) 4) (uiop:string-suffix-p name ".wal")))
                 (directory-entry-names directory :follow-symlinks t)))

(defun wal-discover-segments (&optional (timeline *wal-insert-timeline*)
                                (namespace *wal-segment-namespace*))
  "Select only the explicit timeline and grammar; never pick the newest branch."
  (sort (loop for name in (wal-segment-entry-names)
              append (multiple-value-bind (candidate segment)
                         (wal-parse-segment-name (subseq name 0 (- (length name) 4)) namespace)
                       (when (eql candidate timeline) (list segment))))
        #'<))

(declaim (inline prepare-wal-atomic-writer))

(defun prepare-wal-atomic-writer (path &optional mode)
  "Resolve staging names once. Each invocation still creates and syncs a fresh file."
  (when (equal (pathname-type path) "tmp")
    (error "WAL atomic write destination uses reserved temporary file type: ~a" path))
  (let ((temporary (make-pathname :type "tmp" :defaults path))
        (directory (make-pathname :name nil :type nil :defaults path)))
    (lambda (bytes) (atomic-replace-file path temporary directory bytes :mode mode))))

(defun wal-atomic-write-bytes (path bytes &key mode)
  "Durably replace PATH with BYTES. Reserve the tmp type for staging."
  (funcall (prepare-wal-atomic-writer path mode) bytes))

(defun wal-retired-segment-name-p (name)
  "Recognize an old primary WAL filename solely for startup refusal."
  (and (= 20 (length name))
       (string= name ".wal" :start1 16)
       (every (lambda (char) (find char "0123456789ABCDEF")) (subseq name 0 16))
       (<= (parse-integer name :end 16 :radix 16) 1099511627775)))

(defun wal-require-qualified-segment-names ()
  "Refuse legacy WAL names, including dangling directory entries."
  (when (some #'wal-retired-segment-name-p (wal-segment-entry-names))
    (error "startup requires timeline-qualified WAL. Initialize a fresh cluster.")))

(defun wal-sync-output-bytes (stream sync-names)
  "Make WAL bytes/names durable without advancing any control-file claim."
  (declare (ftype function call-with-backend-io-wait))
  (when stream
    (call-with-backend-io-wait :wal-write (lambda () (finish-output stream))))
  (when (or stream sync-names)
    (call-with-backend-io-wait
     :wal-sync
     (lambda ()
       (when stream (fsync-stream stream))
       (when sync-names (fsync-directory (wal-directory)))))))
