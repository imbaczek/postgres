;;;; exec_spill.lisp -- bounded-memory executor spill files and row stores.

(in-package #:pg)

(defparameter *query-work-memory-bytes* (* 4 1024 1024)
  "Approximate memory budget shared by one executor spool or sort operation.")

(defun effective-query-work-memory-bytes ()
  "Return the current session workspace budget, in bytes."
  (let ((kilobytes (and *backend* (gethash "work_mem" (backend-settings *backend*)))))
    (if kilobytes (* 1024 kilobytes) *query-work-memory-bytes*)))

;; As in PostgreSQL's temp_file_limit, NIL means unlimited. The command line
;; can set a per-query cap; nested spill scopes share one quota.
(defparameter *query-temp-file-limit-bytes* nil
  "Maximum live temporary-file bytes per backend, or NIL for no limit.")

;; *QUERY-TEMP-DIRECTORY* is a test override that names the exact directory for
;; spill files. Normal operation uses PGDATA/pgsql_tmp/<pid>-<start>-<pidns>/.
(defvar *query-temp-directory* nil)
(defvar *query-temp-root-directory* nil)
(defvar *query-temp-instance-directory* nil)
(defvar *query-temp-session-id* 0)
(defvar *query-temp-scope-directory* nil)
(defvar *query-temp-files* nil)
(defvar *query-temp-file-scope-active-p* nil)
(defvar *query-temp-file-sequence* 0)
(defvar *query-temp-session-sequence* 0)
(defvar *query-temp-file-lock*
  (sb-thread:make-mutex :name "pg query temporary file names"))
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
(defparameter +query-spill-eof+ (gensym "QUERY-SPILL-EOF-"))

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

(defmacro with-query-temp-files (&body body)
  "Own temporary streams and files at the outermost scope, including callbacks.

Preallocate fallback ownership before BODY.  On exit, publish the owner and
attempt bounded cleanup without replacing an error, FATAL or nonlocal exit."
  `(if *query-temp-file-scope-active-p*
       (progn ,@body)
       (let* ((*query-temp-files* nil)
              (*query-temp-file-scope-active-p* t)
              (*query-temp-scope-directory* nil)
              (*query-temp-quota* (or *query-temp-quota*
                                      (backend-query-temp-quota *backend*)))
              (*query-temp-cleanup-owner* (make-query-temp-scope-owner *query-temp-quota*)))
         (setf (query-temp-cleanup-owner-temporary-directory *query-temp-cleanup-owner*)
               *query-temp-directory*)
         (sb-sys:without-interrupts
           (unwind-protect
                (progn
                  (retry-pending-query-temp-cleanup)
                  (sb-sys:with-local-interrupts (progn ,@body)))
             (finish-query-temp-scope))))))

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

(defun open-query-temp-output (&optional bivalent-p hash-spill-p)
  (unless *query-temp-file-scope-active-p*
    (error "Query spill files must be created inside WITH-QUERY-TEMP-FILES"))
  (loop repeat 100
        for pathname = (query-temp-file-pathname)
        for stream = (open-and-register-query-temp-file
                      pathname
                      (lambda (path)
                        (if hash-spill-p
                            (open-hash-spill-stream path :output)
                            (open path :direction :output :if-exists nil
                                       :if-does-not-exist :create :external-format :utf-8
                                       :element-type (if bivalent-p :default 'character))))
                      :creates-p t)
        when stream
          do (return-from open-query-temp-output (values pathname stream)))
  (error "Could not create a unique query spill file"))

(defun open-query-temp-io (&optional hash-spill-p)
  (unless *query-temp-file-scope-active-p*
    (error "Query spill files must be created inside WITH-QUERY-TEMP-FILES"))
  (loop repeat 100
        for pathname = (query-temp-file-pathname)
        for stream = (open-and-register-query-temp-file
                      pathname
                      (lambda (path)
                        (if hash-spill-p
                            (open-hash-spill-stream path :io)
                            (open path :direction :io :element-type '(unsigned-byte 8)
                                       :if-exists nil :if-does-not-exist :create)))
                      :creates-p t)
        when stream
          do (return-from open-query-temp-io (values pathname stream)))
  (error "Could not create a unique query spill file"))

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

(defconstant +query-spill-cons-overhead+ 48)

(defconstant +query-spill-vector-overhead+ 64)

(defun query-spill-value-size (value &optional wire-text-slots)
  "Estimate retained row memory without building its printed representation."
  (cond
    ((integerp value)
     ;; Round the bit length up to a whole byte.
     (+ 16 (ash (+ (integer-length value) 7) -3)))
    ((typep value 'simple-base-string)
     ;; The heap and spill decoders retain ASCII in one byte per character.
     (+ 40 (length value)))
    ((stringp value)
     (+ 40 (* 4 (length value))))
    ((simple-vector-p value)
     (+ +query-spill-vector-overhead+
        (if wire-text-slots
            (loop for element across value
                  for slot across wire-text-slots
                  ;; Text octets use at most the decoded string's storage width.
                  sum (if (and (= slot 1) (typep element '(vector (unsigned-byte 8))))
                          (+ 40 (length element))
                          (query-spill-value-size element)))
            (loop for index below (length value)
                  sum (query-spill-value-size (svref value index))))))
    ((and (vectorp value) (typep value '(vector (unsigned-byte 8))))
     (+ +query-spill-vector-overhead+ (length value)))
    ((vectorp value)
     (+ +query-spill-vector-overhead+
        (loop for element across value
              sum (query-spill-value-size element))))
    ((consp value)
     (let ((tail value) (size 0) (count 0))
       (loop while (consp tail)
             do (when (zerop (mod count 4096)) (check-for-interrupts))
                (incf size (+ +query-spill-cons-overhead+ (query-spill-value-size (car tail))))
                (incf count)
                (setf tail (cdr tail)))
       (+ size (query-spill-value-size tail))))
    ((symbolp value)
     (+ 32 (* 2 (length (symbol-name value)))))
    ((sql-jsonb-p value) (+ 32 (query-spill-value-size (sql-jsonb-value value))))
    ((sql-uuid-p value)
     ;; A UUID always owns a sixteen-octet vector.
     (+ 32 +query-spill-vector-overhead+ +sql-uuid-size+))
    ((pg.sql-types::sql-inet-p value)
     (+ 32 (query-spill-value-size (sql-inet-parts value))))
    ((sql-decimal-p value) (+ 32 (query-spill-value-size (sql-decimal-coefficient value))))
    ((sql-array-p value)
     (+ 64 (query-spill-value-size (sql-array-element-type-id value))
        (query-spill-value-size (sql-array-elements value))
        (query-spill-value-size (sql-array-dimensions value))
        (query-spill-value-size (sql-array-lower-bounds value))))
    ((sql-record-p value)
     (+ 64 (query-spill-value-size (sql-record-fields value))
        (query-spill-value-size (sql-record-values value))))
    ((rationalp value)
     (+ 32 (query-spill-value-size (numerator value))
        (query-spill-value-size (denominator value))))
    ((floatp value) 32)
    ((complexp value)
     (+ 32 (query-spill-value-size (realpart value))
        (query-spill-value-size (imagpart value))))
    ((characterp value) 8)
    (t 64)))

(defun make-query-spill-inet (address prefix)
  "Restore an INET value from a replay-owned address and validate its prefix.
Adopt a simple compact address and normalize an adjustable general address."
  (unless (and (typep address '(vector (unsigned-byte 8)))
               (member (length address) '(4 16))
               (integerp prefix) (<= 0 prefix (* 8 (length address))))
    (error "Invalid spill inet"))
  (make-sql-inet :address (if (typep address '(simple-array (unsigned-byte 8) (*)))
                              address
                              (make-array (length address) :element-type '(unsigned-byte 8)
                                                           :initial-contents address))
                 :prefix prefix))

(defun query-spill-decode (value)
  (cond
    ((and (consp value) (eq (first value) :pg-query-spill-jsonb))
     (make-sql-jsonb (query-spill-decode (second value))))
    ((and (consp value) (eq (first value) :pg-query-spill-uuid))
     (sql-uuid-input (second value)))
    ((and (consp value) (eq (first value) :pg-query-spill-inet))
     (make-query-spill-inet (query-spill-decode (second value)) (third value)))
    ((and (consp value) (eq (first value) :pg-query-spill-timetz))
     (make-sql-timetz (second value) (third value)))
    ((and (consp value) (eq (first value) :pg-query-spill-interval))
     (make-sql-interval (second value) (third value) (fourth value)))
    ((and (consp value) (eq (first value) :pg-query-spill-float))
     (sql-float-from-bits (third value) (second value)))
    ((and (consp value) (eq (first value) :pg-query-spill-numeric))
     (make-sql-decimal (second value) (third value)))
    ((and (consp value) (eq (first value) :pg-query-spill-oidvector))
     (make-sql-oidvector (query-spill-decode (second value))))
    ((and (consp value) (eq (first value) :pg-query-spill-array))
     (make-sql-array :element-type-id (query-spill-decode (second value))
                     :elements (query-spill-decode (third value))
                     :dimensions (query-spill-decode (fourth value))
                     :lower-bounds (query-spill-decode (fifth value))))
    ((and (consp value) (eq (first value) :pg-query-spill-record))
     (make-sql-record :fields (query-spill-decode (second value))
                      :values (query-spill-decode (third value))))
    ((and (consp value) (eq (first value) :pg-query-spill-vector))
     (let* ((element-type (second value))
            (elements (third value)))
       (if (equal (array-element-type elements) element-type)
           (progn
             (dotimes (index (length elements))
               (setf (aref elements index)
                     (query-spill-decode (aref elements index))))
             elements)
           (make-array (length elements)
                       :element-type element-type
                       :initial-contents
                       (map 'vector #'query-spill-decode elements)))))
    ((consp value)
     ;; Copy long list spines without consuming one control-stack frame per
     ;; element. A tagged cdr must still be decoded as a whole value, just as
     ;; in the recursive implementation; keep these tags in sync with above.
     (let ((head nil) (last nil) (tail value) (count 0))
       (loop while (and (consp tail)
                        (not (member (car tail)
                                     '(:pg-query-spill-jsonb :pg-query-spill-timetz
                                       :pg-query-spill-uuid :pg-query-spill-inet :pg-query-spill-interval :pg-query-spill-float
                                       :pg-query-spill-numeric :pg-query-spill-array
                                       :pg-query-spill-record :pg-query-spill-vector))))
             do (when (zerop (mod count 4096)) (check-for-interrupts))
                (let ((cell (cons (query-spill-decode (car tail)) nil)))
                  (if last (setf (cdr last) cell) (setf head cell))
                  (setf last cell))
                (incf count)
                (setf tail (cdr tail)))
       (setf (cdr last) (query-spill-decode tail))
       head))
    (t value)))

(defun query-spill-record-size (value)
  (+ 64 (query-spill-value-size value)))

(defun query-spill-write-value (stream value)
  ;; Preserve coefficient and display scale across spill and replay, including
  ;; decimals nested in composite rows, without evaluating reader forms.
  (cond
    ;; Spill the parsed tree recursively, preserving nested decimal scale for
    ;; replay; this temporary encoding is distinct from JSONB's storage bytes.
    ((sql-jsonb-p value)
     (write-string "(:pg-query-spill-jsonb " stream)
     (query-spill-write-value stream (sql-jsonb-value value))
     (write-char #\) stream))
    ((sql-uuid-p value)
     (format stream "(:pg-query-spill-uuid ~s)" (sql-uuid-output value)))
    ((pg.sql-types::sql-inet-p value)
     (multiple-value-bind (address prefix) (sql-inet-parts value)
       (write-string "(:pg-query-spill-inet " stream)
       (query-spill-write-value stream address)
       (format stream " ~d)" prefix)))
    ((sql-timetz-p value)
     (format stream "(:pg-query-spill-timetz ~d ~d)" (sql-timetz-microseconds value) (sql-timetz-zone-west value)))
    ((sql-interval-p value)
     (format stream "(:pg-query-spill-interval ~d ~d ~d)" (sql-interval-months value)
             (sql-interval-days value) (sql-interval-microseconds value)))
    ((floatp value)
     (let ((type (if (typep value 'single-float) :float4 :float8)))
       (format stream "(:pg-query-spill-float ~s ~d)" type (sql-float-bits value type))))
    ((sql-decimal-p value)
     (format stream "(:pg-query-spill-numeric ~d ~d)" (sql-decimal-coefficient value) (sql-decimal-scale value)))
    ((sql-oidvector-p value)
     (write-string "(:pg-query-spill-oidvector " stream)
     (query-spill-write-value stream (sql-array-elements value))
     (write-char #\) stream))
    ;; Preserve the complete array shape, element type and contents for replay.
    ((sql-array-p value)
     (write-string "(:pg-query-spill-array " stream)
     (query-spill-write-value stream (sql-array-element-type-id value))
     (write-char #\Space stream)
     (query-spill-write-value stream (sql-array-elements value))
     (write-char #\Space stream)
     (query-spill-write-value stream (sql-array-dimensions value))
     (write-char #\Space stream)
     (query-spill-write-value stream (sql-array-lower-bounds value))
     (write-char #\) stream))
    ((sql-record-p value)
     (write-string "(:pg-query-spill-record " stream)
     (query-spill-write-value stream (sql-record-fields value))
     (write-char #\Space stream)
     (query-spill-write-value stream (sql-record-values value))
     (write-char #\) stream))
    ((stringp value)
     (write value :stream stream))
    ((vectorp value)
     (write-string "(:pg-query-spill-vector " stream)
     (write (array-element-type value) :stream stream)
     (write-char #\Space stream)
     (if (typep value '(vector (unsigned-byte 8)))
         (progn
           (write-string "#U8(" stream)
           (loop with digits = "0123456789ABCDEF"
                 for byte across value
                 do (write-char (char digits (ash byte -4)) stream)
                    (write-char (char digits (logand byte #x0f)) stream))
           (write-char #\) stream))
         (progn
           (write-string "#(" stream)
           (loop for element across value
                 for first-p = t then nil
                 do (unless first-p (write-char #\Space stream))
                    (query-spill-write-value stream element))
           (write-char #\) stream)))
     (write-char #\) stream))
    ((consp value)
     (write-char #\( stream)
     (loop for tail = value then (cdr tail)
           for first-p = t then nil
           do (unless first-p (write-char #\Space stream))
              (query-spill-write-value stream (car tail))
           when (not (consp (cdr tail)))
             do (unless (null (cdr tail))
                  (write-string " . " stream)
                  (query-spill-write-value stream (cdr tail)))
                (return))
     (write-char #\) stream))
    (t
     (write value :stream stream))))

(defun query-spill-hex-digit (character)
  (position (char-upcase character) "0123456789ABCDEF"))

(defun read-query-spill-byte-vector (stream subchar argument)
  (declare (ignore subchar argument))
  (unless (char= (read-char stream) #\8)
    (error "Malformed query spill byte vector"))
  (unless (char= (read-char stream) #\()
    (error "Malformed query spill byte vector"))
  (let ((bytes (make-array 0 :element-type '(unsigned-byte 8)
                             :adjustable t :fill-pointer 0))
        (high-nibble nil))
    (loop for character = (read-char stream nil nil)
          do (cond
               ((null character)
                (error "Unterminated query spill byte vector"))
               ((char= character #\))
                (when high-nibble
                  (error "Odd number of hex digits in query spill byte vector"))
                (return))
               ((find character '(#\Space #\Tab #\Newline #\Return)))
               ((null high-nibble)
                (setf high-nibble (query-spill-hex-digit character))
                (unless high-nibble
                  (error "Invalid hex digit in query spill byte vector")))
               (t
                (let ((low-nibble (query-spill-hex-digit character)))
                  (unless low-nibble
                    (error "Invalid hex digit in query spill byte vector"))
                  (vector-push-extend (+ (ash high-nibble 4) low-nibble) bytes)
                  (setf high-nibble nil)))))
    bytes))

(defparameter *query-spill-readtable*
  (let ((readtable (copy-readtable nil)))
    (set-dispatch-macro-character #\# #\u
                                  #'read-query-spill-byte-vector readtable)
    (set-dispatch-macro-character #\# #\U
                                  #'read-query-spill-byte-vector readtable)
    readtable))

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

(defconstant +hash-spill-int32-tag+ 1)
(defconstant +hash-spill-text-tag+ 2)
(defconstant +hash-spill-int32-record-bytes+ 9)

(defconstant +hash-spill-int64-tag+ 3)
(defconstant +hash-spill-int64-record-bytes+ 13)

(defconstant +hash-spill-uuid-tag+ 5)

(defconstant +hash-spill-inet4-tag+ 6)

(defconstant +hash-spill-inet6-tag+ 7)

(defun write-hash-spill-address-record (stream pathname tag bytes prefix source)
  "Encode one UUID or INET key and its single source identity."
  (let ((size (+ 5 (length bytes) (if prefix 1 0)))
        (state (hash-spill-state stream)))
    (query-temp-check-space pathname size)
    (hash-spill-write-octet stream state tag)
    (when prefix (hash-spill-write-octet stream state prefix))
    (hash-spill-write-bytes stream state bytes 0 (length bytes))
    (write-hash-spill-u32 stream state source)
    (query-temp-account-space pathname size stream)
    t))

(defun try-write-hash-spill-scalar-record (stream pathname value)
  "Encode a supported singleton key with one source identity and no origins."
  (when (and (consp value) (consp (cdr value)) (consp (cddr value)) (null (cdddr value))
             (null (second value)))
    (let ((row (first value))
          (presence (third value)))
      (when (and (typep row '(simple-vector 1)) (typep presence '(simple-vector 1))
                 (typep (svref presence 0) '(unsigned-byte 32)))
        (let ((key (svref row 0))
              (source (svref presence 0)))
          (typecase key
            ((signed-byte 64)
             (let* ((state (hash-spill-state stream))
                    (wide-p (not (typep key '(signed-byte 32))))
                    (size (if wide-p +hash-spill-int64-record-bytes+ +hash-spill-int32-record-bytes+)))
               (query-temp-check-space pathname size)
               (hash-spill-write-octet stream state (if wide-p +hash-spill-int64-tag+ +hash-spill-int32-tag+))
               (write-hash-spill-u32 stream state (ldb (byte 32 0) key))
               (when wide-p (write-hash-spill-u32 stream state (ldb (byte 32 32) key)))
               (write-hash-spill-u32 stream state source)
               (query-temp-account-space pathname size stream)
               t))
            (sql-uuid
             (write-hash-spill-address-record stream pathname +hash-spill-uuid-tag+
                                              (sql-uuid-bytes key) nil source))
            (pg.sql-types::sql-inet
             (multiple-value-bind (address prefix) (sql-inet-parts key)
               ;; The byte-span writer needs a simple array. The compact encoder
               ;; already copies any octet vector, including adjustable addresses.
               (when (typep address '(simple-array (unsigned-byte 8) (*)))
                 (let ((tag (ecase (length address)
                              (4 +hash-spill-inet4-tag+)
                              (16 +hash-spill-inet6-tag+))))
                   (write-hash-spill-address-record stream pathname tag address prefix source)))))))))))

(defconstant +hash-spill-compact-tag+ 4)

(defconstant +hash-spill-frame-limit+ +blcksz+
  "Bound compact hash spill scratch to one page per call, independent of partition count.")

(defun try-write-hash-spill-compact-record (stream pathname value)
  "Use bounded stack scratch so open partitions retain only their existing I/O buffers."
  (let ((buffer (make-array +hash-spill-frame-limit+ :element-type '(unsigned-byte 8))))
    (declare (dynamic-extent buffer))
    (let ((size (encode-query-sort-spill-item value buffer)))
      (when size
        (query-temp-check-space pathname (1+ size))
        (let ((state (hash-spill-state stream)))
          (hash-spill-write-octet stream state +hash-spill-compact-tag+)
          (hash-spill-write-bytes stream state buffer 0 size))
        (query-temp-account-space pathname (1+ size) stream)
        t))))

(defun read-hash-spill-compact-record (stream state)
  "Read one bounded frame through the existing buffered hash input."
  (let* ((high (hash-spill-read-octet stream state))
         (low (hash-spill-read-octet stream state))
         (size (and high low (logior (ash high 8) low))))
    (unless (and size (<= 3 size +hash-spill-frame-limit+))
      (error "Invalid compact hash spill frame length"))
    (let ((buffer (make-array +hash-spill-frame-limit+ :element-type '(unsigned-byte 8))))
      (declare (dynamic-extent buffer))
      (unless (= size (hash-spill-read-bytes stream state buffer 2 size))
        (error "Truncated compact hash spill frame"))
      (decode-query-sort-spill-item buffer size))))

(defun query-spill-write-record (stream value)
  (let* ((pathname (query-temp-path-for-stream stream))
         (hash-output-p (typep stream 'hash-spill-output))
         (output (cond
                   ((null pathname) stream)
                   ((and hash-output-p
                         (or (try-write-hash-spill-scalar-record stream pathname value)
                             (try-write-hash-spill-compact-record stream pathname value)))
                    (return-from query-spill-write-record nil))
                   (hash-output-p
                    (or (hash-spill-quota-writer stream)
                        (setf (hash-spill-quota-writer stream)
                              (make-instance 'query-temp-limited-character-stream
                                             :stream stream :pathname pathname))))
                   (t (make-instance 'query-temp-limited-character-stream
                                     :stream stream :pathname pathname)))))
    (let ((*print-pretty* nil)
          (*print-readably* t)
          (*print-circle* t)
          (*print-length* nil)
          (*print-level* nil)
          (*print-base* 10)
          (*print-radix* nil)
          (*package* (find-package '#:pg)))
      (when hash-output-p (write-char (code-char +hash-spill-text-tag+) output))
      (query-spill-write-value output value)
      (terpri output))))

(defun call-with-counted-query-spill-read (stream reader &optional (prefix-bytes 0))
  "Attribute spill bytes to the active execution, including a consumed prefix."
  (declare (dynamic-extent reader))
  (let* ((usage *statement-resource-usage*)
         (start (when (and usage (typep stream '(or file-stream hash-spill-input))) (file-position stream))))
    (multiple-value-prog1 (funcall reader)
      (when start
        (let ((end (file-position stream)))
          (when end
            (charge-statement-resource statement-resource-usage-spill-read-bytes (+ (- end start) prefix-bytes) usage)))))))

(defun query-spill-read-text-record (stream)
  (let ((*read-eval* nil)
        (*readtable* *query-spill-readtable*)
        (*package* (find-package '#:pg)))
    (let ((value (read stream nil +query-spill-eof+)))
      (if (eq value +query-spill-eof+)
          +query-spill-eof+
          (query-spill-decode value)))))

(defun read-hash-spill-address-record (stream state tag)
  "Read one UUID or INET key into owned storage and restore its source identity."
  (let* ((inet-p (/= tag +hash-spill-uuid-tag+))
         (width (if (= tag +hash-spill-inet4-tag+) 4 16))
         (prefix (when inet-p (hash-spill-read-octet stream state)))
         (bytes (make-array width :element-type '(unsigned-byte 8))))
    (unless (and (or (not inet-p) prefix)
                 (= width (hash-spill-read-bytes stream state bytes 0 width)))
      (error "Truncated hash spill address"))
    (let ((key (if inet-p (make-query-spill-inet bytes prefix) (%make-sql-uuid bytes)))
          (source (read-hash-spill-u32 stream state)))
      (list (vector key) nil (vector source)))))

(defun read-hash-spill-record (stream)
  (let ((tag (loop for character = (read-char stream nil nil)
                   unless (eql character #\Newline) return (and character (char-code character)))))
    (cond
      ((null tag) +query-spill-eof+)
      ((= tag +hash-spill-int32-tag+)
       (let* ((state (hash-spill-state stream))
              (key (read-hash-spill-u32 stream state))
              (source (read-hash-spill-u32 stream state)))
         (list (vector (if (logbitp 31 key) (- key (ash 1 32)) key)) nil (vector source))))
      ((= tag +hash-spill-int64-tag+)
       (let* ((state (hash-spill-state stream))
              (low (read-hash-spill-u32 stream state))
              (high (read-hash-spill-u32 stream state))
              (source (read-hash-spill-u32 stream state))
              (signed-high (if (logbitp 31 high) (- high #x100000000) high)))
         (list (vector (logior low (ash signed-high 32))) nil (vector source))))
      ((or (= tag +hash-spill-uuid-tag+) (= tag +hash-spill-inet4-tag+) (= tag +hash-spill-inet6-tag+))
       (read-hash-spill-address-record stream (hash-spill-state stream) tag))
      ((= tag +hash-spill-compact-tag+)
       (read-hash-spill-compact-record stream (hash-spill-state stream)))
      ((= tag +hash-spill-text-tag+)
       (let ((value (query-spill-read-text-record stream)))
         (when (eq value +query-spill-eof+) (error "Truncated text hash spill record"))
         value))
      (t (error "Invalid hash spill record tag")))))

(defun query-spill-read-record (stream)
  (call-with-counted-query-spill-read
   stream
   (lambda ()
     (if (typep stream 'hash-spill-input)
         (read-hash-spill-record stream)
         (query-spill-read-text-record stream)))))

;; A sort run uses bivalent streams so compact and readable records can share
;; a file. A compact record starts with its two-byte big-endian total length.
;; The leading byte #xff selects a newline-terminated general spill record.
;; Compact values use one-byte tags, little-endian signed 32-bit integers,
;; UTF-8 strings, simple vectors, and cons cells. The fixed buffer bounds each
;; compact record; other values and larger records use the general format.
(defconstant +query-sort-spill-buffer-size+ 4096)

(defconstant +query-compact-spill-max-frame-size+ #xfeff
  "The two-byte size includes its header. A leading #xff introduces a text record.")

(defun make-query-sort-spill-buffer (&optional (capacity +query-sort-spill-buffer-size+))
  (make-array capacity :element-type '(unsigned-byte 8)))

(defun encode-query-sort-spill-item (value buffer &optional (start 0) (limit (length buffer)) wire-text-slots)
  "Encode VALUE into BUFFER and return the frame size.
Return NIL if the value, nesting depth, or encoded size needs the general format.
Write within [START, LIMIT) and leave the frame length relative to START.
WIRE-TEXT-SLOTS is an exact-width top-level row mask. Octets in marked
fields are validated UTF-8 supplied by the terminal producer."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start limit))
  (unless (<= 0 start (+ start 3) limit (length buffer))
    (return-from encode-query-sort-spill-item nil))
  (when (> (- limit start) +query-compact-spill-max-frame-size+)
    (setf limit (+ start +query-compact-spill-max-frame-size+)))
  (let ((position (+ start 2)))
    (declare (type fixnum position))
    (labels ((put-byte (byte)
               (declare (type (unsigned-byte 8) byte))
               (when (= position limit)
                 (return-from encode-query-sort-spill-item nil))
               (setf (aref buffer position) byte)
               (incf position))
             (put-size (size)
               (declare (type (unsigned-byte 16) size))
               (put-byte (ash size -8))
               (put-byte (logand size #xff)))
             (put-string (value)
               (let* ((start (+ position 3))
                      (end (try-copy-utf8-string-to-octets value buffer start limit)))
                 ;; The general writer handles an oversized or unencodable string.
                 (unless end (return-from encode-query-sort-spill-item nil))
                 (put-byte 5)
                 (put-size (- end start))
                 (setf position end)))
             (put-value (value depth &optional wire-text-p)
               (declare (type (integer 0 33) depth))
               (when (> depth 32) (return-from encode-query-sort-spill-item nil))
               (cond
                 ((null value) (put-byte 0))
                 ((eq value +null+) (put-byte 1))
                 ((eq value t) (put-byte 3))
                 ((typep value '(signed-byte 32))
                  (when (> (+ position 5) limit)
                    (return-from encode-query-sort-spill-item nil))
                  (setf (aref buffer position) 4)
                  (page-set-u32 buffer (1+ position) value)
                  (incf position 5))
                 ((typep value '(signed-byte 64))
                  (when (> (+ position 9) limit)
                    (return-from encode-query-sort-spill-item nil))
                  (setf (aref buffer position) 9)
                  (page-set-u64 buffer (1+ position) value)
                  (incf position 9))
                 ((stringp value) (put-string value))
                 ((typep value '(vector (unsigned-byte 8)))
                  (let ((size (length value)))
                    (when (> (+ position 3 size) limit)
                      (return-from encode-query-sort-spill-item nil))
                    (put-byte (if wire-text-p 5 8))
                    (put-size size)
                    (replace buffer value :start1 position)
                    (incf position size)))
                 ((simple-vector-p value)
                  (when (> (length value) (- limit position 3))
                    (return-from encode-query-sort-spill-item nil))
                  (put-byte 6)
                  (put-size (length value))
                  (if (and wire-text-slots (zerop depth))
                      (loop for element across value
                            for slot from 0
                            do (put-value element 1 (= 1 (sbit wire-text-slots slot))))
                      (loop for element across value do (put-value element (1+ depth)))))
                 ((and (eq (type-of value) 'sql-array)
                       (sql-array-type (sql-array-element-type-id value)))
                  (put-byte 10)
                  (put-value (type-oid (sql-array-element-type-id value)) (1+ depth))
                  (put-value (sql-array-dimensions value) (1+ depth))
                  (put-value (sql-array-lower-bounds value) (1+ depth))
                  (put-value (sql-array-elements value) (1+ depth)))
                 ((pg.sql-types::sql-inet-p value)
                  (multiple-value-bind (address prefix) (sql-inet-parts value)
                    (put-byte 11)
                    (put-byte prefix)
                    (put-value address (1+ depth))))
                 ((sql-uuid-p value)
                  (when (> (+ position 1 +sql-uuid-size+) limit)
                    (return-from encode-query-sort-spill-item nil))
                  (put-byte 12)
                  (replace buffer (sql-uuid-bytes value) :start1 position)
                  (incf position +sql-uuid-size+))
                 ((consp value)
                  (put-byte 7)
                  (put-value (car value) (1+ depth))
                  (put-value (cdr value) (1+ depth)))
                 (t (return-from encode-query-sort-spill-item nil)))))
      (declare (inline put-byte put-size))
      (put-value value 0)
      (let ((size (- position start)))
        (setf (aref buffer start) (ash size -8)
              (aref buffer (1+ start)) (logand size #xff))
        size))))

(defun query-spill-octet-field (buffer start end borrow-p &optional reuse)
  "Read octets, borrowing wide fields only for a terminal replay consumer."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start end))
  (let ((size (- end start)))
    (cond ((and borrow-p (>= size 64))
           (make-array size :element-type '(unsigned-byte 8)
                            :displaced-to buffer :displaced-index-offset start))
          ((and (not borrow-p)
                (typep reuse '(simple-array (unsigned-byte 8) (*)))
                (= size (length reuse)))
           (replace reuse buffer :start2 start :end2 end))
          (t (subseq buffer start end)))))

(defun decode-query-sort-spill-item (buffer end &optional wire-text-slots (start 0)
                                                  projected-key-slots projected-keys reusable-vector (reuse-depth 2))
  "Decode a compact frame in BUFFER spanning [START, END).
WIRE-TEXT-SLOTS marks terminal result fields that may borrow bytes until the next decode.
A mixed terminal spool can supply masks for multiple record widths.
REUSE-DEPTH zero recycles only REUSABLE-VECTOR. The default also recycles
its child vectors and their payloads when the consumer has released them.
For an intermediate merge, fill PROJECTED-KEYS and return the sequence without
materializing the other fields. Return NIL for an envelope that needs ordinary replay."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start end))
  (unless (<= 0 start (+ start 3) end (length buffer))
    (error "Invalid sort spill frame bounds"))
  (let ((position (+ start 2)))
    (declare (type fixnum position))
    (labels ((take-byte ()
               (when (= position end) (error "Truncated sort spill item"))
               (prog1 (aref buffer position) (incf position)))
             (take-size ()
               (logior (ash (take-byte) 8) (take-byte)))
             (take-vector-length ()
               (let ((length (take-size)))
                 (when (> length (- end position)) (error "Truncated spill vector"))
                 length))
             (take-value (&optional text-slots wire-text-p discard-p reuse (reuse-depth 0))
               (ecase (take-byte)
                 (0 nil)
                 (1 +null+)
                 (3 t)
                 (4 (when (> (+ position 4) end) (error "Truncated sort spill integer"))
                  (let ((value (page-u32 buffer position)))
                    (incf position 4)
                    (if (logbitp 31 value) (- value #x100000000) value)))
                 (5 (let* ((size (take-size))
                           (last (+ position size)))
                      (when (> last end) (error "Truncated sort spill string"))
                      (prog1 (if (and (or discard-p wire-text-p)
                                      (%utf8-span-valid-p buffer position last))
                                 (unless discard-p
                                   (query-spill-octet-field buffer position last t))
                                 (bytes->string buffer :start position :end last
                                                       :compact-ascii-p t :reuse reuse))
                        (setf position last))))
                 (6 (let* ((length (take-vector-length))
                           (text-slots (if (consp text-slots)
                                           (find length text-slots :key #'length)
                                           text-slots))
                           (reusing-p (and (simple-vector-p reuse) (= length (length reuse))))
                           (reuse-elements-p (and reusing-p (plusp reuse-depth)))
                           (child-depth (if reuse-elements-p (1- reuse-depth) 0))
                           (value (if reusing-p reuse (make-array length))))
                      (if (and text-slots (= length (length text-slots)))
                          (dotimes (index length value)
                            (setf (svref value index)
                                  (take-value nil (= 1 (sbit text-slots index)) nil
                                              (when reuse-elements-p (svref value index)) child-depth)))
                          (dotimes (index length value)
                            (setf (svref value index)
                                  (take-value nil nil nil
                                              (when reuse-elements-p (svref value index)) child-depth))))))
                 (7 (cons (take-value) (take-value)))
                 (8 (let* ((length (take-size))
                           (last (+ position length)))
                      (when (> last end) (error "Truncated sort spill bytes"))
                      (prog1 (unless discard-p
                               (query-spill-octet-field buffer position last wire-text-p reuse))
                        (setf position last))))
                 (9 (when (> (+ position 8) end) (error "Truncated sort spill bigint"))
                  (prog1 (heap-read-int8 buffer position)
                    (incf position 8)))
                 (10 (let* ((element-type (sql-type-from-oid (take-value)))
                            (dimensions (take-value))
                            (bounds (take-value))
                            (elements (take-value)))
                       (unless (and element-type (sql-array-type element-type)
                                    (listp dimensions) (listp bounds) (vectorp elements))
                         (error "Invalid sort spill array"))
                       (make-sql-array :element-type-id element-type :dimensions dimensions
                                       :lower-bounds bounds :elements elements)))
                 (11 (let ((prefix (take-byte)))
                       (make-query-spill-inet (take-value) prefix)))
                 (12 (when (> (+ position +sql-uuid-size+) end)
                       (error "Truncated sort spill uuid"))
                  (prog1 (sql-uuid-from-octets buffer position)
                    (incf position +sql-uuid-size+))))))
      (declare (inline take-byte take-size take-vector-length))
      (if projected-key-slots
          (block projected
            ;; Only the three-field #(sequence nil row) envelope is forwarded.
            (unless (and (= (take-byte) 6) (= (take-vector-length) 3))
              (return-from projected nil))
            (let ((sequence (take-value)))
              (unless (and (typep sequence '(integer 0 *))
                           (= (take-byte) 0) (= (take-byte) 6))
                (return-from projected nil))
              (let ((length (take-vector-length))
                    (remaining (length projected-keys)))
                (dotimes (index length)
                  (let* ((key-indices (and (< index (length projected-key-slots))
                                           (svref projected-key-slots index)))
                         (value (take-value nil nil (not key-indices))))
                    (when key-indices
                      (unless (or (integerp value) (eq value +null+))
                        (return-from projected nil))
                      (dolist (key key-indices)
                        (setf (svref projected-keys key) value)
                        (decf remaining)))))
                (unless (= position end) (error "Invalid sort spill item length"))
                (when (zerop remaining) sequence))))
          ;; The sort envelope and its row and key vectors own their decoded fields.
          (let ((value (take-value wire-text-slots nil nil reusable-vector reuse-depth)))
            (unless (= position end) (error "Invalid sort spill item length"))
            value)))))

(declaim (inline write-compact-sort-spill-frame))

(defun write-compact-sort-spill-frame (stream pathname buffer start end)
  "Write one or more complete encoded frames and apply ordinary temporary-file accounting."
  (let ((size (- end start)))
    (query-temp-check-space pathname size)
    (write-sequence buffer stream :start start :end end)
    (query-temp-account-space pathname size stream)))

(defun write-text-sort-spill-item (stream pathname item &optional wire-text-slots)
  "Write the general representation after a compact encoding failed in an empty buffer."
  (query-temp-check-space pathname 1)
  (write-byte #xff stream)
  (query-temp-account-space pathname 1 stream)
  (query-spill-write-record
   stream
   (if wire-text-slots
       ;; The general format must retain the SQL text representation.
       (map 'vector (lambda (value slot)
                      (if (and (= slot 1) (typep value '(vector (unsigned-byte 8))))
                          (bytes->string value :compact-ascii-p t)
                          value))
            item wire-text-slots)
       item)))

(defun write-query-sort-spill-item (stream pathname buffer item &optional wire-text-slots)
  "Write ITEM to the owned sort run and account for its temporary-file bytes."
  (let ((size (encode-query-sort-spill-item item buffer 0 (length buffer) wire-text-slots)))
    (if size
        (write-compact-sort-spill-frame stream pathname buffer 0 size)
        (write-text-sort-spill-item stream pathname item wire-text-slots))))

(defstruct (sort-merge-frame (:constructor %make-sort-merge-frame (bytes slots)))
  bytes slots item)

(defun make-sort-merge-frame (capacity slots key-count)
  "Own one encoded frame and comparison item for an intermediate merge input."
  (let ((frame (%make-sort-merge-frame (make-array capacity :element-type '(unsigned-byte 8))
                                       slots)))
    (setf (sort-merge-frame-item frame)
          (make-query-sort-item 0 (make-array key-count) frame))
    frame))

(defun decode-sort-merge-frame (frame size header)
  "Decode only the comparison keys and preserve the original frame for writing."
  ;; The query-sort-item vector stores the sequence and keys in its first two slots.
  (let* ((bytes (sort-merge-frame-bytes frame))
         (item (sort-merge-frame-item frame))
         (sequence (decode-query-sort-spill-item bytes size nil 0
                                                 (sort-merge-frame-slots frame)
                                                 (svref item 1))))
    (when sequence
      (setf (aref bytes 0) header
            (aref bytes 1) (logand size 255)
            (svref item 0) sequence)
      item)))

(declaim (inline account-compact-spill-read))

(defun account-compact-spill-read (stream size)
  (when (and *statement-resource-usage*
             (typep stream '(or file-stream hash-spill-input)))
    (charge-statement-resource statement-resource-usage-spill-read-bytes size)))

(defun read-query-sort-spill-item (stream buffer &optional wire-text-slots merge-frame reusable-vector reuse-mode)
  "Read and account for one sort record, or return the spill EOF marker.
MERGE-FRAME is private to one intermediate input and reused only after its item is written."
  (let ((header (read-byte stream nil nil)))
    (cond
      ((null header) +query-spill-eof+)
      ((= header #xff)
       (call-with-counted-query-spill-read
        stream
        (lambda ()
          (let ((*read-eval* nil)
                (*readtable* *query-spill-readtable*)
                (*package* (find-package '#:pg)))
            (let ((item (read-preserving-whitespace stream)))
              (unless (eql (read-char stream nil nil) #\Newline)
                (error "Invalid sort spill record terminator"))
              (query-spill-decode item))))
        1))
      (t
       (let* ((size (logior (ash header 8) (read-byte stream)))
              (frame (and merge-frame (not wire-text-slots)
                          (<= size (length (sort-merge-frame-bytes merge-frame)))
                          merge-frame))
              (buffer (if frame (sort-merge-frame-bytes frame) buffer)))
         (unless (and (<= 3 size (length buffer))
                      (= size (read-sequence buffer stream :start 2 :end size)))
           (error "Invalid sort spill frame length"))
         ;; The validated frame length already includes the header bytes.
         (prog1 (or (when frame (decode-sort-merge-frame frame size header))
                    (decode-query-sort-spill-item buffer size wire-text-slots 0 nil nil reusable-vector (if (eq reuse-mode :envelope) 0 2)))
           (account-compact-spill-read stream size)))))))

(defun make-compact-spill-block-reader (stream buffer wire-text-slots)
  "Replay a sealed sequential spill until a text record requires the stream reader."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer))
  (let ((position 0)
        (end 0)
        (block-offset (file-position stream))
        (stream-reader-p nil))
    (declare (type fixnum position end))
    (labels ((refill ()
               (let ((remaining (- end position)))
                 (when (plusp remaining)
                   (replace buffer buffer :start2 position :end2 end))
                 (incf block-offset position)
                 (setf position 0
                       end (read-sequence buffer stream :start remaining))))
             (next ()
               (when (= position end)
                 (refill)
                 (when (zerop end) (return-from next +query-spill-eof+)))
               (when (= (aref buffer position) #xff)
                 ;; The fallback reads a textual record from the bivalent stream.
                 ;; Use the ordinary reader thereafter to avoid seeking per record.
                 (file-position stream (+ block-offset position))
                 (setf stream-reader-p t)
                 (return-from next (read-query-sort-spill-item stream buffer wire-text-slots)))
               (when (< (- end position) 2)
                 (refill)
                 (when (< end 2) (error 'end-of-file :stream stream)))
               (let ((size (logior (ash (aref buffer position) 8)
                                   (aref buffer (1+ position)))))
                 (unless (<= 3 size (length buffer))
                   (error "Invalid sort spill frame length"))
                 (when (< (- end position) size)
                   (refill)
                   (when (< end size) (error "Invalid sort spill frame length")))
                 (let ((start position))
                   (incf position size)
                   (prog1 (decode-query-sort-spill-item buffer position wire-text-slots start)
                     (account-compact-spill-read stream size))))))
      (lambda ()
        (if stream-reader-p
            (read-query-sort-spill-item stream buffer wire-text-slots)
            (next))))))

(defstruct (query-row-spool (:constructor %make-query-row-spool))
  (rows nil)
  (count 0)
  (memory-bytes 0)
  (memory-limit (effective-query-work-memory-bytes))
  pathname
  output-stream
  sealed-p
  scroll-p
  (scroll-anchor-index 0)
  (scroll-anchor-offset 0)
  hash-spill-p
  compact-p
  wire-text-slots
  (compact-buffer-size +query-sort-spill-buffer-size+)
  compact-output-buffer
  (recent-count 0)
  (recent-end 0)
  indexed-p
  index-pathname
  index-stream
  index-buffer)

(defun make-query-row-spill-buffer (spool)
  "Use the same frame capacity for each reader, even after sealing frees the writer."
  (make-query-sort-spill-buffer (query-row-spool-compact-buffer-size spool)))

(defun make-query-row-spool (&optional (memory-limit (effective-query-work-memory-bytes)) hash-spill-p scroll-p)
  (%make-query-row-spool :memory-limit (max 1 memory-limit)
                         :hash-spill-p hash-spill-p :scroll-p scroll-p))

(defun make-compact-query-row-spool (&optional (memory-limit (effective-query-work-memory-bytes)) indexed-p)
  "Use compact spill records and, when INDEXED-P, record their byte offsets."
  (%make-query-row-spool :memory-limit (max 1 memory-limit) :compact-p t :indexed-p indexed-p))

(defconstant +query-scroll-spool-footer-size+ 17)

(defun append-query-row-spool-offset (spool offset)
  (let ((stream (query-row-spool-index-stream spool))
        (pathname (query-row-spool-index-pathname spool))
        (buffer (query-row-spool-index-buffer spool)))
    (query-temp-check-space pathname (length buffer))
    (page-set-u64 buffer 0 offset)
    (write-sequence buffer stream)
    (query-temp-account-space pathname (length buffer) stream)))

(defun query-row-spool-offset (spool index)
  "Return the byte position of a spilled row. Preserve append position for an open spool."
  (check-type index (integer 0 *))
  (when (>= index (query-row-spool-count spool))
    (return-from query-row-spool-offset nil))
  (let* ((stream (query-row-spool-index-stream spool))
         (buffer (query-row-spool-index-buffer spool))
         (append-position (unless (query-row-spool-sealed-p spool)
                            (finish-output stream)
                            (file-position stream))))
    (unwind-protect
         (progn
           (file-position stream (* index (length buffer)))
           (call-with-counted-query-spill-read
            stream (lambda ()
                     (unless (= (read-sequence buffer stream) (length buffer))
                       (error "Truncated query spool offset index"))
                     (page-u64 buffer 0))))
      (when append-position (file-position stream append-position)))))

(defun recent-spool-offset-position (buffer ordinal)
  "The first cached frame's offset occupies the final two bytes."
  (- (length buffer) (* 2 ordinal)))

(defun write-compact-spool-row (spool stream row)
  "Keep recent indexed frames in the existing writer buffer until it fills.
Frames grow from the front and their starting offsets from the back.
Return a cached frame's end for publication after the index write.
Every frame still goes to disk and through the normal quota checks."
  (let ((buffer (or (query-row-spool-compact-output-buffer spool)
                    (setf (query-row-spool-compact-output-buffer spool)
                          (make-query-row-spill-buffer spool))))
        (path (query-row-spool-pathname spool))
        (slots (query-row-spool-wire-text-slots spool)))
    (when (and (query-row-spool-indexed-p spool) (<= (length buffer) #x10000))
      (let* ((count (1+ (query-row-spool-recent-count spool)))
             (start (query-row-spool-recent-end spool))
             (limit (recent-spool-offset-position buffer count))
             (size (encode-query-sort-spill-item row buffer start limit slots)))
        (when size
          (let ((end (+ start size)))
            (write-compact-sort-spill-frame stream path buffer start end)
            (page-set-u16 buffer limit start)
            (return-from write-compact-spool-row end)))
        ;; Retry with the entire buffer, including space for the offset table.
        (setf (query-row-spool-recent-count spool) 0
              (query-row-spool-recent-end spool) 0)))
    (write-query-sort-spill-item stream path buffer row slots)
    nil))

(defun recent-spool-frame-start (spool index)
  "Locate an unsealed spill frame without moving any reader's file cursor."
  (let* ((count (query-row-spool-recent-count spool))
         (first (- (query-row-spool-count spool) count))
         (buffer (query-row-spool-compact-output-buffer spool)))
    (when (and buffer (<= first index) (< index (query-row-spool-count spool)))
      (page-u16 buffer (recent-spool-offset-position buffer (1+ (- index first)))))))

(defun decode-recent-spool-frame (spool start)
  "Decode an owned result so a later append can reuse the writer buffer."
  (let* ((buffer (query-row-spool-compact-output-buffer spool))
         (size (logior (ash (aref buffer start) 8) (aref buffer (1+ start)))))
    (decode-query-sort-spill-item buffer (+ start size) nil start)))

(defun query-row-spool-write-row (spool row)
  "Write a normal spill record, with a backward link for a scroll spool."
  (let* ((stream (query-row-spool-output-stream spool))
         (start (when (or (query-row-spool-scroll-p spool) (query-row-spool-index-stream spool))
                  (file-position stream))))
    (let ((end (if (query-row-spool-compact-p spool)
                   (write-compact-spool-row spool stream row)
                   (progn (query-spill-write-record stream row) nil))))
      (when (query-row-spool-index-stream spool)
        (append-query-row-spool-offset spool start)
        (when end
          (incf (query-row-spool-recent-count spool))
          (setf (query-row-spool-recent-end spool) end))))
    (when (query-row-spool-scroll-p spool)
      ;; The ASCII footer has a fixed byte width even for multibyte row values.
      (let ((output (make-instance 'query-temp-limited-character-stream
                                   :stream stream :pathname (query-row-spool-pathname spool))))
        (format output "~16,'0x~%" start)))))

(defun query-row-spool-spill (spool &optional write-retained)
  "Move buffered rows to a query temporary file.
WRITE-RETAINED can encode the buffered rows in order once the spill is open.
If it changes the number of records, it must update the spool count.

Publish the pathname and stream with interrupts masked so spool cleanup owns
both before writing can be interrupted."
  (declare (dynamic-extent write-retained))
  (unless (query-row-spool-output-stream spool)
    (sb-sys:without-interrupts
      (multiple-value-bind (pathname stream) (open-query-temp-output (query-row-spool-compact-p spool)
                                                                     (query-row-spool-hash-spill-p spool))
        (setf (query-row-spool-pathname spool) pathname
              (query-row-spool-output-stream spool) stream))
      (when (query-row-spool-indexed-p spool)
        (multiple-value-bind (pathname stream) (open-query-temp-io)
          (setf (query-row-spool-index-pathname spool) pathname
                (query-row-spool-index-stream spool) stream
                (query-row-spool-index-buffer spool) (make-array 8 :element-type '(unsigned-byte 8))))))
    (let ((rows (nreverse (query-row-spool-rows spool)))
          (complete nil))
      (unwind-protect
           (progn
             (if write-retained
                 (funcall write-retained rows)
                 (dolist (row rows)
                   (query-row-spool-write-row spool row)))
             (setf complete t))
        ;; A partially written prefix is not a suffix of the resident rows.
        (unless complete
          (setf (query-row-spool-recent-count spool) 0
                (query-row-spool-recent-end spool) 0))))
    (setf (query-row-spool-rows spool) nil
          (query-row-spool-memory-bytes spool) 0))
  spool)

(declaim (inline compact-query-row-charge))

(defun compact-query-row-charge (row wire-text-slots)
  "Charge the retained row and the list cell and index slot that coexist during adoption."
  (+ 32 (query-spill-value-size row wire-text-slots)))

(defun query-row-spool-append (spool row &optional (spill #'query-row-spool-spill) temp-owner copy-row)
  "Retain ROW, using SPILL when the spool first needs a file.
TEMP-OWNER lets a producer under a different scope append in memory
without switching scopes. Open and write spill files under TEMP-OWNER.
If COPY-ROW is supplied, use it only when retaining a borrowed row in memory.
Spill writers finish encoding borrowed rows before returning.
Return the row index and, for an in-memory row, its charge in bytes."
  (declare (dynamic-extent spill copy-row))
  (when (query-row-spool-sealed-p spool)
    (error "Cannot append to a sealed query row spool"))
  (let* ((output (query-row-spool-output-stream spool))
         (row-bytes (unless (or output (query-row-spool-hash-spill-p spool))
                      (if (query-row-spool-compact-p spool)
                          (compact-query-row-charge row (query-row-spool-wire-text-slots spool))
                          (query-spill-record-size row))))
         (spill-p (and (not output)
                       (or (query-row-spool-hash-spill-p spool)
                           (> (+ row-bytes (query-row-spool-memory-bytes spool))
                              (query-row-spool-memory-limit spool))))))
    (flet ((append-row ()
             (when spill-p (funcall spill spool))
             (if (query-row-spool-output-stream spool)
                 (query-row-spool-write-row spool row)
                 (progn
                   (push (if copy-row (funcall copy-row row) row) (query-row-spool-rows spool))
                   (incf (query-row-spool-memory-bytes spool) row-bytes)))))
      (declare (inline append-row) (dynamic-extent #'append-row))
      (if (and temp-owner (or output spill-p))
          (call-with-query-temp-owner temp-owner #'append-row nil)
          (append-row)))
    (values (prog1 (query-row-spool-count spool)
              (incf (query-row-spool-count spool)))
            (unless (query-row-spool-output-stream spool) row-bytes))))

(defun query-row-spool-seal (spool)
  "Close the output successfully before marking SPOOL ready for reading."
  (unless (query-row-spool-sealed-p spool)
    (when (query-row-spool-output-stream spool)
      (finish-query-temp-stream (query-row-spool-output-stream spool) t)
      (setf (query-row-spool-output-stream spool) nil))
    (when (query-row-spool-index-stream spool)
      (finish-output (query-row-spool-index-stream spool)))
    (setf (query-row-spool-compact-output-buffer spool) nil
          (query-row-spool-sealed-p spool) t))
  spool)

(defun close-query-row-spool (spool)
  "Abort any remaining spool output; the file scope retains unresolved ownership."
  (when (query-row-spool-output-stream spool)
    (abort-query-temp-stream (query-row-spool-output-stream spool)
                             (query-row-spool-pathname spool))
    (setf (query-row-spool-output-stream spool) nil))
  (let ((index (query-row-spool-index-stream spool))
        (pathname (query-row-spool-index-pathname spool)))
    (when index
      (abort-query-temp-stream index pathname)
      (setf (query-row-spool-index-stream spool) nil))
    (when pathname
      (delete-query-temp-file pathname)
      (setf (query-row-spool-index-pathname spool) nil)))
  (setf (query-row-spool-compact-output-buffer spool) nil
        (query-row-spool-index-buffer spool) nil)
  (values))

(defmacro with-query-spill-resource
    ((resource constructor closer &optional (memory-limit nil memory-limit-p))
     &body body)
  "Bind a spill resource and always call CLOSER, including on nonlocal exit."
  (let ((constructor-form (if memory-limit-p
                              `(,constructor ,memory-limit)
                              `(,constructor))))
    `(let ((,resource ,constructor-form))
       (unwind-protect
            (progn ,@body)
         (,closer ,resource)))))

(defmacro with-query-row-spool
    ((spool &optional (memory-limit nil memory-limit-p)) &body body)
  `(with-query-spill-resource
       (,spool make-query-row-spool close-query-row-spool
               ,@(when memory-limit-p (list memory-limit)))
     ,@body))

(defun query-scroll-spool-previous-offset (stream)
  "Find the preceding record from the byte boundary after its footer."
  (let* ((end (file-position stream))
         (footer (- end +query-scroll-spool-footer-size+)))
    (unless (and (>= footer 0) (file-position stream footer))
      (error "Invalid scroll spill footer position"))
    (let* ((line (read-line stream nil nil))
           (start (and line (= (length line) (1- +query-scroll-spool-footer-size+))
                       (parse-integer line :radix 16 :junk-allowed nil))))
      (unless (and start (<= 0 start) (< start footer) (file-position stream start))
        (error "Invalid scroll spill record offset"))
      start)))

(defun map-query-scroll-spool-range (spool start end function)
  "Visit cached zero-based rows START through END inclusive, in either direction."
  (let ((count (query-row-spool-count spool)))
    (unless (and (query-row-spool-scroll-p spool) (<= 0 start (1- count)) (<= 0 end (1- count)))
      (error "Scroll spool range is outside cached rows"))
    (if (query-row-spool-pathname spool)
        (progn
          (when (query-row-spool-output-stream spool)
            (finish-output (query-row-spool-output-stream spool)))
          (with-query-temp-input (stream (query-row-spool-pathname spool))
            (labels ((next-record ()
                       (prog1 (query-spill-read-record stream)
                         (when (eql (peek-char nil stream nil nil) #\Newline)
                           (read-char stream))
                         (let ((footer (read-line stream nil nil)))
                           (unless (and footer (= (length footer) (1- +query-scroll-spool-footer-size+)))
                             (error "Invalid scroll spill footer")))))
                     (prior-record ()
                       (let ((offset (query-scroll-spool-previous-offset stream)))
                         (prog1 (query-spill-read-record stream)
                           (file-position stream offset))))
                     (visit (reader)
                       (check-for-interrupts)
                       (let ((row (funcall reader)))
                         (when (eq row +query-spill-eof+) (error "Scroll spool ended early"))
                         row)))
              (let* ((ascending-p (<= start end))
                     (boundary (if ascending-p start (1+ start)))
                     (anchor (query-row-spool-scroll-anchor-index spool))
                     (index (cond ((<= (abs (- boundary anchor)) (min boundary (- count boundary)))
                                   (file-position stream (query-row-spool-scroll-anchor-offset spool))
                                   anchor)
                                  ((<= boundary (- count boundary)) 0)
                                  (t (file-position stream :end) count))))
                (loop repeat (max 0 (- boundary index)) do (visit #'next-record))
                (loop repeat (max 0 (- index boundary))
                      do (check-for-interrupts) (query-scroll-spool-previous-offset stream))
                (loop repeat (1+ (abs (- end start)))
                      do (funcall function (visit (if ascending-p #'next-record #'prior-record))))
                (setf (query-row-spool-scroll-anchor-index spool) (if ascending-p (1+ end) end)
                      (query-row-spool-scroll-anchor-offset spool) (file-position stream))))))
        (let* ((ascending-p (<= start end))
               (rows (query-row-spool-rows spool))
               (first (if ascending-p start (- count start 1))))
          (loop repeat (1+ (abs (- end start)))
                for row in (nthcdr first (if ascending-p (reverse rows) rows))
                do (check-for-interrupts) (funcall function row)))))
  (values))

(defun map-query-row-spool-prefix (spool callback)
  ;; Snapshot the record count and flush an active writer before reading.  Values
  ;; passed to CALLBACK are borrowed; callers retaining them must copy them.
  ;; Unlike map-query-row-spool, this does not require a sealed spool.
  (let ((count (query-row-spool-count spool)))
    (if (query-row-spool-pathname spool)
        (let* ((compact-p (query-row-spool-compact-p spool))
               (buffer (when compact-p (make-query-row-spill-buffer spool))))
          (when (query-row-spool-output-stream spool)
            (finish-output (query-row-spool-output-stream spool)))
          (with-query-temp-input (stream (query-row-spool-pathname spool)
                                         compact-p (query-row-spool-hash-spill-p spool))
            (dotimes (index count)
              (check-for-interrupts)
              (let ((row (if compact-p
                             (read-query-sort-spill-item stream buffer)
                             (query-spill-read-record stream))))
                (when (eq row +query-spill-eof+) (error "Query spool prefix ended early"))
                (when (eq (funcall callback row index) :stop)
                  (return-from map-query-row-spool-prefix :stop))))))
        (loop for row in (reverse (query-row-spool-rows spool))
              for index below count
              do (check-for-interrupts)
                 (when (eq (funcall callback row index) :stop)
                   (return-from map-query-row-spool-prefix :stop))))
    (values)))

(defun map-query-row-spool (spool callback)
  (unless (query-row-spool-sealed-p spool)
    (error "Cannot read an unsealed query row spool"))
  (if (query-row-spool-pathname spool)
      (let* ((compact-p (query-row-spool-compact-p spool))
             (buffer (when compact-p (make-query-row-spill-buffer spool))))
        (with-query-temp-input (stream (query-row-spool-pathname spool)
                                       compact-p (query-row-spool-hash-spill-p spool))
          (loop for index from 0
                for row = (if compact-p
                              (read-query-sort-spill-item stream buffer)
                              (query-spill-read-record stream))
                until (eq row +query-spill-eof+)
                do (when (eq (funcall callback row index) :stop)
                     (return-from map-query-row-spool :stop)))
          (values)))
      (loop for row in (reverse (query-row-spool-rows spool))
            for index from 0
            do (when (eq (funcall callback row index) :stop)
                 (return-from map-query-row-spool :stop))
            finally (return (values)))))

(defstruct (query-match-map (:constructor %make-query-match-map))
  (bytes (make-array 0 :element-type '(unsigned-byte 8)
                       :adjustable t :fill-pointer 0))
  (count 0)
  (memory-limit 1)
  pathname
  hash-spill-p
  io-stream
  (finished-p nil))

(defun make-query-match-map (&optional (memory-limit (effective-query-work-memory-bytes)) hash-spill-p expected-count)
  (let ((limit (max 1 memory-limit)))
    (%make-query-match-map
     :memory-limit limit :hash-spill-p hash-spill-p
     :bytes (make-array (min (or expected-count 0) limit)
                        :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))))

(defun query-match-map-spill (match-map)
  (unless (query-match-map-io-stream match-map)
    (multiple-value-bind (pathname stream) (open-query-temp-io (query-match-map-hash-spill-p match-map))
      (setf (query-match-map-pathname match-map) pathname
            (query-match-map-io-stream match-map) stream)
      (let* ((bytes (query-match-map-bytes match-map))
             (byte-count (length bytes)))
        (query-temp-check-space pathname byte-count)
        (write-sequence bytes stream)
        (query-temp-account-space pathname byte-count stream))
      (setf (query-match-map-bytes match-map)
            (make-array 0 :element-type '(unsigned-byte 8)
                          :adjustable t :fill-pointer 0))))
  match-map)

(defun query-match-map-append (match-map)
  (when (query-match-map-finished-p match-map)
    (error "Cannot append to a finished query match map"))
  (when (and (null (query-match-map-io-stream match-map))
             (>= (fill-pointer (query-match-map-bytes match-map))
                 (query-match-map-memory-limit match-map)))
    (query-match-map-spill match-map))
  (if (query-match-map-io-stream match-map)
      (let* ((stream (query-match-map-io-stream match-map))
             (pathname (query-temp-path-for-stream stream)))
        (query-temp-check-space pathname 1)
        (file-position stream (query-match-map-count match-map))
        (write-byte 0 stream)
        (query-temp-account-space pathname 1 stream))
      (let* ((bytes (query-match-map-bytes match-map))
             (capacity (array-total-size bytes)))
        ;; Keep the backing vector within the limit as well as its filled prefix.
        (when (= (fill-pointer bytes) capacity)
          (setf bytes (adjust-array bytes (min (query-match-map-memory-limit match-map)
                                               (max 1 (* 2 capacity))))
                (query-match-map-bytes match-map) bytes))
        (vector-push 0 bytes)))
  (prog1 (query-match-map-count match-map)
    (incf (query-match-map-count match-map))))

(defun query-match-map-mark (match-map index &optional (value 1))
  (unless (<= 0 index (1- (query-match-map-count match-map)))
    (error "Query match-map index is out of bounds: ~a" index))
  (if (query-match-map-io-stream match-map)
      (progn
        (file-position (query-match-map-io-stream match-map) index)
        (write-byte value (query-match-map-io-stream match-map))
        (charge-statement-resource statement-resource-usage-spill-written-bytes))
      (setf (aref (query-match-map-bytes match-map) index) value))
  (values))

(defun query-match-map-finish (match-map)
  (when (query-match-map-io-stream match-map)
    (finish-output (query-match-map-io-stream match-map)))
  (setf (query-match-map-finished-p match-map) t)
  match-map)

(defun query-match-map-byte (match-map index)
  "Read a cached byte, including while entries are still being appended."
  (unless (<= 0 index (1- (query-match-map-count match-map)))
    (error "Query match-map index is out of bounds: ~a" index))
  (if (query-match-map-io-stream match-map)
      (let ((stream (query-match-map-io-stream match-map)))
        (file-position stream index)
        (prog1 (read-byte stream)
          (charge-statement-resource statement-resource-usage-spill-read-bytes)))
      (aref (query-match-map-bytes match-map) index)))

(defun query-match-map-matched-p (match-map index)
  (unless (query-match-map-finished-p match-map)
    (error "Cannot read an unfinished query match map"))
  (= 1 (query-match-map-byte match-map index)))

(defun close-query-match-map (match-map)
  "Abort the match-map stream; the file scope retains unresolved ownership."
  (when (query-match-map-io-stream match-map)
    (abort-query-temp-stream (query-match-map-io-stream match-map)
                             (query-match-map-pathname match-map))
    (setf (query-match-map-io-stream match-map) nil))
  (values))

(defmacro with-query-match-map
    ((match-map &optional (memory-limit nil memory-limit-p)) &body body)
  `(with-query-spill-resource
       (,match-map make-query-match-map close-query-match-map
                   ,@(when memory-limit-p (list memory-limit)))
     ,@body))
