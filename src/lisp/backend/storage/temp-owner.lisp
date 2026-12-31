;;;; Backend quotas, private ownership and cleanup authority for temporary files.

(in-package #:pg)

;; As in PostgreSQL's temp_file_limit, NIL means unlimited. The command line
;; can set a per-query cap; nested spill scopes share one quota.
(defparameter *query-temp-file-limit-bytes* nil
  "Maximum live temporary-file bytes per backend, or NIL for no limit.")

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

(defun query-temp-stream-open-p (stream)
  "Treat an unknown stream state as open for cleanup."
  (handler-case (open-stream-p stream)
    (serious-condition () t)))

(defun query-temp-entry-open-p (entry)
  "Return whether ENTRY still has a stream that may be open."
  (let ((stream (query-temp-stream-entry-stream entry)))
    (and stream (query-temp-stream-open-p stream))))

(defun query-temp-owned-pathnames ()
  "Snapshot the current scope's outstanding deletes, newest first.
Use the registered entries so a resumed scope sees all its earlier files."
  (when *query-temp-cleanup-owner*
    (check-query-temp-owner-domain *query-temp-cleanup-owner*)
    (loop for entry in (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*)
          when (query-temp-stream-entry-delete-p entry)
            collect (query-temp-stream-entry-pathname entry))))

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
