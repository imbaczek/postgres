;;;; xact-relation-locks.lisp -- Relation readers, writers, and concurrent index admission.

(in-package #:pg)

(defun relation-lock-owner-xid (xid &optional (backend *backend*))
  "Use BACKEND's virtual reader identity for its relation locks when present.
NIL denotes the current owner for DDL when BACKEND has a virtual ID; otherwise
it passes through.  Only the backend's own IDs are matched, and foreign IDs pass
through.  The virtual owner stays stable after real XID assignment and is not
used for MVCC or capture maps."
  (if (and backend (backend-virtual-reader-xid backend)
           (or (null xid) (eql xid (backend-xid backend))
               (eql xid (backend-virtual-reader-xid backend))))
      (backend-virtual-reader-xid backend)
      xid))

(defun relation-build-group-has-user-p (token xid writers-p readers-p)
  (let ((group (gethash token *relation-build-groups*)))
    (and group
         (some (lambda (relfilenode)
                 (or (and writers-p
                          (member xid (gethash relfilenode *relation-writers*)
                                  :test #'=))
                     (and readers-p
                          (member xid (gethash relfilenode *relation-readers*)
                                  :test #'=))))
               (first group)))))

(defun relation-writer-admissible-p (relfilenode xid)
  (let* ((token (gethash relfilenode *relation-builders*))
         (group (gethash token *relation-build-groups*)))
    (or (null token)
        (member xid (gethash relfilenode *relation-writers*) :test #'=)
        (relation-build-group-has-user-p token xid t (and group (second group))))))

(defun logical-note-xid-mutation-needs-capture-p (xid)
  "Record the first row or transactional utility change and return capture mode."
  (sb-thread:with-mutex (*xid-lock*)
    (case (gethash xid *logical-capture-xid-modes*)
      ((:skip :skip-written)
       (setf (gethash xid *logical-capture-xid-modes*) :skip-written)
       nil)
      (otherwise
       (setf (gethash xid *logical-capture-xid-modes*) :capture-written)
       t))))

(defun transaction-relation-access-held-p (relfilenode &optional write-p)
  "Check whether the current transaction already holds the requested mode."
  (when *backend*
    (let ((owner (relation-lock-owner-xid (backend-xid *backend*))))
      (when owner
        (with-relation-registry ()
          (member owner (gethash relfilenode (if write-p *relation-writers* *relation-readers*))
                  :test #'eql))))))

(defun register-relation-accesses (write-relfilenodes read-relfilenodes xid &optional before-grant)
  "Admit a mutation and all subquery reads atomically.
A write covers admission for an overlapping read, but ownership records both modes.
Check the full quota before granting. Reserve capacity before waiting for a gate.
Mutation capture uses the real XID. Gates and quotas use the canonical owner.
BEFORE-GRANT may unwind a stale plan before any ownership change. It runs
inside the registry and must never wait, enter the catalog or take locks."
  (declare (dynamic-extent before-grant))
  (let ((*relation-acquisition-deadlock-check-at* :unarmed))
    (when (and write-relfilenodes *backend* (eql xid (backend-xid *backend*)))
      (logical-note-xid-mutation-needs-capture-p xid))
    (let ((owner (relation-lock-owner-xid xid))
          (new-access-p nil))
      (labels ((owned-p (nodes owners)
                 (every (lambda (node) (member owner (gethash node owners) :test #'=)) nodes))
               (register (nodes owners)
                 (dolist (node nodes)
                   (unless (member owner (gethash node owners) :test #'=)
                     (push owner (gethash node owners))
                     (setf new-access-p t))))
               (reader-ready-p (node writes)
                 (or (relation-reader-admissible-p node owner)
                     (member node writes :test #'=)))
               (grant (writes reads request)
                 (when (and (every (lambda (node) (relation-writer-admissible-p node owner)) writes)
                            (every (lambda (node) (reader-ready-p node writes)) reads))
                   (when before-grant (funcall before-grant))
                   ;; Transfer a reservation to ownership without an interrupt gap;
                   ;; immediate grants likewise check quota before publishing ownership.
                   (sb-sys:without-interrupts
                     (if request
                         (remhash request *relation-resource-requests*)
                         (relation-resource-check-under-lock
                          (if reads (append writes reads) writes) owner))
                     (register writes *relation-writers*)
                     (register reads *relation-readers*))
                   t)))
        ;; Repeated access costs no quota. For an immediate grant the caller's
        ;; lists suffice. Only a waiter needs a private ordered set of blockers.
        (unless (with-relation-registry (:brief t)
                  (or (and (owned-p write-relfilenodes *relation-writers*)
                           (owned-p read-relfilenodes *relation-readers*))
                      (grant write-relfilenodes read-relfilenodes nil)))
          (let ((writes (sort (delete-duplicates (copy-list write-relfilenodes) :test #'=) #'<))
                (reads (sort (delete-duplicates (copy-list read-relfilenodes) :test #'=) #'<)))
            (call-with-relation-resource-request
             (append writes reads) (make-relation-gate-token owner)
             (lambda (request)
               (with-relation-registry ()
                 (loop until (grant writes reads request)
                       do (wait-for-relation-dependencies
                           (nconc (loop for node in writes
                                        unless (relation-writer-admissible-p node owner)
                                          collect (gethash node *relation-builders*))
                                  (loop for node in reads
                                        unless (reader-ready-p node writes)
                                          collect (gethash node *relation-reader-blockers*)))))))))))
      (when new-access-p
        (accept-relation-catalog-changes))
      (values))))

(defun register-relation-writer (relfilenode xid)
  "Register XID as a writer, waiting if an index build owns the relation."
  (register-relation-accesses (list relfilenode) nil xid))

(defun relation-reader-admissible-p (relfilenode xid)
  (let ((readers (gethash relfilenode *relation-readers*))
        (token (gethash relfilenode *relation-reader-blockers*)))
    (or (null token)
        (member xid readers :test #'=)
        (member xid (gethash relfilenode *relation-writers*) :test #'=)
        ;; Multi-relation DDL waits for existing users on every member. Let
        ;; those transactions finish their work on the rest of that group.
        (relation-build-group-has-user-p token xid t t))))

(defun register-relation-readers (relfilenodes xid)
  "Register every relation together, waiting without partial ownership."
  (register-relation-accesses nil relfilenodes xid))

(defun register-relation-reader (relfilenode xid)
  "Register XID as a reader, waiting if relation DDL excludes readers."
  (register-relation-readers (list relfilenode) xid))

(defun relation-build-user (relfilenodes own-xid wait-readers-p)
  (some (lambda (relfilenode)
          (or (let ((token (gethash relfilenode *relation-maintainers*)))
                (when token (list :maintenance token)))
              (find-if (lambda (xid)
                         (or (null own-xid) (/= xid own-xid)))
                       (gethash relfilenode *relation-writers*))
              (when wait-readers-p
                (find-if (lambda (xid)
                           (or (null own-xid) (/= xid own-xid)))
                         (gethash relfilenode *relation-readers*)))))
        relfilenodes))

(defmacro with-acquired-relation-locks
    ((relations token acquire-function release-function) &body body)
  "Protect ownership before ACQUIRE-FUNCTION can publish any relation gates.
ACQUIRE-FUNCTION receives a callback accepting the owned relation set and token.
It must call that callback with interrupts disabled as part of publication. Waiting
and BODY remain interruptible; RELEASE-FUNCTION runs after every exit."
  (let ((acquire (gensym "ACQUIRE-"))
        (release (gensym "RELEASE-"))
        (owned (gensym "OWNED-"))
        (published-relations (gensym "PUBLISHED-RELATIONS-"))
        (published-token (gensym "PUBLISHED-TOKEN-")))
    `(let ((,relations nil)
           (,token nil)
           (,owned nil)
           (,acquire ,acquire-function)
           (,release ,release-function))
       (declare (ignorable ,relations ,token))
       (unwind-protect
            (progn
              (funcall ,acquire
                       (lambda (,published-relations ,published-token)
                         (setf ,relations ,published-relations
                               ,token ,published-token
                               ,owned t)))
              ,@body)
         (sb-sys:without-interrupts
           (when ,owned
             (funcall ,release ,relations ,token)))))))

(defun transaction-held-relation-lock-p (node backend)
  (some (lambda (entry) (member node (car entry) :test #'=))
        (backend-transaction-relation-gates backend)))

(defun acquire-transaction-relation-locks (nodes)
  "Keep exclusive relation admission gates until this transaction finishes.

Wait for the complete set before registering the transaction as a writer.
Publishing writers while waiting for gates could make competing requests wait
for each other.  Gate ownership and writer registrations are published together
under the relation mutex, with interrupts disabled."
  (let* ((backend *backend*)
         (xid (get-current-xid))
         (relation-xid (relation-lock-owner-xid xid backend))
         (requested (remove-if (lambda (node)
                                 (transaction-held-relation-lock-p node backend))
                               nodes)))
    (when requested
      (logical-note-xid-mutation-needs-capture-p xid)
      (acquire-relation-build-locks
       requested relation-xid t
       (lambda (relations token)
         (push (cons relations token)
               (backend-transaction-relation-gates backend))
         (dolist (node relations)
           (pushnew relation-xid (gethash node *relation-writers*) :test #'=))))))
  (values))

(defun release-transaction-relation-locks (backend &optional checkpoint)
  "Release the backend's gate stack down to a savepoint tail or transaction end."
  (sb-sys:without-interrupts
    (loop for entries = (backend-transaction-relation-gates backend) then (rest entries)
          until (eq entries checkpoint)
          do (unless entries (error "savepoint is outside the relation gate stack"))
             (destructuring-bind (nodes . token) (first entries)
               (release-relation-build-locks nodes token)))
    (setf (backend-transaction-relation-gates backend) checkpoint))
  (values))

(defun acquire-relation-build-locks
    (relfilenodes &optional own-xid wait-readers-p on-acquired)
  "Block new users as one group, then wait for all active users to finish.
Gates already held by this transaction are omitted to avoid waiting on itself.
ON-ACQUIRED publishes cleanup ownership as gates become visible. It is
called under the relation mutex with interrupts disabled. Raw callers retain
responsibility for release after successful return. Without ON-ACQUIRED they
must protect the return-to-owner handoff from interrupts; prefer the scoped macros."
  (setf own-xid (relation-lock-owner-xid own-xid))
  (let ((relfilenodes (sort (remove-duplicates (remove-if
                                                (lambda (node)
                                                  (and *backend*
                                                       (transaction-held-relation-lock-p node *backend*)))
                                                (copy-list relfilenodes)) :test #'=)
                            #'<))
        (token (make-relation-gate-token (or own-xid *backend*)))
        (published nil)
        (completed nil)
        (*relation-acquisition-deadlock-check-at* :unarmed))
    (when (null relfilenodes)
      (return-from acquire-relation-build-locks nil))
    (call-with-relation-resource-request
     relfilenodes token
     (lambda (request)
       (unwind-protect
            (progn
              (with-relation-registry ()
                (loop for blockers = (loop for node in relfilenodes
                                           for token = (relation-build-admission-blocker node)
                                           when token collect token)
                      while blockers do (wait-for-relation-dependencies blockers))
                (sb-sys:without-interrupts
                  (remhash request *relation-resource-requests*)
                  ;; Own the complete set before any partial map update can fail.
                  (setf published t)
                  (setf (gethash token *relation-build-groups*)
                        (list relfilenodes wait-readers-p))
                  (dolist (relfilenode relfilenodes)
                    (setf (gethash relfilenode *relation-builders*) token)
                    (when wait-readers-p
                      (setf (gethash relfilenode *relation-reader-blockers*) token)))
                  (when on-acquired (funcall on-acquired relfilenodes token))))
              (loop
                (let ((user (with-relation-registry ()
                              (relation-build-user relfilenodes own-xid
                                                   wait-readers-p))))
                  (unless user (return))
                  (if (and (consp user) (eq (first user) :maintenance))
                      (with-relation-registry ()
                        (wait-for-relation-dependencies (list (second user))))
                      (wait-for-xid user))))
              (setf completed t)
              token)
         ;; Also protect unscoped callers and non-error exits during acquisition.
         ;; Release is token-checked and idempotent if the outer scope also owns it.
         (when (and published (not completed))
           (sb-sys:without-interrupts
             (release-relation-build-locks relfilenodes token))))))))

(defun release-relation-build-locks (relfilenodes token)
  (with-relation-registry ()
    (dolist (relfilenode relfilenodes)
      (when (eq (gethash relfilenode *relation-builders*) token)
        (remhash relfilenode *relation-builders*)
        (when (eq (gethash relfilenode *relation-reader-blockers*) token)
          (remhash relfilenode *relation-reader-blockers*))))
    (when token
      (remhash token *relation-build-groups*))
    (notify-relation-waiters))
  (values))

(defun acquire-relation-build-lock
    (relfilenode &optional own-xid wait-readers-p on-acquired)
  (acquire-relation-build-locks (list relfilenode) own-xid wait-readers-p on-acquired))

(defun release-relation-build-lock (relfilenode token)
  (release-relation-build-locks (list relfilenode) token))

(defmacro with-relation-build-lock ((relfilenode &optional wait-readers-p) &body body)
  `(with-relation-build-locks ((list ,relfilenode) ,wait-readers-p)
     ,@body))

(defmacro with-relation-build-locks ((relfilenodes &optional wait-readers-p) &body body)
  "Acquire relation build gates as one group and release them on exit."
  (let ((requested (gensym "REQUESTED-"))
        (rels (gensym "RELATIONS-"))
        (xid (gensym "OWN-XID-"))
        (token (gensym "BUILD-TOKEN-"))
        (wait (gensym "WAIT-READERS-")))
    `(let* ((,requested ,relfilenodes)
            (,xid (and *backend* (backend-xid *backend*)))
            (,wait ,wait-readers-p))
       (with-acquired-relation-locks
           (,rels ,token
                  (lambda (publish)
                    (acquire-relation-build-locks ,requested ,xid ,wait publish))
                  #'release-relation-build-locks)
         ,@body))))

(defun acquire-relation-maintenance-locks (relfilenodes &optional on-acquired kind (wait-p t))
  "Serialize VACUUM on relations while allowing registered DML to proceed.
ON-ACQUIRED publishes cleanup ownership atomically with the maintenance gates.
When WAIT-P is false, return NIL on conflict without acquiring any gates.
Without it raw callers must protect the return-to-owner handoff from interrupts;
prefer WITH-RELATION-MAINTENANCE-LOCKS."
  (let ((*relation-acquisition-deadlock-check-at* :unarmed))
    (let ((relfilenodes (sort (remove-duplicates (copy-list relfilenodes) :test #'=)
                              #'<))
          (token (make-relation-gate-token *backend* kind))
          (published nil)
          (completed nil))
      (when (null relfilenodes)
        (return-from acquire-relation-maintenance-locks nil))
      (call-with-relation-resource-request
       relfilenodes token
       (lambda (request)
         (unwind-protect
              (progn
                (with-relation-registry ()
                  (loop
                    (unless (loop for node in relfilenodes
                                    thereis (relation-maintenance-admission-blocker node))
                      (sb-sys:without-interrupts
                        (remhash request *relation-resource-requests*)
                        (setf published t)
                        (dolist (relfilenode relfilenodes)
                          (setf (gethash relfilenode *relation-maintainers*) token))
                        (when on-acquired (funcall on-acquired relfilenodes token)))
                      (return))
                    (unless wait-p (return-from acquire-relation-maintenance-locks nil))
                    (wait-for-relation-dependencies
                     (loop for node in relfilenodes
                           for token = (relation-maintenance-admission-blocker node)
                           when token collect token))))
                (setf completed t)
                (values relfilenodes token))
           (when (and published (not completed))
             (sb-sys:without-interrupts
               (release-relation-maintenance-locks relfilenodes token)))))))))

(defun release-relation-maintenance-locks (relfilenodes token)
  (with-relation-registry ()
    (dolist (relfilenode relfilenodes)
      (when (eq (gethash relfilenode *relation-maintainers*) token)
        (remhash relfilenode *relation-maintainers*)))
    (notify-relation-waiters))
  (values))

(defun acquire-relation-maintenance-lock (relfilenode &optional on-acquired)
  "Serialize VACUUM on one relation while allowing registered DML to proceed."
  (multiple-value-bind (relfilenodes token)
      (acquire-relation-maintenance-locks (list relfilenode) on-acquired)
    (declare (ignore relfilenodes))
    token))

(defun release-relation-maintenance-lock (relfilenode token)
  (release-relation-maintenance-locks (list relfilenode) token))

(defmacro with-relation-maintenance-locks
    ((relfilenodes &key kind skip-busy-p (token (gensym "MAINTENANCE-TOKEN-"))) &body body)
  "Own the requested gates through BODY. Conditional acquisition returns
:BUSY on conflict. TOKEN names the exact gate for cooperative cancellation."
  (let ((requested (gensym "REQUESTED-"))
        (rels (gensym "RELATIONS-"))
        (publish (gensym "PUBLISH-")))
    `(let ((,requested ,relfilenodes))
       (with-acquired-relation-locks
           (,rels ,token
                  (lambda (,publish)
                    (acquire-relation-maintenance-locks ,requested ,publish ,kind (not ,skip-busy-p)))
                  #'release-relation-maintenance-locks)
         (if (or ,rels (null ,requested))
             (locally ,@body)
             :busy)))))

(defmacro with-relation-maintenance-lock ((relfilenode) &body body)
  `(with-relation-maintenance-locks ((list ,relfilenode))
     ,@body))

(defvar *referenced-key-grants* (make-hash-table :test #'equalp)
  "Referenced index OID and canonical B-tree key to XID grants under the relation mutex.")

(defvar *referenced-keys-by-xid* (make-hash-table :test #'eql)
  "Reverse ownership for release after CLOG publication, under the relation mutex.")

(defun referenced-key-wait-owner-xid (dependency)
  "Resolve this edge only while the exact grant still conflicts."
  (let* ((xid (referenced-key-wait-xid dependency))
         (grant (assoc xid (gethash (referenced-key-wait-identity dependency) *referenced-key-grants*)
                       :test #'=)))
    (when (and grant (or (referenced-key-wait-exclusive-p dependency)
                         (eq (cdr grant) :exclusive)))
      xid)))

(defun referenced-key-grant-checkpoint (xid)
  "Snapshot the mode of each grant the transaction held at a savepoint."
  (with-relation-registry ()
    (loop for identity in (gethash xid *referenced-keys-by-xid*)
          collect (cons identity (cdr (assoc xid (gethash identity *referenced-key-grants*) :test #'=))))))

(defun restore-referenced-key-grants (xid checkpoint)
  "Release younger grants and undo upgrades while retaining ancestor ownership."
  (with-relation-registry ()
    (sb-sys:without-interrupts
      (setf (gethash xid *referenced-keys-by-xid*)
            (loop for identity in (gethash xid *referenced-keys-by-xid*)
                  for grants = (gethash identity *referenced-key-grants*)
                  for saved = (assoc identity checkpoint :test #'equalp)
                  if saved
                    do (setf (cdr (assoc xid grants :test #'=)) (cdr saved))
                    and collect identity
                  else do (let ((remaining (remove xid grants :key #'car :test #'=)))
                            (if remaining
                                (setf (gethash identity *referenced-key-grants*) remaining)
                                (remhash identity *referenced-key-grants*)))))
      (unless (gethash xid *referenced-keys-by-xid*)
        (remhash xid *referenced-keys-by-xid*))
      (notify-relation-waiters)))
  (values))

(defstruct foreign-key-savepoint-state
  (checks nil :read-only t)
  (modes nil :read-only t)
  (grants nil :read-only t))

(defun capture-savepoint-relation-access (backend)
  (let ((owner (relation-lock-owner-xid (backend-xid backend) backend)))
    (flet ((owned-relations (table)
             (loop for node being the hash-keys in table using (hash-value owners)
                   when (member owner owners :test #'=) collect node)))
      (multiple-value-bind (readers writers)
          (when owner
            (with-relation-registry ()
              (values (owned-relations *relation-readers*)
                      (owned-relations *relation-writers*))))
        (list readers writers (backend-virtual-relation-reads backend)
              (backend-transaction-relation-gates backend))))))

(defun restore-savepoint-relation-access (backend checkpoint)
  (setf (backend-virtual-relation-reads backend) (third checkpoint))
  (let ((owner (relation-lock-owner-xid (backend-xid backend) backend)))
    (when owner
      (with-relation-registry ()
        (loop for table in (list *relation-readers* *relation-writers*)
              for keep in (list (first checkpoint) (second checkpoint))
              do (maphash (lambda (node owners)
                            (when (and (member owner owners :test #'=)
                                       (not (member node keep :test #'=)))
                              (let ((remaining (remove owner owners :test #'=)))
                                (if remaining
                                    (setf (gethash node table) remaining)
                                    (remhash node table)))))
                          table))
        (notify-relation-waiters))))
  ;; Keep admission closed until the rolled-back registrations are gone.
  (release-transaction-relation-locks backend (fourth checkpoint)))

(defstruct analyze-counters
  "Cumulative analysis statistics follow the table across heap rewrites."
  (changes 0)
  ;; Runtime watermark: committed changes acknowledged by completed ANALYZE.
  ;; Keeping it with the counters lets a delayed catalog batch leave later DML
  ;; pending, even when another ANALYZE has already advanced the baseline.
  (analyzed-through 0)
  (count 0)
  last
  (total-ms 0)
  (auto-count 0)
  last-auto
  (total-auto-ms 0))

(defstruct maintenance-counters
  (inserted 0)
  (dead 0)
  (live-delta 0)
  (analyze (make-analyze-counters))
  (analyze-retry-at 0)
  force-analyze-target
  (vacuum-revision 0)
  (survey-next-block 0))

(defvar *maintenance-counters* (make-hash-table :test #'eql))
(defvar *maintenance-counters-lock* (sb-thread:make-mutex :name "maintenance counters"))

(defvar *maintenance-statement-writes* nil
  "When bound to a non-NIL marker, tally published heap versions for one DML statement.")

(defun maintenance-statement-write-entry (node replacement)
  (find-if (lambda (entry)
             (and (eql node (first entry)) (eq replacement (second entry))))
           (rest *maintenance-statement-writes*)))

(defun note-maintenance-heap-publish (node count)
  (when (and *maintenance-statement-writes* *backend* (backend-xid *backend*))
    (let* ((replacement (current-relation-replacement node :main))
           (entry (maintenance-statement-write-entry node replacement)))
      (if entry
          (incf (third entry) count)
          (push (list node replacement count) (rest *maintenance-statement-writes*))))))

(defstruct dml-scratch
  "Private to one frontend loop. Only retired, unborrowed pages and cleared
batch maps survive statement cleanup. The write journal is statement-local."
  (pages (make-array 2 :fill-pointer 0 :initial-element nil) :read-only t)
  (batch-maps (cons nil nil) :read-only t))

(defvar *session-dml-scratch* nil)

(defmacro with-wal-write-scratch (&body body)
  "Reuse retired pages and cleared WAL batch maps across a sequence of writes.
Keep nested overrides and give callers outside a frontend their own scratch."
  (let ((scratch (gensym "SCRATCH")))
    `(let* ((,scratch (or *session-dml-scratch* (make-dml-scratch)))
            (*wal-dirty-page-recycle-pool*
              (or *wal-dirty-page-recycle-pool* (dml-scratch-pages ,scratch)))
            (*wal-page-batch-scratch*
              (or *wal-page-batch-scratch* (dml-scratch-batch-maps ,scratch))))
       ,@body)))

(defun call-with-maintenance-statement (function)
  "Journal partial heap writes on unwind before the transaction or savepoint aborts."
  (with-wal-write-scratch
    (let ((*maintenance-statement-writes* (list t))
          (completed-p nil))
      (unwind-protect
           (multiple-value-prog1 (funcall function) (setf completed-p t))
        (when (and (not completed-p) *backend* (backend-xid *backend*))
          (loop for (node replacement count) in (rest *maintenance-statement-writes*)
                when (plusp count)
                  do (push (list node count 0 0 replacement)
                           (backend-maintenance-changes *backend*))))))))

(defun note-maintenance-changes (relfilenode inserted updated deleted)
  "Record completed foreground data changes in the current transaction."
  (when (and *backend* (backend-xid *backend*) (plusp (+ inserted updated deleted)))
    (sb-sys:without-interrupts
      (let* ((replacement (current-relation-replacement relfilenode :main))
             (entry (maintenance-statement-write-entry relfilenode replacement)))
        (push (list relfilenode inserted updated deleted replacement)
              (backend-maintenance-changes *backend*))
        (when entry (decf (third entry) (+ inserted updated)))))))

(defun analyze-rewrite-history (source)
  "Capture the old heap's committed statistics and this transaction's changes
separately. A later TRUNCATE discards only the latter. The rewrite already
owns exclusive admission on SOURCE, and savepoint rollback drops this record."
  (let ((changes 0))
    (loop for (node inserted updated deleted nil history) in (backend-maintenance-changes *backend*)
          when (eql node source)
            do (cond (inserted (incf changes (+ inserted updated deleted)))
                     (history (return-from analyze-rewrite-history
                                (cons (car history) (+ changes (cdr history)))))
                     (t (return))))
    (sb-thread:with-mutex (*maintenance-counters-lock*)
      (let ((entry (gethash source *maintenance-counters*)))
        (cons (if entry
                  (maintenance-counters-analyze entry)
                  (make-analyze-counters))
              changes)))))

(defun staged-analyze-counters (node)
  "Return the committed counters inherited by a provisional heap. The creating
transaction can see its new storage, but its own changes are still pending."
  (when (and *backend* (backend-catalog-transaction *backend*))
    (loop for (target nil nil nil nil history) in (backend-maintenance-changes *backend*)
          when (and (eql target node) history)
            return (car history))))

(defun note-maintenance-storage-reset (relfilenode &key retired-p rewrite-from truncate-p)
  "Journal the new storage identity and any history inherited from a heap rewrite."
  (let ((history
          (cond (rewrite-from (analyze-rewrite-history rewrite-from))
                (truncate-p
                 (let ((prior (staged-analyze-counters relfilenode)))
                   (when prior (cons prior 0)))))))
    (push (list relfilenode nil nil nil
                (if retired-p :retired (current-relation-replacement relfilenode :main))
                history)
          (backend-maintenance-changes *backend*))))

(defun ensure-maintenance-counters-under-lock (node)
  (or (gethash node *maintenance-counters*)
      (setf (gethash node *maintenance-counters*) (make-maintenance-counters))))

(defun reset-maintenance-heap-under-lock (node &key (previous node) history)
  "Reset physical tallies on TRUNCATE or rewrite. A staged rewrite journals
the committed counters and surviving changes. FULL transfers them directly."
  (let* ((old (gethash previous *maintenance-counters*))
         (stats (cond (history (copy-analyze-counters (car history)))
                      (old (maintenance-counters-analyze old))
                      (t (make-analyze-counters)))))
    (when history (incf (analyze-counters-changes stats) (cdr history)))
    (setf (gethash node *maintenance-counters*)
          (make-maintenance-counters :analyze stats :survey-next-block :complete))
    (unless (eql previous node)
      (remhash previous *maintenance-counters*))))

(defun capture-analyze-report-watermark (node)
  "Capture the committed DML watermark and completion time for a deferred report."
  (sb-thread:with-mutex (*maintenance-counters-lock*)
    (let* ((entry (ensure-maintenance-counters-under-lock node))
           (stats (maintenance-counters-analyze entry)))
      (values (+ (analyze-counters-analyzed-through stats)
                 (analyze-counters-changes stats))
              (postgres-current-timestamp)))))

(defun report-analyze (node automatic-p start &key completed-at through)
  "Report successful analysis without erasing DML committed after its sample.
THROUGH is captured when a deferred catalog target finishes. Its runtime
watermark advances monotonically, so overlapping reports acknowledge each
committed change at most once."
  (sb-thread:with-mutex (*maintenance-counters-lock*)
    (let* ((entry (ensure-maintenance-counters-under-lock node))
           (stats (maintenance-counters-analyze entry))
           (now (or completed-at (postgres-current-timestamp)))
           (baseline (analyze-counters-analyzed-through stats))
           (watermark (or through (+ baseline (analyze-counters-changes stats))))
           (advance (max 0 (- watermark baseline)))
           ;; TimestampDifferenceMilliseconds rounds up and caps at INT_MAX.
           (elapsed (min #x7fffffff (max 0 (ceiling (- now start) 1000)))))
      (decf (analyze-counters-changes stats)
            (min advance (analyze-counters-changes stats)))
      (setf (analyze-counters-analyzed-through stats) (max baseline watermark))
      (if automatic-p
          (progn
            (incf (analyze-counters-auto-count stats))
            (incf (analyze-counters-total-auto-ms stats) elapsed)
            (setf (analyze-counters-last-auto stats)
                  (max now (or (analyze-counters-last-auto stats) now))
                  (maintenance-counters-analyze-retry-at entry) (get-internal-real-time)))
          (progn
            (incf (analyze-counters-count stats))
            (incf (analyze-counters-total-ms stats) elapsed)
            (setf (analyze-counters-last stats)
                  (max now (or (analyze-counters-last stats) now)))))))
  (values))

(defun note-maintenance-created-heaps (heap &optional toast-heap)
  "Mark the recovery survey complete for a newly created table and its TOAST heap.
Preserve existing tallies. The caller holds the catalog write lock until both
heaps have been registered."
  (sb-thread:with-mutex (*maintenance-counters-lock*)
    (dolist (node (list heap toast-heap))
      (when node
        (let ((counters (ensure-maintenance-counters-under-lock node)))
          (setf (maintenance-counters-survey-next-block counters) :complete)))))
  (values))

(defun restore-maintenance-savepoint (backend checkpoint)
  "Treat new physical tuple versions discarded by a savepoint as dead."
  (loop for entries on (backend-maintenance-changes backend)
        until (eq entries checkpoint)
        do (push (first entries) (backend-maintenance-aborted-changes backend)))
  (setf (backend-maintenance-changes backend) checkpoint))

(defun publish-maintenance-changes (backend committed-p)
  "Publish activity for surviving heap versions after CLOG records the outcome."
  (let* ((pending (backend-maintenance-changes backend))
         (discarded (backend-maintenance-aborted-changes backend))
         ;; PENDING is newest first. A second TRUNCATE discards the first replacement.
         (resets (when committed-p
                   (loop with latest = nil
                         for change in pending
                         when (and (null (second change)) (not (assoc (first change) latest)))
                           do (push change latest)
                         finally (return latest)))))
    (when (or pending discarded)
      (sb-thread:with-mutex (*maintenance-counters-lock*)
        (dolist (reset resets)
          (let ((node (first reset)))
            (if (eq (fifth reset) :retired)
                (remhash node *maintenance-counters*)
                (reset-maintenance-heap-under-lock node :history (sixth reset)))))
        (flet ((publish (changes commit-p)
                 (loop for (node inserted updated deleted replacement) in changes
                       when (and inserted
                                 (if committed-p
                                     ;; With no surviving reset, the original heap wins.
                                     (eq replacement (fifth (assoc node resets :test #'eql)))
                                     (null replacement)))
                         do (let ((counters (ensure-maintenance-counters-under-lock node)))
                              (if commit-p
                                  (progn
                                    (incf (analyze-counters-changes (maintenance-counters-analyze counters))
                                          (+ inserted updated deleted))
                                    (incf (maintenance-counters-inserted counters) inserted)
                                    (incf (maintenance-counters-dead counters) (+ updated deleted))
                                    (incf (maintenance-counters-live-delta counters) (- inserted deleted)))
                                  (incf (maintenance-counters-dead counters) (+ inserted updated)))))))
          (publish pending committed-p)
          (publish discarded nil))))
    (setf (backend-maintenance-changes backend) nil
          (backend-maintenance-aborted-changes backend) nil)))

(defstruct backend-savepoint
  name portal-checkpoint relation-access-checkpoint heap-checkpoint foreign-key-state conflict-row-checkpoint
  logical-checkpoint logical-bytes binary-required-database maintenance-checkpoint session-setting-bindings
  catalog-checkpoint role-changes)

(defun capture-backend-savepoint (backend name &optional (checkpoint (make-backend-savepoint)))
  "Fill CHECKPOINT with the backend state needed to roll back a savepoint."
  (setf (backend-savepoint-name checkpoint) name
        (backend-savepoint-catalog-checkpoint checkpoint)
        (capture-catalog-savepoint (backend-catalog-transaction backend))
        (backend-savepoint-role-changes checkpoint) (copy-tree (backend-role-changes backend))
        (backend-savepoint-session-setting-bindings checkpoint) :deferred
        (backend-savepoint-portal-checkpoint checkpoint)
        (when (fboundp 'capture-savepoint-portals)
          (funcall 'capture-savepoint-portals))
        (backend-savepoint-relation-access-checkpoint checkpoint) (capture-savepoint-relation-access backend)
        (backend-savepoint-heap-checkpoint checkpoint) (backend-heap-undo-log backend)
        (backend-savepoint-maintenance-checkpoint checkpoint) (backend-maintenance-changes backend)
        (backend-savepoint-foreign-key-state checkpoint) (capture-foreign-key-savepoint-state backend)
        (backend-savepoint-conflict-row-checkpoint checkpoint) (on-conflict-row-lock-checkpoint (backend-xid backend))
        (backend-savepoint-logical-checkpoint checkpoint)
        (capture-logical-spool-checkpoint (backend-logical-spool backend))
        (backend-savepoint-logical-bytes checkpoint) (backend-logical-change-bytes backend)
        (backend-savepoint-binary-required-database checkpoint)
        (sb-thread:with-mutex (*xid-lock*)
          (gethash (backend-xid backend) *logical-binary-required-xids*)))
  checkpoint)

(defun restore-backend-savepoint-logical-state (backend savepoint)
  (setf (backend-logical-spool backend)
        (restore-logical-spool-checkpoint (backend-logical-spool backend)
                                          (backend-savepoint-logical-checkpoint savepoint))
        (backend-logical-change-bytes backend)
        (backend-savepoint-logical-bytes savepoint))
  (let ((xid (backend-xid backend))
        (database (backend-savepoint-binary-required-database savepoint)))
    (when xid
      (sb-thread:with-mutex (*xid-lock*)
        (if database
            (setf (gethash xid *logical-binary-required-xids*) database)
            (remhash xid *logical-binary-required-xids*)))))
  (values))

(defun capture-foreign-key-savepoint-state (backend)
  "Capture pending checks, timing overrides and referenced-key grants."
  (let* ((xid (backend-xid backend))
         (checks (backend-deferred-foreign-key-checks backend))
         (modes (backend-foreign-key-constraint-modes backend))
         (grants (when xid (referenced-key-grant-checkpoint xid))))
    (if (or checks modes grants)
        (make-foreign-key-savepoint-state :checks checks :modes modes :grants grants)
        ;; Restore still clears state acquired after this empty checkpoint.
        (load-time-value (make-foreign-key-savepoint-state) t))))

(defun restore-foreign-key-savepoint-state (backend state)
  "Restore foreign-key state after the owning subtransaction's writes are undone."
  (sb-sys:without-interrupts
    (setf (backend-deferred-foreign-key-checks backend) (foreign-key-savepoint-state-checks state)
          (backend-foreign-key-constraint-modes backend) (foreign-key-savepoint-state-modes state))
    (when (backend-xid backend)
      (restore-referenced-key-grants (backend-xid backend) (foreign-key-savepoint-state-grants state))))
  (values))

(defun acquire-referenced-key-lock (index-oid key mode)
  "Hold a shared child probe or exclusive parent mutation lock until XID retirement.
Return the XID's grant as an identity for coalescing checks within a statement.
KEY is the packed, canonical B-tree key in the referenced index's column order.
Call before taking heap, B-tree, catalog or WAL write locks."
  (let ((*relation-acquisition-deadlock-check-at* :unarmed))
    (let ((xid (get-current-xid))
          (identity (cons index-oid key))
          (exclusive-p (ecase mode (:shared nil) (:exclusive t))))
      (with-relation-registry ()
        (loop
          (check-for-interrupts)
          (let* ((grants (gethash identity *referenced-key-grants*))
                 (own (assoc xid grants :test #'=))
                 (blockers (loop for (owner . held-mode) in grants
                                 when (and (/= owner xid)
                                           (or exclusive-p (eq held-mode :exclusive)))
                                   collect (make-referenced-key-wait :identity identity
                                                                     :xid owner :exclusive-p exclusive-p))))
            (cond
              ((and own (or (eq (cdr own) :exclusive) (not exclusive-p)))
               (return own))
              (blockers (wait-for-relation-dependencies blockers))
              (t
               (sb-sys:without-interrupts
                 (if own
                     (setf (cdr own) mode)
                     (let ((owned-key (cons index-oid (copy-seq key))))
                       (setf own (cons xid mode))
                       (push owned-key (gethash xid *referenced-keys-by-xid*))
                       (push own (gethash owned-key *referenced-key-grants*))))
                 (return own))))))))))

(defun release-referenced-key-locks-under-relation-lock (xid)
  "Remove all grants before waking waiters or retiring XID from the wait graph."
  (dolist (identity (gethash xid *referenced-keys-by-xid*))
    (let ((remaining (delete xid (gethash identity *referenced-key-grants*) :key #'car :test #'=)))
      (if remaining
          (setf (gethash identity *referenced-key-grants*) remaining)
          (remhash identity *referenced-key-grants*))))
  (remhash xid *referenced-keys-by-xid*)
  (values))

(defun release-relation-writer-xid (xid &optional backend)
  "Release XID's relation accesses and transaction registration.

For a virtual reader, BACKEND identifies the owner and its cached ID is cleared
under the relation lock.  Real XIDs are removed from the active set under the
XID lock.  Relation waiters are notified after the registrations are removed."
  (when (and backend (release-local-relation-reader backend xid))
    (return-from release-relation-writer-xid (values)))
  ;; Hold the relation lock before the XID lock so the relation gate stays
  ;; closed until a real XID is no longer in the active set.
  (with-relation-registry (:brief t)
    (when backend
      (unless (and (eql xid (backend-virtual-reader-xid backend)) (minusp xid))
        (error "virtual reader cleanup identity mismatch"))
      (setf (backend-virtual-reader-xid backend) nil))
    (release-referenced-key-locks-under-relation-lock xid)
    (remhash xid *recovery-reader-xids*)
    ;; Virtual owners never enter the MVCC or WAL registries.
    (unless backend
      (sb-thread:with-mutex (*xid-lock*)
        (setf *active-xids* (delete xid *active-xids* :test #'=))
        (remhash xid *active-xid-backends*)
        ;; WAL snapshot-boundary state shares the XID lock so removal from the
        ;; active set and removal of its retained LSN remain one atomic change.
        (wal-forget-xid-under-xid-lock xid)
        (remhash xid *logical-capture-xid-modes*)
        (remhash xid *logical-binary-required-xids*)))
    (flet ((release (registrations)
             (maphash (lambda (node owners)
                        (let ((remaining (delete xid owners :test #'=)))
                          (cond ((null remaining) (remhash node registrations))
                                ((not (eq remaining owners))
                                 (setf (gethash node registrations) remaining)))))
                      registrations)))
      (release *relation-writers*)
      (release *relation-readers*))
    (notify-relation-waiters))
  (values))

(defvar *on-conflict-row-lock-mutex* (sb-thread:make-mutex :name "pg conflict row locks"))

(defvar *on-conflict-row-locks* (make-hash-table :test #'equal))

(defvar *on-conflict-xid-row-locks* (make-hash-table :test #'eql))

(defun on-conflict-row-lock-owner (relfilenode block offnum xid)
  (sb-thread:with-mutex (*on-conflict-row-lock-mutex*)
    (unless (zerop (hash-table-count *on-conflict-row-locks*))
      (let ((key (list relfilenode block offnum)))
        (declare (dynamic-extent key))
        (let ((owner (gethash key *on-conflict-row-locks*)))
          (when (and owner (/= owner xid))
            (if (xid-active-p owner) owner
                (progn (remhash key *on-conflict-row-locks*) nil))))))))

(defun claim-on-conflict-row-lock (relfilenode block offnum xid)
  ;; Return an active owner to wait for, or record ownership until XID release.
  ;; The caller waits only after dropping the storage locks used for arbitration.
  (sb-thread:with-mutex (*on-conflict-row-lock-mutex*)
    (let* ((key (list relfilenode block offnum))
           (owner (gethash key *on-conflict-row-locks*)))
      (if (and owner (/= owner xid) (xid-active-p owner)) owner
          (progn
            (setf (gethash key *on-conflict-row-locks*) xid)
            (pushnew key (gethash xid *on-conflict-xid-row-locks*) :test #'equal)
            nil)))))

(defun on-conflict-row-lock-checkpoint (xid)
  (sb-thread:with-mutex (*on-conflict-row-lock-mutex*)
    (gethash xid *on-conflict-xid-row-locks*)))

(defun restore-on-conflict-row-locks (xid checkpoint)
  "Discard ON CONFLICT claims made after CHECKPOINT without releasing older claims."
  (when xid
    (sb-thread:with-mutex (*on-conflict-row-lock-mutex*)
      (sb-sys:without-interrupts
        (loop for tail on (gethash xid *on-conflict-xid-row-locks*)
              until (eq tail checkpoint)
              do (when (eql xid (gethash (first tail) *on-conflict-row-locks*))
                   (remhash (first tail) *on-conflict-row-locks*)))
        (if checkpoint
            (setf (gethash xid *on-conflict-xid-row-locks*) checkpoint)
            (remhash xid *on-conflict-xid-row-locks*)))))
  (values))

(defun release-on-conflict-row-locks (xid)
  (sb-thread:with-mutex (*on-conflict-row-lock-mutex*)
    (dolist (key (gethash xid *on-conflict-xid-row-locks*))
      (when (eql xid (gethash key *on-conflict-row-locks*))
        (remhash key *on-conflict-row-locks*)))
    (remhash xid *on-conflict-xid-row-locks*)))

(defun release-xid (xid &optional backend)
  "Release XID and wake transaction waiters after its registrations are gone.

Pass BACKEND when releasing its virtual reader ID."
  (release-relation-writer-xid xid backend)
  (unless backend
    (release-on-conflict-row-locks xid)
    (forget-combo-command-ids xid))
  (values))

(defun xid-active-p (xid)
  (sb-thread:with-mutex (*xid-lock*)
    (and (member xid *active-xids* :test #'=) t)))

(defun relation-user-active-p (xid)
  "Check a virtual reader in its registry or a real XID in the active set."
  (if (minusp xid)
      (with-relation-registry ()
        (relation-user-active-under-lock-p xid))
      (xid-active-p xid)))

(defun relation-user-active-under-lock-p (xid)
  (if (minusp xid)
      (not (null (gethash xid *recovery-reader-xids*)))
      (xid-active-p xid)))

(defun concurrent-index-older-snapshots (reference)
  "Collect current pins whose horizon predates REFERENCE in the same database.
Hold the snapshot lock. Copies retain their horizon, so a pin transferred after
the wait begins still counts. Later snapshots cannot enter the cohort."
  (let ((origin (snapshot-origin reference))
        (database (snapshot-database reference))
        (older nil))
    (maphash (lambda (snapshot owner)
               (declare (ignore owner))
               (when (and (not (snapshot-concurrent-index-safe-p snapshot))
                          (equal database (snapshot-database snapshot))
                          (snapshot-origin snapshot)
                          (< (snapshot-origin snapshot) origin))
                 (push snapshot older)))
             *active-snapshot-set*)
    older))

(defun wait-for-concurrent-index-snapshots (reference)
  "Drain old snapshots before a concurrent index can be scanned."
  (let ((*relation-acquisition-deadlock-check-at* :unarmed))
    (with-relation-registry ()
      (loop for older = (sb-thread:with-mutex (*snapshot-count-lock*)
                          (concurrent-index-older-snapshots reference))
            while older do (wait-for-relation-dependencies older)))))

(defun capture-concurrent-index-snapshot (registration safe-p)
  "Pin a fresh build horizon without waiting on wraparound while holding a gate."
  (let ((*concurrent-index-snapshot-safe-p* safe-p))
    (sb-thread:with-mutex (*xid-wrap-lock*)
      (when (or *xid-wrap-pending* *xid-wrap-failure*)
        (ereport "55000" "transaction ID wraparound interrupted the concurrent index build"))
      (make-snapshot 0 :register registration))))

(defun wait-for-concurrent-index-users (relfilenode &key readers)
  "Wait for a fixed cohort captured after a concurrent index phase commits.
Registrations made after this census cannot prolong the wait."
  (let ((*relation-acquisition-deadlock-check-at* :unarmed))
    (with-relation-registry ()
      (loop with cohort = (if readers
                              (remove-duplicates
                               (append (gethash relfilenode *relation-writers*)
                                       (copy-list (gethash relfilenode *relation-readers*)))
                               :test #'eql)
                              (copy-list (gethash relfilenode *relation-writers*)))
            while (setf cohort
                        (delete-if-not
                         (lambda (xid)
                           (and (or (member xid (gethash relfilenode *relation-writers*))
                                    (and readers (member xid (gethash relfilenode *relation-readers*))))
                                (relation-user-active-under-lock-p xid)))
                         cohort))
            do (wait-for-relation-dependencies cohort)))))

(defun acquire-concurrent-index-writer-fence (node on-acquired)
  (let ((relations (list node)))
    (with-relation-registry ()
      (let ((owner (gethash node *relation-maintainers*)))
        (unless (and owner (eq *backend* (relation-gate-token-owner owner))
                     (eq :concurrent-index (relation-gate-token-kind owner))
                     (not (gethash node *relation-builders*)))
          (error "logical index cutover requires the unblocked online DDL gate"))
        (sb-sys:without-interrupts
          (funcall on-acquired relations owner)
          (setf (gethash node *relation-builders*) owner))))))

(defun call-with-concurrent-index-writer-fence (node function)
  "Drain transactions using the old logical key while retaining heap read access.
The online DDL token becomes a temporary writer blocker. Existing writers may
proceed, and scoped cleanup removes only the writer blocker."
  (with-acquired-relation-locks
      (relations token
                 (lambda (publish) (acquire-concurrent-index-writer-fence node publish))
                 #'release-relation-build-locks)
    (wait-for-concurrent-index-users node)
    (funcall function)))

(defun wait-for-xid (xid &key recheck-on-wakeup-p)
  "Wait without the write lock. Row waiters retain their enclosing deadline."
  (flet ((wait-for-owner ()
           (with-backend-wait-state (*backend* backend-waiting-xid xid)
             (with-relation-registry ()
               (loop with blockers = (list xid)
                     while (relation-user-active-under-lock-p xid)
                     do (wait-for-relation-dependencies blockers)
                        (when recheck-on-wakeup-p (return)))))))
    (if recheck-on-wakeup-p
        (wait-for-owner)
        (let ((*relation-acquisition-deadlock-check-at* :unarmed))
          (wait-for-owner))))
  (values))
