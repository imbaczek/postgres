;;;; Read-only prerequisites for inspecting a stopped primary and its origin.
;;;; These checks do not perform adoption, remote proof, or installation.
(in-package #:pg)

(defun physical-adoption-attempt-path (&optional (directory *pgdata*))
  "Return the fixed local adoption attempt fence path."
  (merge-pathnames "physical-adoption.attempt" directory))

(defun physical-adoption-install-path (&optional (directory *pgdata*))
  (merge-pathnames "physical-adoption.install" directory))

(defun physical-adoption-path-present-p (path)
  (handler-case
      (progn (sb-posix:lstat (namestring path)) t)
    (sb-posix:syscall-error (condition)
      (unless (= sb-posix:enoent (sb-posix:syscall-errno condition))
        (error condition))
      nil)))

(defun physical-adoption-require-absent (path message)
  (when (physical-adoption-path-present-p path) (error message))
  (values))

;; Either fixed follow name fences older owners and startup, regardless of
;; entry type.  The presence check uses lstat; only ENOENT means absence.
;; Presence alone does not authorize reconciliation.

(defun physical-directory-check-reseed-follow-journals (directory)
  (dolist (name '("physical-reseed.follow" "physical-reseed.follow.tmp"))
    (physical-adoption-require-absent
     (merge-pathnames name directory)
     "pending offline reseed follow requires journal reconciliation")))

(defun physical-directory-check-reseed-follow-intent (directory)
  ;; A retirement completion receipt also fences ordinary startup admission.
  (physical-directory-check-reseed-follow-journals directory)
  (physical-adoption-require-absent
   (merge-pathnames "physical-reseed.retired" directory)
   "pending offline reseed follow requires journal reconciliation"))

;; Treat each reserved name as a fence, including temporary names.  This check
;; does not parse a journal or authorize installation.  The install-only variant
;; permits a stopped reseed owner to inspect its attempt, while retaining the
;; installation and follow fences.

(defun physical-directory-check-reseed-install-attempt-intent (directory &key install-only)
  (dolist (name '("physical-reseed.attempt" "physical-reseed.attempt.tmp"
                  "physical-reseed.install" "physical-reseed.install.tmp"))
    (let ((installation (uiop:string-prefix-p "physical-reseed.install" name)))
      (when (or installation (not install-only))
        (physical-adoption-require-absent
         (merge-pathnames name directory)
         (if installation
             "pending offline reseed installation requires journal reconciliation"
             "pending offline reseed requires reconciliation before PID changes"))))))

(defun physical-directory-check-reseed-intent (directory &key install-only)
  (physical-directory-check-reseed-follow-intent directory)
  (physical-directory-check-reseed-install-attempt-intent directory :install-only install-only))

(defun physical-adoption-handoff-path (&optional (directory *pgdata*))
  (merge-pathnames "physical-adoption.handoff" directory))

(defun physical-adoption-follow-path (&optional (directory *pgdata*))
  (merge-pathnames "physical-adoption.follow" directory))

(defun physical-adoption-check-no-install (directory)
  (physical-adoption-require-absent
   (physical-adoption-install-path directory)
   "offline adoption installation requires journal reconciliation")
  (physical-adoption-require-absent
   (physical-adoption-handoff-path directory)
   "offline adoption handoff requires journal reconciliation")
  (physical-adoption-require-absent
   (physical-adoption-follow-path directory)
   "offline adoption follow publication requires journal reconciliation"))

(defun physical-adoption-check-startup ()
  "Refuse startup on any attempt or installation journal entry or inspection error."
  (physical-adoption-check-no-install *pgdata*)
  (physical-adoption-require-absent
   (physical-adoption-attempt-path)
   "pending offline adoption attempt requires reconciliation before startup"))

(defstruct physical-adoption-owner
  "Thread-bound ownership of an existing offline PGDATA and its dedicated lock.
This context is invalid after its enclosing call exits."
  directory device inode lock lock-device lock-inode thread active-p)

(defstruct (physical-patroni-adoption-owner (:include physical-adoption-owner))
  "Offline owner for a stopped primary explicitly requested to become standby.
Only this role may inspect a clean primary carrying a verified standby.signal.")

(defgeneric physical-adoption-check-owner-role (owner)
  (:documentation "Recheck role-specific conditions after the common owner checks."))

(defmethod physical-adoption-check-owner-role ((owner physical-adoption-owner))
  (physical-directory-check-reseed-intent (physical-adoption-owner-directory owner))
  owner)

(defgeneric physical-adoption-owner-extra-root-names (owner)
  (:documentation "Return root entries allowed by this ownership role."))

(defmethod physical-adoption-owner-extra-root-names ((owner physical-adoption-owner))
  nil)

(defmethod physical-adoption-owner-extra-root-names ((owner null))
  nil)

;; The revocation rule below applies to failed held-descriptor or flock checks.
;; The named directory and lock inode must still match the identities saved by
;; the thread-bound owner.  The held descriptor is checked separately for a
;; matching inode and current flock evidence.  An observed loss revokes the
;; owner and stream in a private weak registry, with interrupts deferred while
;; its mutex protects the update.  A previously revoked owner cannot revive by
;; substituting a stream, and that substitution is not itself marked revoked.
;; Check the common thread, root and lock identities.
;; Callers that need role authority must also perform the role check.

(defvar *physical-directory-flock-revocation-state*
  (list (make-hash-table :test #'eq :weakness :key)
        (sb-thread:make-mutex :name "offline owner revocation"))
  "Keep observed flock loss and its mutex across live reloads.")

(destructuring-bind (revoked revocation-lock) *physical-directory-flock-revocation-state*
  (defun physical-directory-check-owner-common (owner)
    (unless (and (physical-adoption-owner-p owner)
                 (physical-adoption-owner-active-p owner)
                 (eq sb-thread:*current-thread* (physical-adoption-owner-thread owner))
                 (open-stream-p (physical-adoption-owner-lock owner)))
      (error "offline adoption no longer owns its data directory"))
    (flet ((check-revocation ()
             (when (sb-sys:without-interrupts
                     (sb-thread:with-mutex (revocation-lock)
                       (when (or (not (physical-adoption-owner-active-p owner))
                                 (gethash owner revoked)
                                 (gethash (physical-adoption-owner-lock owner) revoked))
                         (setf (gethash owner revoked) t
                               (physical-adoption-owner-active-p owner) nil)
                         t)))
               (error "offline adoption lost its exclusive directory lock"))))
      (check-revocation)
      (let* ((directory (physical-adoption-owner-directory owner))
             (stat (sb-posix:lstat (namestring directory)))
             (lock (sb-posix:lstat (namestring (merge-pathnames ".pg_lisp.lock" directory)))))
        (unless (and (sb-posix:s-isdir (sb-posix:stat-mode stat))
                     (= (sb-posix:geteuid) (sb-posix:stat-uid stat))
                     (zerop (logand #o077 (sb-posix:stat-mode stat)))
                     (= (physical-adoption-owner-device owner) (sb-posix:stat-dev stat))
                     (= (physical-adoption-owner-inode owner) (sb-posix:stat-ino stat))
                     (sb-posix:s-isreg (sb-posix:stat-mode lock))
                     (= 1 (sb-posix:stat-nlink lock))
                     (= (sb-posix:geteuid) (sb-posix:stat-uid lock))
                     (= (physical-adoption-owner-lock-device owner) (sb-posix:stat-dev lock))
                     (= (physical-adoption-owner-lock-inode owner) (sb-posix:stat-ino lock)))
          (error "offline adoption data directory or lock inode changed")))
      (sb-sys:without-interrupts
        (unless (sb-sys:with-local-interrupts
                  (handler-case-noninterrupt
                   (let* ((fd (sb-sys:fd-stream-fd (physical-adoption-owner-lock owner)))
                          (held (sb-posix:fstat fd)))
                     (and (= (physical-adoption-owner-lock-device owner) (sb-posix:stat-dev held))
                          (= (physical-adoption-owner-lock-inode owner) (sb-posix:stat-ino held))
                          (physical-file-holds-exclusive-flock-p fd)))
                   (condition nil)))
          (sb-thread:with-mutex (revocation-lock)
            (setf (gethash owner revoked) t
                  (gethash (physical-adoption-owner-lock owner) revoked) t
                  (physical-adoption-owner-active-p owner) nil))
          (error "offline adoption lost its exclusive directory lock")))
      ;; A nested check may have revoked this owner or its lock stream while
      ;; the probe ran, even if the probe itself returned true.
      (check-revocation)
      owner)))

;; Open the owned root and lend its descriptor and scoped path to FUNCTION.
;; Check common ownership before and after the call and close the descriptor
;; on exit.  Role checks remain the caller's responsibility.  This scope can
;; also support a future private initial publisher.

(defun call-with-physical-directory-root (owner function)
  "Call FUNCTION with a checked root descriptor and close it on exit.
Report a close error after normal completion; preserve the original failure
when cleanup also fails."
  (declare (notinline sb-posix:close))
  (physical-directory-check-owner-common owner)
  (let ((fd nil) (completed nil))
    (unwind-protect
         (progn
           (sb-sys:without-interrupts
             (setf fd (physical-backup-open-directory (physical-adoption-owner-directory owner))))
           (let ((stat (sb-posix:fstat fd)))
             (unless (and (= (physical-adoption-owner-device owner) (sb-posix:stat-dev stat))
                          (= (physical-adoption-owner-inode owner) (sb-posix:stat-ino stat)))
               (error "offline directory descriptor does not match its owner")))
           (physical-directory-check-owner-common owner)
           (multiple-value-prog1
               (funcall function fd (physical-image-fd-path fd))
             (physical-directory-check-owner-common owner)
             (setf completed t)))
      (when fd
        (handler-case (sb-posix:close fd)
          (error (condition)
            (if completed (error condition)
                (ignore-errors
                 (report-query-temp-cleanup-failure "offline root descriptor" condition)))))))))

(defun physical-directory-check-owner (owner)
  "Recheck the thread-bound owner, directory and lock inode, then its role.
This common check does not itself authorize clean adoption."
  (physical-directory-check-owner-common owner)
  (physical-adoption-check-owner-role owner))

(defgeneric physical-adoption-check-owner (owner)
  (:documentation "Require an active directory owner authorized for clean adoption."))

(defmethod physical-adoption-check-owner ((owner physical-adoption-owner))
  (physical-directory-check-owner owner))

(defun call-with-physical-adoption-directory-owner
    (directory function &key (constructor #'make-physical-adoption-owner) initial-arguments)
  "Acquire the stable directory lock and revoke the constructed owner on exit.
Construct and check the owner under the lock; its role determines authority."
  (let* ((directory (uiop:ensure-directory-pathname (truename directory)))
         (stat (sb-posix:lstat (namestring directory))))
    (unless (and (sb-posix:s-isdir (sb-posix:stat-mode stat))
                 (= (sb-posix:geteuid) (sb-posix:stat-uid stat))
                 (zerop (logand #o077 (sb-posix:stat-mode stat))))
      (error "offline adoption requires an owned private data directory"))
    (sb-sys:without-interrupts
      (multiple-value-bind (lock size)
          (open-bounded-regular-file (merge-pathnames ".pg_lisp.lock" directory) 0)
        (declare (ignore size))
        (let ((owner nil))
          (unwind-protect
               (let ((locked (sb-posix:fstat (sb-sys:fd-stream-fd lock))))
                 (unless (and (= 1 (sb-posix:stat-nlink locked))
                              (= (sb-posix:geteuid) (sb-posix:stat-uid locked))
                              (port-try-exclusive-file-lock (sb-sys:fd-stream-fd lock)))
                   (error "offline adoption could not own the dedicated PGDATA lock"))
                 (setf owner (apply constructor
                                    :directory directory :device (sb-posix:stat-dev stat)
                                    :inode (sb-posix:stat-ino stat) :lock lock
                                    :lock-device (sb-posix:stat-dev locked)
                                    :lock-inode (sb-posix:stat-ino locked)
                                    :thread sb-thread:*current-thread* :active-p t
                                    (when initial-arguments (funcall initial-arguments directory))))
                 (physical-directory-check-owner owner)
                 (sb-sys:with-local-interrupts (funcall function owner)))
            (when owner (setf (physical-adoption-owner-active-p owner) nil))
            (close lock)))))))

(defun call-with-physical-adoption-owner
    (directory function &key (constructor #'make-physical-adoption-owner))
  "Call FUNCTION with exclusive ownership of an existing private PGDATA lock.
Reject a PID file; invalidate the thread-bound owner and close the lock on exit.
The caller must keep inspected files immutable throughout the operation."
  (call-with-physical-adoption-directory-owner
   directory
   (lambda (owner)
     (when (native-control-optional-bytes
            (merge-pathnames "postmaster.pid" (physical-adoption-owner-directory owner)))
       (error "offline adoption requires a stopped primary without a PID file"))
     (funcall function owner))
   :constructor constructor))

(defun physical-inspect-clean-primary (owner check-owner &key directory allow-controller-signal)
  "Inspect a stopped primary without creating, repairing, or replaying files.
Require DB_SHUTDOWNED and checkpoint = durable endpoint E, then verify the
checkpoint record, resources, catalog identity and allocator capacity. Return
actual next XID separately from the allocator's next value. Mutable facts must
be revalidated before any future installation. Rewind may inspect a stopped
former primary with Patroni's checked standby signal."
  (funcall check-owner owner)
  (let* ((*pgdata* (or directory (physical-adoption-owner-directory owner)))
         (*physical-recovery-state* nil)
         (*physical-recovery-failed-p* nil)
         (*catalog* (load-catalog))
         (capture (native-control-capture))
         (signal-mode (physical-recovery-read-signal-mode)))
    (when (or (second capture)
              (and (or signal-mode (typep owner 'physical-patroni-adoption-owner))
                   (not (and (eq signal-mode :standby)
                             (or (typep owner 'physical-patroni-adoption-owner)
                                 (and allow-controller-signal
                                      (eq (type-of owner) 'physical-reseed-owner)))
                             (not (physical-recovery-signal-found-p "recovery.signal"))
                             (physical-adoption-controller-stage-names))))
              (probe-file (xid-wrap-marker-path)))
      (error "offline adoption requires an ordinary clean primary"))
    (multiple-value-bind (checkpoint durable snapshot insertion checkpoint-timeline namespace metadata)
        (wal-decode-control-line (bytes->string (first capture)))
      (unless (and (typep checkpoint '(integer 1))
                   (= checkpoint durable)
                   (= insertion checkpoint-timeline)
                   (= +db-shutdowned+ (getf metadata :db-state -1))
                   (wal-checkpoint-snapshot-valid-p snapshot)
                   (= insertion (getf snapshot :timeline))
                   (= checkpoint (getf snapshot :end))
                   (or (zerop (getf snapshot :oldest-active-xid))
                       (= (getf snapshot :oldest-active-xid) (getf snapshot :next-xid)))
                   (gethash "postgres" (catalog-databases *catalog*))
                   (eql (getf metadata :system-id) (catalog-system-identifier)))
        (error "offline adoption requires matching clean checkpoint and catalog identity"))
      (let* ((*wal-checkpoint-lsn* checkpoint)
             (*wal-durable-lsn* durable)
             (*wal-checkpoint-snapshot* snapshot)
             (*wal-insert-timeline* insertion)
             (*wal-checkpoint-timeline* checkpoint-timeline)
             (*wal-segment-namespace* namespace)
             (record (wal-read-checkpoint-record (getf snapshot :start) checkpoint))
             (allocation (load-next-xid))
             (history (timeline-read-history insertion)))
        (unless (and (equal snapshot (wal-checkpoint-record-snapshot record))
                     (= allocation (1+ (getf snapshot :xid-reserved-through)))
                     (<= (getf snapshot :next-xid) allocation)
                     (equalp (read-bounded-regular-file (merge-pathnames "PG_VERSION" *pgdata*) 3)
                             (string->bytes (format nil "16~%"))))
          (error "offline adoption checkpoint bytes or allocator capacity differ from control"))
        (physical-recovery-check-checkpoint-resources snapshot metadata)
        (native-control-facts capture)
        (funcall check-owner owner)
        (unless (equalp capture (native-control-capture))
          (error "offline adoption primary control changed during inspection"))
        (list :owner owner :system-id (catalog-system-identifier)
              :cluster-identity (catalog-cluster-identity *catalog*)
              :timeline insertion :namespace namespace :end checkpoint
              :checkpoint-start (getf snapshot :start) :snapshot snapshot :metadata metadata
              :next-xid (getf snapshot :next-xid) :allocation-next-xid allocation
              :history history :capture capture :catalog *catalog*)))))

(defun physical-adoption-inspect-primary (owner)
  (physical-inspect-clean-primary owner #'physical-adoption-check-owner))

(defun physical-adoption-hash-origin-suffix (origin end history &key (namespace :timeline))
  "Extend the origin digest through END using the caller's immutable WAL files.
Bounds and timeline arithmetic are checked here; this alone establishes neither
durability nor authority of ORIGIN. The caller must verify both independently."
  (physical-export-origin-check origin)
  (timeline-check-lineage history)
  (unless (and (typep end '(unsigned-byte 64))
               (<= (physical-export-origin-proven-lsn origin) end)
               (= (physical-export-origin-timeline origin)
                  (timeline-history-entry-timeline (first history))))
    (error "adoption origin suffix differs from its original timeline or endpoint"))
  (let ((digest (physical-export-origin-prefix-digest origin)))
    (multiple-value-bind (cursor files complete)
        (wal-scan-lineage
         (lambda (record owner carrier raw)
           (declare (ignore record owner carrier))
           (setf digest (physical-store-update-digest digest raw)))
         history (physical-export-origin-proven-lsn origin) end
         :namespace namespace :include-raw t)
      (declare (ignore files))
      (unless (and complete (= cursor end))
        (error "adoption origin suffix did not reach the exact endpoint"))
      digest)))

(defun physical-prove-clean-primary-origin (state identity check-owner &key allow-controller-signal)
  "Read the source's durable origin and hash its WAL suffix to clean endpoint E.
Reinspect the primary, require the same system and original timeline, and recheck
control and origin after hashing. Return the proof plist, verified origin
receipt, and its pathname so callers can reread it under the same owner. This
evidence grants no installation or writer authority; mutable facts need
revalidation before a future installation."
  (let* ((owner (getf state :owner))
         (*pgdata* (physical-adoption-owner-directory (funcall check-owner owner)))
         (fresh (physical-inspect-clean-primary owner check-owner
                                                :allow-controller-signal allow-controller-signal)))
    (unless (and (equalp (getf state :capture) (getf fresh :capture))
                 (= (getf state :system-id) (getf fresh :system-id))
                 (= (getf state :allocation-next-xid) (getf fresh :allocation-next-xid)))
      (error "offline adoption primary state changed before its origin proof"))
    (destructuring-bind (system timeline base manifest) identity
      (let* ((key (make-physical-export-origin
                   :system-id system :timeline timeline :base base :manifest-digest manifest
                   :proven-lsn base :prefix-digest #xCBF29CE484222325))
             (path (physical-export-origin-path key))
             (origin (physical-export-origin-read path))
             (end (getf fresh :end)))
        (unless (and (= system (getf fresh :system-id))
                     (= timeline (getf fresh :timeline))
                     (<= (physical-export-origin-proven-lsn origin) end))
          (error "offline adoption origin belongs to another primary or exceeds its clean endpoint"))
        (let ((digest (physical-adoption-hash-origin-suffix
                       origin end (getf fresh :history) :namespace (getf fresh :namespace))))
          (funcall check-owner owner)
          (unless (and (equalp (getf fresh :capture) (native-control-capture))
                       (equalp origin (physical-export-origin-read path)))
            (error "offline adoption origin or primary control changed during proof"))
          (values (list :identity (physical-export-origin-identity origin)
                        :proven-lsn (physical-export-origin-proven-lsn origin)
                        :prefix-digest (physical-export-origin-prefix-digest origin)
                        :end end :end-digest digest)
                  origin path))))))

(defun physical-adoption-prove-primary-origin (state identity)
  (physical-prove-clean-primary-origin state identity #'physical-adoption-check-owner))
