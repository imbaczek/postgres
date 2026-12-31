;;;; Session directories and ownership checks for abandoned executor files.

(in-package #:pg)

;; *QUERY-TEMP-DIRECTORY* is a test override that names the exact directory for
;; spill files. Normal operation uses PGDATA/pgsql_tmp/<pid>-<start>-<pidns>/.
(defvar *query-temp-directory* nil)
(defvar *query-temp-root-directory* nil)
(defvar *query-temp-instance-directory* nil)
(defvar *query-temp-session-id* 0)
(defvar *query-temp-scope-directory* nil)

(defvar *query-temp-file-sequence* 0)
(defvar *query-temp-session-sequence* 0)
(defvar *query-temp-file-lock*
  (sb-thread:make-mutex :name "pg query temporary file names"))

(defstruct query-temp-namespace-report
  pathname
  owner-state
  (file-count 0)
  (size-bytes 0)
  oldest-file-age-seconds
  (scan-complete-p t))

(defun query-temp-close-fd (fd)
  (sb-posix:close fd))

(defmacro with-query-temp-fd ((fd open-form) &body body)
  "Bind FD to OPEN-FORM and close it on every exit when non-nil."
  `(let ((,fd nil))
     ;; Keep acquisition and cleanup masked so an interrupt cannot arrive after
     ;; OPEN-FORM returns but before its descriptor is bound. The body can
     ;; receive normal asynchronous interrupts once FD is bound.
     (sb-sys:without-interrupts
       (unwind-protect
            (progn
              (setf ,fd ,open-form)
              (sb-sys:with-local-interrupts
                (progn ,@body)))
         (when ,fd
           (query-temp-close-fd ,fd))))))

(defun next-query-temp-sequence ()
  (sb-thread:with-mutex (*query-temp-file-lock*)
    (incf *query-temp-file-sequence*)))

(defun next-query-temp-session-id ()
  "Allocate a unique spill namespace identifier for a client session."
  (sb-thread:with-mutex (*query-temp-file-lock*)
    (incf *query-temp-session-sequence*)))

(defun query-temp-directory-name (directory)
  (car (last (pathname-directory
              (uiop:ensure-directory-pathname directory)))))

(defun query-temp-private-directory (directory)
  (let ((directory (uiop:ensure-directory-pathname directory)))
    (ensure-directories-exist (merge-pathnames "placeholder" directory))
    (sb-posix:chmod (namestring directory) #o700)
    directory))

(defun query-temp-owner-identity (name)
  (let ((prefix-length (length "pgsql_tmp-")))
    (when (and (>= (length name) prefix-length)
               (string= "pgsql_tmp-" name :end2 prefix-length))
      (let* ((separator (position #\- name :start prefix-length))
             (namespace-separator
               (and separator (position #\- name :start (1+ separator))))
             (pid (ignore-errors
                   (parse-integer name :start prefix-length :end separator)))
             (start-token (and separator namespace-separator
                               (subseq name (1+ separator)
                                       namespace-separator)))
             (pid-namespace-token (and namespace-separator
                                       (subseq name
                                               (1+ namespace-separator)))))
        (values pid start-token pid-namespace-token)))))

(defun query-temp-process-start-token (pid)
  (port-process-start-token pid))

(defun query-temp-pid-namespace-token ()
  (port-current-pid-namespace-token))

(defun query-temp-valid-pid-p (pid)
  (and (integerp pid) (<= 1 pid #x7fffffff)))

(defun query-temp-process-state (pid)
  (unless (query-temp-valid-pid-p pid)
    (return-from query-temp-process-state :unknown))
  (handler-case
      (progn
        (sb-posix:kill pid 0)
        :live)
    (sb-posix:syscall-error (condition)
      (let ((errno (sb-posix:syscall-errno condition)))
        (cond ((= errno sb-posix:esrch) :dead)
              ((= errno sb-posix:eperm) :live)
              (t :unknown))))
    (error () :unknown)))

(defun query-temp-owner-state (pid start-token pid-namespace-token)
  "Classify an owner without treating missing process visibility as death."
  (let ((current-namespace-token (query-temp-pid-namespace-token))
        (expected-namespace-token
          (and pid-namespace-token
               (ignore-errors (parse-integer pid-namespace-token))))
        (expected-start-token
          (and start-token (ignore-errors (parse-integer start-token)))))
    (cond
      ;; PID-only, malformed, and cross-namespace entries cannot be associated
      ;; with a visible process safely. Preserve them until ownership is clear.
      ((or (null current-namespace-token)
           (null expected-namespace-token)
           (/= expected-namespace-token current-namespace-token)
           (not (query-temp-valid-pid-p pid))
           (null expected-start-token))
       :unknown)
      (t
       (case (query-temp-process-state pid)
         (:dead :dead)
         (:unknown :unknown)
         (:live
          (let ((actual-start-token (query-temp-process-start-token pid)))
            (cond ((null actual-start-token) :unknown)
                  ((= actual-start-token expected-start-token) :live)
                  (t :reused)))))))))

(defun query-temp-owner-state-for-directory-name (name)
  (if (and name
           (>= (length name) (length "pgsql_tmp-"))
           (string= "pgsql_tmp-" name :end2 (length "pgsql_tmp-")))
      (multiple-value-bind (pid start-token pid-namespace-token)
          (query-temp-owner-identity name)
        (if pid
            (query-temp-owner-state pid start-token pid-namespace-token)
            :unknown))
      :not-query-temp))

(defun query-temp-directory-owner-state (directory)
  "Classify a spill namespace name, preserving unparseable ownership as unknown."
  (query-temp-owner-state-for-directory-name
   (if (stringp directory)
       directory
       (query-temp-directory-name directory))))

(defun query-temp-lstat (pathname)
  "Lstat PATHNAME without following a trailing-directory symlink."
  (let* ((name (if (stringp pathname) pathname (namestring pathname)))
         (trimmed (string-right-trim "/" name)))
    (ignore-errors
     (sb-posix:lstat (if (plusp (length trimmed)) trimmed "/")))))

(defun query-temp-open-directory (pathname)
  "Open PATHNAME as a pinned directory, refusing a symlink at its final part."
  (let* ((name (string-right-trim "/" (namestring pathname)))
         (flags (logior sb-posix:o-rdonly sb-posix:o-directory
                        sb-posix:o-nofollow)))
    (ignore-errors
     (port-open-file (if (plusp (length name)) name "/") flags 0 :inherit))))

(defun query-temp-fd-path (fd)
  (format nil "/proc/self/fd/~d" fd))

(defun query-temp-fd-child-path (fd name)
  (format nil "/proc/self/fd/~d/~a" fd name))

(defun query-temp-open-child-directory (fd name)
  "Open NAME below pinned directory FD without following a symlink."
  (ignore-errors
   (port-open-file (query-temp-fd-child-path fd name)
                   (logior sb-posix:o-rdonly sb-posix:o-directory sb-posix:o-nofollow)
                   0 :inherit)))

(defun query-temp-open-child-file (fd name)
  "Open a regular-file candidate below pinned directory FD without blocking."
  (ignore-errors
   (port-open-file (query-temp-fd-child-path fd name)
                   (logior sb-posix:o-rdonly sb-posix:o-nofollow sb-posix:o-nonblock)
                   0 :inherit)))

(defun query-temp-directory-entry-names (fd)
  "List immediate names from pinned directory FD; report unreadable handles."
  (handler-case
      (let ((directory (sb-posix:opendir (query-temp-fd-path fd)))
            (names nil))
        (unwind-protect
             (progn
               (loop for entry = (sb-posix:readdir directory)
                     for entry-sap = (sb-alien:alien-sap entry)
                     until (zerop (sb-sys:sap-int entry-sap))
                     for name = (sb-posix:dirent-name entry)
                     unless (member name '("." "..") :test #'string=)
                       do (push name names))
               (values (nreverse names) t))
          (sb-posix:closedir directory)))
    (error ()
      (values nil nil))))

(defun query-temp-directory-content-stats (directory-fd now)
  "Count regular files below pinned DIRECTORY-FD without following symlinks."
  (let ((file-count 0)
        (size-bytes 0)
        (oldest-mtime nil)
        (complete-p t))
    (labels ((visit (fd)
               (multiple-value-bind (names opened-p)
                   (query-temp-directory-entry-names fd)
                 (unless opened-p
                   (setf complete-p nil))
                 (dolist (name names)
                   (let* ((stat (query-temp-lstat
                                 (query-temp-fd-child-path fd name)))
                          (mode (and stat (sb-posix:stat-mode stat))))
                     (cond
                       ((null stat)
                        (setf complete-p nil))
                       ((sb-posix:s-islnk mode))
                       ((sb-posix:s-isdir mode)
                        (with-query-temp-fd
                            (child-fd (query-temp-open-child-directory fd name))
                          (if child-fd
                              (if (sb-posix:s-isdir
                                   (sb-posix:stat-mode
                                    (sb-posix:fstat child-fd)))
                                  (visit child-fd)
                                  (setf complete-p nil))
                              (setf complete-p nil))))
                       ((sb-posix:s-isreg mode)
                        (with-query-temp-fd
                            (file-fd (query-temp-open-child-file fd name))
                          (if file-fd
                              (let ((file-stat (sb-posix:fstat file-fd)))
                                (if (sb-posix:s-isreg
                                     (sb-posix:stat-mode file-stat))
                                    (progn
                                      (incf file-count)
                                      (incf size-bytes
                                            (sb-posix:stat-size file-stat))
                                      (setf oldest-mtime
                                            (if oldest-mtime
                                                (min oldest-mtime
                                                     (sb-posix:stat-mtime
                                                      file-stat))
                                                (sb-posix:stat-mtime
                                                 file-stat))))
                                    (setf complete-p nil)))
                              (setf complete-p nil))))))))))
      (visit directory-fd))
    (values file-count size-bytes
            (and oldest-mtime (max 0 (- now oldest-mtime)))
            complete-p)))

(defun query-temp-child-pathname (root name)
  (make-pathname
   :directory (append (pathname-directory
                       (uiop:ensure-directory-pathname root))
                      (list name))
   :name nil :type nil :version nil))

(defun collect-retained-query-temp-stats (root now owner-classifier)
  "Report preserved namespaces with a no-follow, descriptor-pinned file walk."
  (with-query-temp-fd (root-fd (query-temp-open-directory root))
    (unless root-fd
      (return-from collect-retained-query-temp-stats nil))
    (multiple-value-bind (names opened-p)
        (query-temp-directory-entry-names root-fd)
      (unless opened-p
        (return-from collect-retained-query-temp-stats nil))
      (sort
       (loop for name in names
             for owner-state = (funcall owner-classifier name)
             when (member owner-state '(:unknown :live))
               collect
               (with-query-temp-fd
                   (directory-fd
                    (query-temp-open-child-directory root-fd name))
                 (if directory-fd
                     (multiple-value-bind
                           (file-count size-bytes
                            oldest-file-age-seconds scan-complete-p)
                         (query-temp-directory-content-stats directory-fd now)
                       (make-query-temp-namespace-report
                        :pathname (query-temp-child-pathname root name)
                        :owner-state owner-state
                        :file-count file-count
                        :size-bytes size-bytes
                        :oldest-file-age-seconds oldest-file-age-seconds
                        :scan-complete-p scan-complete-p))
                     (make-query-temp-namespace-report
                      :pathname (query-temp-child-pathname root name)
                      :owner-state owner-state
                      :scan-complete-p nil))))
       #'string< :key (lambda (report)
                        (namestring
                         (query-temp-namespace-report-pathname report)))))))

(defun report-retained-query-temp-namespaces (root)
  "Write a startup diagnostic for preserved spill namespaces."
  (let* ((now (- (get-universal-time) 2208988800))
         (reports
           (collect-retained-query-temp-stats
            root now #'query-temp-directory-owner-state)))
    (dolist (report reports)
      (format *error-output*
              "pg-lisp: retaining query temp namespace ~a (owner=~(~a~), files=~d, bytes=~d, oldest-file-age=~a~a)~%"
              (query-temp-namespace-report-pathname report)
              (query-temp-namespace-report-owner-state report)
              (query-temp-namespace-report-file-count report)
              (query-temp-namespace-report-size-bytes report)
              (or (query-temp-namespace-report-oldest-file-age-seconds report)
                  "unknown")
              (if (query-temp-namespace-report-scan-complete-p report)
                  ""
                  ", scan=incomplete")))
    reports))

(defun remove-abandoned-query-temp-namespaces
    (root &optional (current-pid (sb-posix:getpid)))
  "Remove only server-owned namespaces below ROOT, preserving other entries."
  (when (probe-file root)
    (dolist (directory (uiop:subdirectories root))
      (let ((name (query-temp-directory-name directory)))
        (multiple-value-bind (owner-pid start-token pid-namespace-token)
            (if name
                (query-temp-owner-identity name)
                (values nil nil nil))
          (declare (ignore start-token))
          (let ((owner-state (query-temp-directory-owner-state directory))
                (same-current-namespace-p
                  (and owner-pid (= owner-pid current-pid)
                       pid-namespace-token
                       (ignore-errors
                        (= (parse-integer pid-namespace-token)
                           (query-temp-pid-namespace-token))))))
            ;; A current-PID namespace is stale at startup only when its PID
            ;; namespace also matches. Unknown ownership is preserved.
            (when (or same-current-namespace-p
                      (member owner-state '(:dead :reused)))
              (uiop:delete-directory-tree directory
                                          :validate t
                                          :if-does-not-exist :ignore)))))))
  (values))

(defun initialize-query-temp-storage (&optional (pgdata *pgdata*))
  "Prepare PGDATA's spill root and discard namespaces left by a prior server."
  (unless pgdata
    (error "Cannot initialize query spill storage without PGDATA"))
  (let* ((root (merge-pathnames "pgsql_tmp/"
                                (uiop:ensure-directory-pathname
                                 (pathname pgdata))))
         (pid (sb-posix:getpid))
         (start-token (query-temp-process-start-token pid))
         (pid-namespace-token (query-temp-pid-namespace-token))
         (instance nil))
    (unless (and start-token pid-namespace-token)
      (error "Cannot determine query spill owner identity for process ~d" pid))
    (setf instance
          (merge-pathnames
           (format nil "pgsql_tmp-~d-~d-~d/"
                   pid start-token pid-namespace-token)
           root))
    (query-temp-private-directory root)
    ;; PostgreSQL does this in postmaster startup, when no other server using
    ;; the data directory can be running. This server has one process and
    ;; thread-per-session backends, so each child namespace is session-local.
    (remove-abandoned-query-temp-namespaces root)
    (report-retained-query-temp-namespaces root)
    (setf *query-temp-root-directory* root
          *query-temp-instance-directory* instance)
    instance))
