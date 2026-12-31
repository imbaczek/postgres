;;;; Conflict resolution and row deletion under statement snapshots.

(in-package #:pg)

(defun fresh-delete-snapshot (fallback)
  (if *backend*
      (make-snapshot (backend-command-id *backend*))
      fallback))

(defun repeatable-read-conflict-p (xid)
  "Whether XID committed after the current transaction snapshot was taken."
  (let ((snapshot (and *backend*
                       (eq (backend-isolation-level *backend*) :repeatable-read)
                       (backend-transaction-snapshot *backend*))))
    (and snapshot
         (or (>= xid (snapshot-xmax snapshot))
             (member xid (snapshot-xip snapshot) :test #'=)))))

(defun heap-tuple-version-key (tuple)
  ;; A retained statement snapshot prevents TID reuse and thus ABA. UPDATE changes TID;
  ;; aborted xmax changes and VACUUM freezing do not change the row version.
  (list (htup-block tuple) (htup-offnum tuple)))

(defun heap-delete-committed-action (tuple block offnum &optional report-conflicts-p)
  "Classify a committed xmax under the target's page lock before following an UPDATE."
  (let ((updated-p (or (/= (htup-ctid-block tuple) block)
                       (/= (htup-ctid-offnum tuple) offnum))))
    (cond
      ((heap-tuple-moved-partitions-p tuple) :partition-move-conflict)
      ((repeatable-read-conflict-p (htup-xmax tuple))
       (list (if updated-p :serialization-update-conflict :serialization-delete-conflict)
             (htup-xmax tuple)))
      ((and updated-p (not (and *backend* (eq (backend-isolation-level *backend*) :repeatable-read))))
       (list :follow (htup-ctid-block tuple) (htup-ctid-offnum tuple) (htup-xmax tuple)))
      ((and report-conflicts-p (not updated-p)) :concurrent-delete)
      (t :skip))))

(defmacro with-dml-publication-lock ((capture-p) &body body)
  "Serialize a captured change with historic publication membership.
Writer admission freezes CAPTURE-P for this XID. Acquire the catalog writer
lock before any page lock and release both before a transaction wait."
  (let ((thunk (gensym "MUTATE-")))
    `(flet ((,thunk () ,@body))
       (declare (dynamic-extent #',thunk))
       (if ,capture-p (with-write-lock (,thunk)) (,thunk)))))

(defun heap-delete-version-action (tuple xid snapshot expected-xmin report-conflicts-p)
  "Classify the target under its content lock. NIL admits qualification
and a possible claim. The caller has already checked ON CONFLICT owners."
  (let ((xmin (htup-xmin tuple))
        (xmax (htup-xmax tuple)))
    (cond
      ((and expected-xmin (/= xmin expected-xmin)) :skip)
      ((= xmax xid) (list :self-modified tuple))
      ((and (not (zerop xmax)) (xid-active-p xmax)) (list :wait xmax))
      ((and (not (zerop xmax)) (xid-committed-p xmax))
       (heap-delete-committed-action tuple (htup-block tuple) (htup-offnum tuple) report-conflicts-p))
      ((not (heap-tuple-visible-p xmin xmax (htup-cid tuple) snapshot
                                  (and *backend* (backend-xid *backend*)) (htup-infomask tuple)))
       :skip)
      ((and (not (zerop xmax)) (not (xid-aborted-p xmax))) :skip))))

(defun heapam-delete-tid (relfilenode columns block offnum xid cid
                          &optional (matches-p (constantly t)) on-delete
                            outside-lock-recheck-p qualified-tuple before-claim report-conflicts-p claim-snapshot
                            moving-p)
  "Delete the latest qualifying version of TID, waiting for a writer.

Under READ COMMITTED, follow a committed update's ctid chain and evaluate
MATCHES-P against the refreshed row before claiming it. Under REPEATABLE READ,
return a serialization-conflict status when the row changed after the retained
snapshot. Return T, the tuple whose xmax was set, its physical location, and a
status keyword. ON-DELETE runs under the page and publication locks and
returns the sixth value. BEFORE-CLAIM runs outside both locks on the
qualified version, which is rechecked before writing xmax. It requires
OUTSIDE-LOCK-RECHECK-P.
A self-modified row is never claimed twice. Return it to the caller
for a command ID check. REPORT-CONFLICTS-P also distinguishes committed
deletion from a failed qualification of a refreshed target.
CLAIM-SNAPSHOT can carry the visibility horizon already refreshed by a prior
claim while the statement continues to evaluate expressions at its original snapshot.
MOVING-P reads the routing decision of the last successful qualification.
It runs under the page lock and must only read private state."
  ;; QUALIFIED-TUPLE identifies the version checked before page acquisition.
  (when before-claim (assert outside-lock-recheck-p))
  (register-relation-writer relfilenode xid)
  (let ((*relation-acquisition-deadlock-check-at* :unarmed)
        (target-block block)
        (target-offnum offnum)
        (snapshot (or claim-snapshot *current-snapshot*))
        (expected-xmin nil)
        (qualified-version (and qualified-tuple (heap-tuple-version-key qualified-tuple)))
        (prepared-version nil)
        (visited nil))
    (loop
      (when (and visited (gethash (cons target-block target-offnum) visited))
        (ereport "XX001" "heap tuple update chain contains a cycle"))
      (let ((action
              (with-dml-publication-lock (on-delete)
                (with-heap-page-lock (relfilenode target-block)
                  (let* ((tuple (heapam-get-tuple relfilenode target-block target-offnum columns))
                         (owner (on-conflict-row-lock-owner relfilenode target-block target-offnum xid))
                         (decision (cond ((null tuple) :skip)
                                         (owner (list :wait owner))
                                         (t (heap-delete-version-action
                                             tuple xid snapshot expected-xmin report-conflicts-p)))))
                    (cond
                      (decision decision)
                      ((and outside-lock-recheck-p
                            (not (equal qualified-version (heap-tuple-version-key tuple))))
                       (list :qualify tuple))
                      ((and before-claim (not (equal prepared-version qualified-version)))
                       (list :prepare-claim tuple))
                      ((and (or outside-lock-recheck-p (funcall matches-p tuple))
                            (heapam-set-xmax relfilenode target-block target-offnum xid cid
                                             (and moving-p (funcall moving-p))))
                       (list :done tuple (when on-delete (funcall on-delete))))
                      (t :skip)))))))
        (case (if (consp action) (car action) action)
          (:done (return (if on-delete
                             (values t (second action) target-block target-offnum :ok (third action))
                             (values t (second action) target-block target-offnum :ok))))
          (:self-modified
           (return (values nil (second action) target-block target-offnum :self-modified)))
          (:concurrent-delete
           (return (values nil nil nil nil :concurrent-delete)))
          (:skip (return (values nil nil nil nil :skip)))
          (:qualify
           (let ((tuple (second action)))
             (setf qualified-version (heap-tuple-version-key tuple))
             (unless (funcall matches-p tuple)
               (return (if report-conflicts-p
                           (values nil tuple target-block target-offnum :recheck-failed)
                           (values nil nil nil nil :skip))))
             (when before-claim
               (funcall before-claim tuple)
               (setf prepared-version qualified-version))))
          (:prepare-claim
           (funcall before-claim (second action))
           (setf prepared-version qualified-version))
          ((:serialization-update-conflict :serialization-delete-conflict :partition-move-conflict)
           (return (values nil nil nil nil (if (consp action) (car action) action))))
          (:wait
           (wait-for-xid (second action) :recheck-on-wakeup-p t)
           ;; READ COMMITTED rechecks a row after its conflicting writer ends.
           ;; REPEATABLE READ retains its original horizon and reports a write
           ;; conflict if the waited-for transaction committed the row.
           (when (or (null *backend*)
                     (eq (backend-isolation-level *backend*) :read-committed))
             (setf snapshot (fresh-delete-snapshot snapshot))
             (when *backend*
               (setf (backend-snapshot *backend*) snapshot))))
          (:follow
           (unless visited
             (setf visited (make-hash-table :test #'equal)))
           (setf (gethash (cons target-block target-offnum) visited) t)
           (setf target-block (second action)
                 target-offnum (third action)
                 expected-xmin (fourth action)
                 snapshot (fresh-delete-snapshot snapshot))
           (when *backend*
             (setf (backend-snapshot *backend*) snapshot))))))))

(defun heapam-prune-page (relfilenode block)
  "Keep heap TIDs stable until VACUUM can establish a removal horizon."
  (declare (ignore relfilenode block))
  0)
