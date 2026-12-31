;;;; Relation admission, read leases and B-tree mutation generations.

(in-package #:pg)

(defvar *btree-mutation-generations* (make-hash-table :test #'eql))
(defvar *btree-mutation-lock* (sb-thread:make-mutex :name "pg btree mutation generation"))
(defvar *btree-relation-locks* (make-hash-table :test #'eql))
(defvar *btree-relation-lock-map-lock*
  (sb-thread:make-mutex :name "pg btree relation lock map"))

(defstruct btree-relation-lock-state
  node mutex waiters
  (reader-count 0)
  (reader-owners (make-hash-table :test #'eq))
  writer-owner
  (writer-depth 0))

(defun btree-relation-lock (relfilenode)
  (sb-thread:with-mutex (*btree-relation-lock-map-lock*)
    (or (gethash relfilenode *btree-relation-locks*)
        (setf (gethash relfilenode *btree-relation-locks*)
              (make-btree-relation-lock-state
               :node relfilenode
               :mutex (sb-thread:make-mutex
                       :name (format nil "pg btree relation ~a" relfilenode)))))))

(defmacro with-btree-relation-lock ((relfilenode &key stop-requested-p) &body body)
  (let ((relation (gensym "BTREE-RELATION-")))
    `(let ((,relation ,relfilenode))
       (call-with-btree-relation-write-lock
        ,relation (lambda () ,@body)
        ,@(when stop-requested-p (list :stop-requested-p stop-requested-p))))))

(declaim (notinline btree-relation-condition-wait))

(defun btree-relation-condition-wait (state waitqueue)
  (check-for-interrupts)
  (with-backend-wait-state (*backend* backend-activity-wait-event :btree)
    (condition-wait-with-timeout waitqueue (btree-relation-lock-state-mutex state)))
  (check-for-interrupts))

(defstruct btree-read-lease
  "A thread-owned read lease with :NEW, :HELD and :RELEASED states.

A writer-reentrant lease does not add a reader count.  A held or released
lease cannot be acquired again. PINS holds validated rescan buffers
only for the lifetime of a shared read lease."
  lock-state thread (status :new) writer-reentrant-p rescan pins)

(defun btree-read-lease-active-p (lease)
  (eq (btree-read-lease-status lease) :held))

(defvar *btree-read-leases* nil
  "Leases in the enclosing dynamic scopes, including leases released early.
Callers auditing current ownership must select the held leases.")

(defun call-with-btree-state-lock (state function &key cleanup)
  "Run FUNCTION with STATE's mutex and interrupts masked except at waits.
A condition wait can unwind with the mutex released. For cleanup, finish
acquiring the mutex and discharging ownership before reporting a deadline."
  (declare (dynamic-extent function))
  (let ((mutex (btree-relation-lock-state-mutex state))
        (pending nil))
    (sb-sys:without-interrupts
      (if cleanup
          (loop
            (handler-case (return (sb-thread:grab-mutex mutex))
              (sb-ext:timeout (condition) (setf pending condition))))
          (sb-thread:grab-mutex mutex))
      (unwind-protect
           (sb-sys:allow-with-interrupts (funcall function))
        (when (sb-thread:holding-mutex-p mutex)
          (sb-thread:release-mutex mutex))
        (when pending (error pending))))))

(defstruct (btree-waiter (:constructor make-btree-waiter (writer-p)))
  "One contended acquisition. A private waitqueue lets us wake the next
writer or the leading readers without also waking all later writers."
  writer-p
  (waitqueue (sb-thread:make-waitqueue)))

(defun btree-relation-lock-state-waiting-writers (state)
  "Count queued writers for diagnostics under the state mutex.
Derive this from the same list that decides admission so cancellation
cannot leave a separate count behind."
  (count-if #'btree-waiter-writer-p (btree-relation-lock-state-waiters state)))

(defun map-ready-btree-waiters (function state)
  "Visit the first writer or all leading readers under STATE's mutex.
An active writer excludes both. An active reader excludes a head writer.
A wakeup only invites a retry. Each thread claims its own lease."
  (declare (dynamic-extent function))
  (unless (btree-relation-lock-state-writer-owner state)
    (loop for waiter in (btree-relation-lock-state-waiters state)
          for first-p = t then nil
          for writer-p = (btree-waiter-writer-p waiter)
          while (or (not writer-p)
                    (and first-p (zerop (btree-relation-lock-state-reader-count state))))
          do (funcall function waiter)
          until writer-p)))

(defun btree-waiter-ready-p (state waiter)
  (flet ((check-ready (ready)
           (when (eq ready waiter) (return-from btree-waiter-ready-p t))))
    (declare (dynamic-extent #'check-ready))
    (map-ready-btree-waiters #'check-ready state))
  nil)

(defun notify-btree-waiters (state)
  (map-ready-btree-waiters
   (lambda (waiter)
     (sb-thread:condition-notify (btree-waiter-waitqueue waiter)))
   state))

(defun call-with-btree-admission (state writer-p grant &optional stop-requested-p)
  "Call GRANT under the state mutex with writer reentry and actual wait flags.
Keep a contended request linked until its owner claims the lease or leaves.
Claiming and withdrawing the request run together with interrupts masked.
A nested reader can proceed while a writer waits for the outer reader.
STOP-REQUESTED-P runs under the mutex and must not enter this lock."
  (declare (dynamic-extent grant))
  (let ((waiter nil))
    (labels ((withdraw ()
               (when waiter
                 (setf (btree-relation-lock-state-waiters state)
                       (delete waiter (btree-relation-lock-state-waiters state) :test #'eq :count 1)
                       waiter nil)))
             (claim (reentrant waited)
               (sb-sys:without-interrupts
                 (multiple-value-prog1 (funcall grant reentrant waited)
                   (withdraw))))
             (admit ()
               (let* ((thread sb-thread:*current-thread*)
                      (owner (btree-relation-lock-state-writer-owner state))
                      (reading (gethash thread (btree-relation-lock-state-reader-owners state)))
                      (waited nil))
                 (when (eq owner thread)
                   (return-from admit (claim t nil)))
                 (when (and writer-p reading)
                   (error "cannot upgrade a B-tree scan lock to a writer lock"))
                 (when (and (not reading)
                            (or owner (btree-relation-lock-state-waiters state)
                                (and writer-p (plusp (btree-relation-lock-state-reader-count state)))))
                   (let ((entry (list (make-btree-waiter writer-p))))
                     (sb-sys:without-interrupts
                       (setf waiter (first entry)
                             (btree-relation-lock-state-waiters state)
                             (nconc (btree-relation-lock-state-waiters state) entry)))))
                 (loop do (when (and stop-requested-p (funcall stop-requested-p))
                            (return-from admit :stopped))
                       while (and waiter (not (btree-waiter-ready-p state waiter)))
                       do (setf waited t)
                          (btree-relation-condition-wait state (btree-waiter-waitqueue waiter)))
                 (claim nil waited)))
             (abandon ()
               (withdraw)
               (notify-btree-waiters state)))
      (declare (dynamic-extent #'admit #'abandon))
      (unwind-protect
           (call-with-btree-state-lock state #'admit)
        (sb-sys:without-interrupts
          (when waiter
            ;; The wait can unwind without the mutex. A cancelled writer
            ;; between two readers can extend the eligible group.
            (sb-sys:with-deadline (:seconds nil :override t)
              (call-with-btree-state-lock state #'abandon))))))))

(defun acquire-btree-read-lease (lease)
  "Acquire a fresh lease. Return it and whether the caller had to wait."
  (unless (and (eq (btree-read-lease-thread lease) sb-thread:*current-thread*)
               (eq (btree-read-lease-status lease) :new))
    (error "B-tree read lease must be new and owned by this thread"))
  (let ((state (btree-read-lease-lock-state lease))
        (thread (btree-read-lease-thread lease)))
    (flet ((grant (reentrant waited)
             (if reentrant
                 (setf (btree-read-lease-writer-reentrant-p lease) t)
                 (let ((owners (btree-relation-lock-state-reader-owners state)))
                   (incf (gethash thread owners 0))
                   (incf (btree-relation-lock-state-reader-count state))))
             (setf (btree-read-lease-status lease) :held)
             (values lease waited)))
      (declare (dynamic-extent #'grant))
      (call-with-btree-admission state nil #'grant))))

(defun release-btree-read-lease (lease)
  "Release the owner's lease. Repeated release is harmless.

A foreign thread cannot release it.  If a deadline interrupts the mutex wait,
finish removing the reader credit and waking waiters before reporting it."
  (sb-sys:without-interrupts
    (unless (eq (btree-read-lease-thread lease) sb-thread:*current-thread*)
      (error "B-tree read lease belongs to another thread"))
    (let ((pins (btree-read-lease-pins lease)))
      (when pins
        (loop for handle across pins when handle do (buf-release-page handle))
        (setf (btree-read-lease-pins lease) nil)))
    (setf (btree-read-lease-rescan lease) nil)
    (unless (btree-read-lease-active-p lease)
      (setf (btree-read-lease-status lease) :released)
      (return-from release-btree-read-lease nil))
    (let ((state (btree-read-lease-lock-state lease))
          (thread (btree-read-lease-thread lease)))
      (flet ((release ()
               (unless (btree-read-lease-writer-reentrant-p lease)
                 (let* ((owners (btree-relation-lock-state-reader-owners state))
                        (depth (gethash thread owners 0))
                        (count (btree-relation-lock-state-reader-count state)))
                   (unless (and (plusp depth) (plusp count))
                     (error "B-tree read lease ownership mismatch"))
                   (if (= depth 1)
                       (remhash thread owners)
                       (setf (gethash thread owners) (1- depth)))
                   (setf (btree-relation-lock-state-reader-count state) (1- count))
                   (when (and (= count 1) (btree-relation-lock-state-waiters state))
                     (notify-btree-waiters state))))
               (setf (btree-read-lease-status lease) :released)))
        (declare (dynamic-extent #'release))
        (call-with-btree-state-lock state #'release :cleanup t)))
    t))

(defun call-with-btree-relation-read-lease (relfilenode function)
  "Call FUNCTION with a thread-owned lease and release it on every exit.

Install cleanup before acquisition.  Mask interrupts at the cleanup call site
as well as inside release, so repeated FATAL interrupts cannot skip release.
The coarse lease protects traversal in this tree, which has no sibling links."
  (let ((lease (make-btree-read-lease :lock-state (btree-relation-lock relfilenode)
                                      :thread sb-thread:*current-thread*)))
    (unwind-protect
         (progn
           (acquire-btree-read-lease lease)
           (let ((*btree-read-leases* (cons lease *btree-read-leases*)))
             (funcall function lease)))
      (sb-sys:without-interrupts (release-btree-read-lease lease)))))

(defun call-with-btree-relation-read-lock (relfilenode function)
  "Call FUNCTION under a shared lease without exposing the lease token."
  (flet ((run (lease)
           (declare (ignore lease))
           (funcall function)))
    (declare (dynamic-extent #'run))
    (call-with-btree-relation-read-lease relfilenode #'run)))

(defun call-with-btree-relation-write-lock (relfilenode function &key stop-requested-p)
  "Call FUNCTION as the writer, or return :STOPPED before taking ownership.
Reentry adds depth. Only the outermost call records wait and hold time."
  (let ((state (btree-relation-lock relfilenode))
        (writer-held nil))
    (with-lock-observation (writer-acquired writer-releasing :btree-write)
      (flet ((grant (reentrant waited)
               (declare (ignore waited))
               (incf (btree-relation-lock-state-writer-depth state))
               (setf writer-held t)
               (unless reentrant
                 (setf (btree-relation-lock-state-writer-owner state) sb-thread:*current-thread*)
                 (writer-acquired))
               t)
             (release ()
               (when (zerop (decf (btree-relation-lock-state-writer-depth state)))
                 (writer-releasing)
                 (setf (btree-relation-lock-state-writer-owner state) nil)
                 (when (btree-relation-lock-state-waiters state)
                   (notify-btree-waiters state)))))
        (declare (dynamic-extent #'grant #'release))
        (unwind-protect
             (if (eq :stopped (call-with-btree-admission state t #'grant stop-requested-p))
                 :stopped
                 (funcall function))
          (sb-sys:without-interrupts
            (when writer-held
              (call-with-btree-state-lock state #'release :cleanup t))))))))

(defun btree-ordered-relfilenodes (relfilenodes)
  "Return a sorted, duplicate-free copy for read and write lock ordering."
  (if (loop for (node next) on relfilenodes always (or (null next) (< node next)))
      (copy-list relfilenodes)
      (sort (delete-duplicates (copy-list relfilenodes) :test #'eql) #'<)))

(defun call-with-btree-relation-locks (relfilenodes function)
  (let ((relfilenodes (btree-ordered-relfilenodes relfilenodes)))
    (labels ((lock-next (remaining)
               (if (null remaining)
                   (funcall function)
                   (call-with-btree-relation-write-lock
                    (car remaining)
                    (lambda () (lock-next (cdr remaining)))))))
      (lock-next relfilenodes))))

(defmacro with-btree-relation-locks ((relfilenodes) &body body)
  `(call-with-btree-relation-locks ,relfilenodes (lambda () ,@body)))

(defun call-with-btree-relation-read-leases (relfilenodes function)
  "Call FUNCTION with node and lease pairs in descending acquisition order.

The nested scopes retain cleanup ownership even if a lease is released early."
  (let ((nodes (btree-ordered-relfilenodes relfilenodes))
        (leases nil))
    (labels ((lock-next (remaining)
               (if (null remaining)
                   (funcall function leases)
                   (call-with-btree-relation-read-lease
                    (car remaining)
                    (lambda (lease)
                      (push (cons (car remaining) lease) leases)
                      (lock-next (cdr remaining)))))))
      (lock-next nodes))))

(defun call-with-btree-relation-read-locks (relfilenodes function)
  "Hold a shared lease on each relation in writer-compatible lock order."
  (call-with-btree-relation-read-leases
   relfilenodes
   (lambda (leases)
     (declare (ignore leases))
     (funcall function))))

(defmacro with-btree-relation-read-locks ((relfilenodes) &body body)
  `(call-with-btree-relation-read-locks ,relfilenodes (lambda () ,@body)))

(defun btree-mutation-generation (relfilenode)
  "Read the counter VACUUM uses to detect edits beyond its own leaf writes.
An insert can advance it even when the page does not split."
  (sb-thread:with-mutex (*btree-mutation-lock*)
    (gethash relfilenode *btree-mutation-generations* 0)))

(defun btree-record-mutation (relfilenode &optional (count 1))
  (sb-thread:with-mutex (*btree-mutation-lock*)
    (incf (gethash relfilenode *btree-mutation-generations* 0) count)))

(defun btree-forget (relfilenode)
  "Discard mutation generation state after RELFILENODE is permanently deleted."
  (let ((lock-state (btree-relation-lock relfilenode)))
    (call-with-btree-relation-write-lock
     relfilenode
     (lambda ()
       ;; Callers hold the relation DDL gate, so no operation can have fetched
       ;; this state and still be waiting to enter it.
       (sb-thread:with-mutex (*btree-relation-lock-map-lock*)
         (when (eq (gethash relfilenode *btree-relation-locks*) lock-state)
           (remhash relfilenode *btree-relation-locks*)))
       (sb-thread:with-mutex (*btree-mutation-lock*)
         (remhash relfilenode *btree-mutation-generations*)))))
  (values))
