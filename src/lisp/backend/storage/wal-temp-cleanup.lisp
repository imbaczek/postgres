;;;; Store-scoped lifetime and cleanup of primary WAL spools.

(in-package #:pg)

(declaim (special *query-temp-file-limit-bytes*)
         (notinline query-temp-cleanup-domain-identity query-temp-cleanup-domain-lock
                    query-temp-cleanup-owner-domain query-temp-cleanup-owner-state
                    logical-spool-owner logical-spool-closed-p logical-spool-failed-p))

(defvar *wal-temp-cleanup-domain* nil
  "Cleanup authority for primary WAL spools, tied to the WAL lock and store identity.
Publication and shared scratch references still determine each spool's lifetime.")

(defun wal-temp-cleanup-domain-under-lock ()
  "Return this store's domain under the WAL lock; reject stale authority.
An empty previous domain can be replaced after the store incarnation changes."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((domain *wal-temp-cleanup-domain*))
    (when (and domain (not (eq *wal-lock* (query-temp-cleanup-domain-lock domain))))
      (wal-invalid-input "temporary cleanup belongs to another WAL lock"))
    (when (and domain
               (not (eq *wal-storage-incarnation* (query-temp-cleanup-domain-identity domain))))
      (unless (query-temp-cleanup-domain-empty-p domain)
        (wal-invalid-input "temporary cleanup belongs to the previous WAL store"))
      (setf domain nil))
    (or domain
        (setf *wal-temp-cleanup-domain*
              (make-query-temp-cleanup-domain *wal-lock* *wal-storage-incarnation*)))))

(defun call-with-wal-temp-cleanup-domain (function)
  (let ((domain (wal-temp-cleanup-domain-under-lock)))
    (call-with-query-temp-cleanup-domain domain *wal-storage-incarnation* function)))

(defun make-wal-owned-spool ()
  "Create and adopt a private spool before it can be used or published.
The caller must keep allocation, adoption and publication uninterruptible."
  (call-with-wal-temp-cleanup-domain
   (lambda ()
     (let* ((*query-temp-file-limit-bytes* nil)
            (spool (make-logical-spool)))
       (adopt-query-temp-owner-by-domain (logical-spool-owner spool) *wal-temp-cleanup-domain*)
       spool))))

(defun call-with-wal-spool-owner (spool function)
  "Rebind SPOOL's owner under the current WAL domain for later use."
  (call-with-wal-temp-cleanup-domain
   (lambda ()
     (unless (eq *wal-temp-cleanup-domain*
                 (query-temp-cleanup-owner-domain (logical-spool-owner spool)))
       (wal-invalid-input "temporary spool does not belong to this WAL store"))
     (call-with-logical-spool-owner spool function))))

(defun wal-close-owned-spool (spool)
  "Close SPOOL or retry its closed owner's cleanup, requiring resolution."
  (call-with-wal-spool-owner
   spool
   (lambda ()
     (if (logical-spool-closed-p spool)
         (retry-query-temp-owner-cleanup (logical-spool-owner spool))
         (close-logical-spool spool))
     (unless (eq :resolved (query-temp-cleanup-owner-state (logical-spool-owner spool)))
       (error "WAL temporary spool cleanup failed"))))
  (values))

(defun wal-retry-pending-temp-cleanup-under-lock ()
  "Retry WAL temporary cleanup even when WAL is poisoned.
Shutdown calls this before health-checked finalization. It does not settle
pending page publications or CLOG debt."
  (call-with-wal-temp-cleanup-domain
   (lambda () (retry-pending-query-temp-cleanup *wal-temp-cleanup-domain*)))
  (values))

(defun wal-require-no-temp-cleanup-under-lock ()
  "Require the domain to be empty at a storage identity or shutdown boundary.
This is separate from the checks for pending page and CLOG debt."
  (let ((domain (wal-temp-cleanup-domain-under-lock)))
    (unless (query-temp-cleanup-domain-empty-p domain)
      (wal-invalid-input "temporary cleanup prevents WAL storage replacement")))
  (values))
