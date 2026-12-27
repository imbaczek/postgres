;;;; xact-logical-capture.lisp -- Logical capture admission and activation.

(in-package #:pg)

(defun logical-capture-xid-needed-p (xid)
  "Return XID's capture decision, conservatively capturing unknown IDs."
  (sb-thread:with-mutex (*xid-lock*)
    (not (member (gethash xid *logical-capture-xid-modes* :capture)
                 '(:skip :skip-written)))))

(defun wal-refresh-logical-capture-slot-mirror-under-wal-lock (&key (notify t))
  "Publish the live slot count under the established WAL-to-XID lock order."
  (let ((count (wal-logical-valid-slot-count-under-lock)))
    (sb-thread:with-mutex (*xid-lock*)
      (setf *logical-capture-live-slots* count))
    (wal-note-logical-slot-count-under-lock count :notify notify))
  (values))

(defun logical-activation-relation-wait-p (old-xids &optional (backend *backend*))
  "Detect a possible activation wait cycle before publishing logical-info ON.
Return true if an old uncaptured XID is still active and BACKEND owns a reader
or writer registration, build gate, or maintenance gate.  The caller rejects
this case with 55000, even if the old transaction is unrelated; an empty
virtual reader may proceed.  This is not a deadlock detector: C SnapBuildWaitSnapshot
uses XactLockTableWait and the deadlock-aware lock manager."
  (let ((real (and backend (backend-xid backend)))
        (virtual (and backend (backend-virtual-reader-xid backend))))
    (labels ((owned-p (actor)
               (cond ((null actor) nil)
                     ((relation-gate-token-p actor) (owned-p (relation-gate-token-owner actor)))
                     (t (or (eq actor backend) (and real (eql actor real))
                            (and virtual (eql actor virtual)))))))
      (and backend old-xids
           (with-relation-registry ()
             (and (or (loop for users being the hash-values of *relation-readers*
                              thereis (some #'owned-p users))
                      (loop for users being the hash-values of *relation-writers*
                              thereis (some #'owned-p users))
                      (loop for token being the hash-values of *relation-builders*
                              thereis (owned-p token))
                      (loop for token being the hash-values of *relation-maintainers*
                              thereis (owned-p token)))
                  (sb-thread:with-mutex (*xid-lock*)
                    (some (lambda (xid) (member xid *active-xids* :test #'=)) old-xids))))))))

(defun call-with-logical-capture-armed (function &key activation)
  "Arm capture for new XIDs, then drain older uncaptured XIDs before FUNCTION.
An activation publishes provisional logical-info ON before draining old XIDs
and before the durable status record. Keep the arm through FUNCTION and
reconsider deferred disable after release, without holding the XID lock."
  (when (and activation (not (wal-logical-info-activation-p activation)))
    (error "invalid logical activation scope"))
  (let ((token (gensym "LOGICAL-CAPTURE-ARM-")) (old-xids nil)
                                                (registered nil) (finished nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (progn
             (sb-thread:with-mutex (*xid-lock*)
               ;; Ordinary reads use virtual IDs. A clean real XID has no prefix to lose.
               (when (and *backend* (backend-xid *backend*))
                 (let* ((xid (backend-xid *backend*))
                        (mode (gethash xid *logical-capture-xid-modes*)))
                   (case mode
                     (:skip (setf (gethash xid *logical-capture-xid-modes*) :capture))
                     (:capture nil)
                     (otherwise
                      (ereport "25001"
                               "cannot create logical replication slot in transaction that has performed writes")))))
               (setf (gethash token *logical-capture-arming*) t
                     registered t
                     old-xids (loop for xid in *active-xids*
                                    when (member (gethash xid *logical-capture-xid-modes* :capture)
                                                 '(:skip :skip-written))
                                      collect xid)))
             (sb-sys:with-local-interrupts
               ;; A retained schema lease can prevent an old writer from ending.
               (when (and old-xids
                          (or (backend-holds-schema-read-lock-p)
                              *schema-read-lock-held* (backend-holds-schema-write-lock-p)))
                 (ereport "55000" "cannot wait for uncaptured transactions while holding a schema lock"))
               (when (logical-activation-relation-wait-p old-xids)
                 (ereport "55000"
                          "cannot wait for uncaptured transactions while holding relation locks"))
               (when activation
                 ;; Once ON is visible, the WAL commit fence rejects staged
                 ;; partition DDL. Keep the write lock until that handoff.
                 (if (wal-logical-info-activation-slot-name activation)
                     (with-write-lock-if-needed
                       (require-unpartitioned-session "logical replication slot")
                       (wal-logical-info-begin-activation token activation))
                     (wal-logical-info-begin-activation token activation)))
               (dolist (xid old-xids) (wait-for-xid xid))
               (multiple-value-prog1 (funcall function) (setf finished t))))
        (when registered
          (unwind-protect
               (when activation (wal-logical-info-end-activation token (not finished)))
            (sb-thread:with-mutex (*xid-lock*)
              (remhash token *logical-capture-arming*))
            (wal-request-logical-disable-after-arm)))))))

(declaim (ftype function running-xacts-check-state))
