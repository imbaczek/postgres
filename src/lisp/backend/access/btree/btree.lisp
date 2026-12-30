;;;; btree.lisp -- file-backed unique/duplicate B+tree index.
;;;;
;;;; Page 0 is the meta page, page 1 the initial root (also a leaf).
;;;; Internal pages carry (separator, child) entries where the separator is
;;;; the smallest key in the child subtree; the first entry may have an empty
;;;; separator (minus infinity). Leaf pages carry (key, heap TID) entries.
;;;; Heap visibility guards stale entries until VACUUM removes their TIDs.

(in-package #:pg)

(defconstant +btree-meta-magic+ #x42545245)   ; "BTRE"
(defconstant +btree-vacuum-max-split-retries+ 2)
(defvar *btree-split-generations* (make-hash-table :test #'eql))
(defvar *btree-split-lock* (sb-thread:make-mutex :name "pg btree split generation"))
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

(defun btree-split-generation (relfilenode)
  (sb-thread:with-mutex (*btree-split-lock*)
    (gethash relfilenode *btree-split-generations* 0)))

(defun btree-record-mutation (relfilenode &optional (count 1))
  (sb-thread:with-mutex (*btree-split-lock*)
    (incf (gethash relfilenode *btree-split-generations* 0) count)))

(defun btree-forget (relfilenode)
  "Discard split-generation state after RELFILENODE is permanently deleted."
  (let ((lock-state (btree-relation-lock relfilenode)))
    (call-with-btree-relation-write-lock
     relfilenode
     (lambda ()
       ;; Callers hold the relation DDL gate, so no operation can have fetched
       ;; this state and still be waiting to enter it.
       (sb-thread:with-mutex (*btree-relation-lock-map-lock*)
         (when (eq (gethash relfilenode *btree-relation-locks*) lock-state)
           (remhash relfilenode *btree-relation-locks*)))
       (sb-thread:with-mutex (*btree-split-lock*)
         (remhash relfilenode *btree-split-generations*)))))
  (values))

(defun btree-page-type (page) (aref page +pd-flags-off+))
(defun set-btree-page-type (page type)
  (setf (aref page +pd-flags-off+) type)
  (page-set-u16 page +pd-checksum-off+ 0)
  page)

(defun empty-key ()
  (make-array 0 :element-type '(unsigned-byte 8)))

(defstruct btree-storage-key logical payload return-tuple)

(declaim (inline btree-logical-key))

(defun btree-logical-key (key)
  (if (btree-storage-key-p key) (btree-storage-key-logical key) key))

(defun key-compare (a b)
  (setf a (btree-logical-key a) b (btree-logical-key b))
  (compare-octet-vector-to-span a b 0 (length b)))

(defun key< (a b) (minusp (key-compare a b)))
(defun key= (a b) (zerop (key-compare a b)))

;;; ---- entry encoding ----

(declaim (inline btree-segmented-payload))
(defun btree-segmented-payload (key)
  (when (btree-storage-key-p key) (btree-storage-key-payload key)))

(defconstant +btree-leaf-key-length-mask+ #x1fff)

(defun btree-pack-key (key)
  "Return only the comparison bytes and their length field. Segmented
keys keep their compressed representation through page splits."
  (let* ((segmented (btree-segmented-payload key))
         (payload (or segmented (btree-logical-key key)))
         (size (length payload)))
    (when (> size +btree-leaf-key-length-mask+)
      (ereport "54000" "index entry is too large"))
    (values payload (if segmented (logior #x8000 size) size))))

(defconstant +btree-return-flag+ #x2000)
(defconstant +btree-return-tag+ #x4901)
(defconstant +btree-return-prefix+ (- +heap-tuple-natts-off+ 2)
  "Bytes omitted before the format tag and the heap attribute count.")
(defconstant +btree-return-header-size+ (- (maxalign +size-of-heap-tuple-header+) +btree-return-prefix+))
(defconstant +btree-max-return-item-size+ 2704
  "BTMaxItemSize on an 8 KiB PostgreSQL page, including its heap TID.")

(declaim (inline btree-return-tuple))
(defun btree-return-tuple (key)
  (when (btree-storage-key-p key) (btree-storage-key-return-tuple key)))

(defun btree-key-with-tuple (key tuple)
  "Keep the return image out of logical keys and internal separators.
Each tuple belongs to exactly one TID, even for equal comparison keys."
  (when (> (+ 8 (length (btree-pack-key key)) (length tuple)) +btree-max-return-item-size+)
    (ereport "54000" "index row size exceeds btree maximum ~d" +btree-max-return-item-size+))
  (make-btree-storage-key :logical (btree-logical-key key)
                          :payload (btree-segmented-payload key)
                          :return-tuple tuple))

(defun map-btree-key-segments (entry start end function)
  "Validate segment boundaries and pass each payload's offsets and raw size to FUNCTION."
  (declare (dynamic-extent function))
  (loop with position = start
        while (< position end)
        do (when (> (+ position 9) end) (ereport "XX001" "invalid index key segment"))
           (let* ((flag (aref entry position))
                  (stored (page-u32 entry (+ position 1)))
                  (raw (page-u32 entry (+ position 5)))
                  (payload (+ position 9))
                  (next (+ payload stored)))
             (unless (and (<= next end) (<= raw 1073741819)
                          (or (= flag 1) (and (zerop flag) (= stored raw))))
               (ereport "XX001" "invalid index key segment"))
             (funcall function flag payload next raw)
             (setf position next))))

(defun btree-unpack-key (entry field)
  "Decode a segmented key and retain its original storage for future page rewrites."
  (let* ((segmented-p (logbitp 15 field))
         (length (logand field #x7fff))
         (end (+ 2 length)))
    (when (> end (length entry)) (ereport "XX001" "invalid index key length"))
    (if (not segmented-p)
        (values (subseq entry 2 end) end)
        (let ((first nil)
              (rest nil)
              (size 0))
          (map-btree-key-segments
           entry 2 end
           (lambda (flag start next raw)
             (let ((segment (if (= flag 1)
                                (pglz-decompress entry raw :start start :end next)
                                (subseq entry start next))))
               (incf size raw)
               (if first (push segment rest) (setf first segment)))))
          (let ((logical (cond (rest
                                (let ((out (make-array size :element-type '(unsigned-byte 8))))
                                  (replace out first)
                                  (loop with offset = (length first)
                                        for segment in (nreverse rest)
                                        do (replace out segment :start1 offset)
                                           (incf offset (length segment)))
                                  out))
                               (first first)
                               (t (empty-key)))))
            (values (make-btree-storage-key :logical logical :payload (subseq entry 2 end))
                    end))))))

(defun encode-leaf-entry (key block off &optional destination)
  (multiple-value-bind (payload field) (btree-pack-key key)
    (let* ((klen (length payload))
           (tuple (btree-return-tuple key))
           (size (+ 8 klen (length tuple)))
           (v (if (and destination (= (length destination) size))
                  destination
                  (make-array size :element-type '(unsigned-byte 8)))))
      (page-set-u16 v 0 (if tuple (logior +btree-return-flag+ field) field))
      (when tuple (replace v tuple :start1 (+ 8 klen)))
      (replace v payload :start1 2)
      (page-set-u32 v (+ 2 klen) block)
      (page-set-u16 v (+ 6 klen) off)
      v)))

(defconstant +btree-posting-flag+ #x4000)
(defconstant +btree-max-posting-tids+ 200)

(defstruct btree-leaf-posting key entries count)

(defun btree-leaf-entry-key (entry)
  (if (btree-leaf-posting-p entry) (btree-leaf-posting-key entry) (first entry)))

(defun btree-allocate-posting-item (key count)
  "Prepare a posting header and shared key. Return the item and TID offset."
  (multiple-value-bind (payload field) (btree-pack-key key)
    (let* ((key-end (+ 2 (length payload)))
           (item (make-array (+ key-end (* 6 count)) :element-type '(unsigned-byte 8))))
      (page-set-u16 item 0 (logior +btree-posting-flag+ field))
      (replace item payload :start1 2)
      (values item key-end))))

(defun encode-leaf-posting (posting &optional (count (btree-leaf-posting-count posting)))
  "Encode one shared key followed by the first COUNT ordered six-byte TIDs."
  (multiple-value-bind (item key-end)
      (btree-allocate-posting-item (btree-leaf-posting-key posting) count)
    (loop repeat count for (nil block off) in (btree-leaf-posting-entries posting)
          for position from key-end by 6
          do (page-set-u32 item position block)
             (page-set-u16 item (+ position 4) off))
    item))

(defun btree-posting-span-limit (key-length &optional (space (floor +blcksz+ 6)))
  "Bound a physical posting, including alignment and its line pointer."
  (let ((available (* +maxalign+ (floor (- space +size-of-item-id+) +maxalign+))))
    (min +btree-max-posting-tids+ (floor (- available 2 key-length) 6))))

(defun btree-posting-tid-limit (key)
  (btree-posting-span-limit (length (btree-pack-key key))))

(defun btree-pack-leaf-entries (entries)
  "Compact adjacent byte-identical singletons in the caller's sorted list.
Keep existing postings intact so compaction never enlarges a page.
Bound new postings to roughly one sixth of a page, as in C nbtree
deduplication. Return NIL without modifying ENTRIES if no group fits."
  (flet ((same-singleton-key-p (key entry)
           (and entry (not (btree-leaf-posting-p entry))
                (not (btree-return-tuple key)) (not (btree-return-tuple (first entry)))
                (key= key (first entry)))))
    (loop with changed-p = nil
          for tail on entries
          for entry = (first tail)
          for rest = (rest tail)
          unless (btree-leaf-posting-p entry)
            do (let ((key (first entry)))
                 (when (same-singleton-key-p key (first rest))
                   (let ((limit (btree-posting-tid-limit key)))
                     (when (>= limit 2)
                       (let ((group (list entry))
                             (count 1))
                         (loop while (and (< count limit)
                                          (same-singleton-key-p key (first rest)))
                               do (push (pop rest) group)
                                  (incf count))
                         (setf changed-p t
                               (first tail) (make-btree-leaf-posting
                                             :key key :entries (nreverse group) :count count)
                               (rest tail) rest))))))
          finally (return (when changed-p entries)))))

(defun encode-internal-entry (key child)
  (multiple-value-bind (payload field) (btree-pack-key key)
    (let* ((klen (length payload))
           (v (make-array (+ 2 klen 4) :element-type '(unsigned-byte 8)
                                       :initial-element 0)))
      (page-set-u16 v 0 field)
      (replace v payload :start1 2)
      (page-set-u32 v (+ 2 klen) child)
      v)))

(defun decode-internal-entry (v)
  (multiple-value-bind (key end) (btree-unpack-key v (page-u16 v 0))
    (unless (= (length v) (+ end 4))
      (ereport "XX001" "invalid index internal entry"))
    (cons key (page-u32 v end))))

(defun btree-new-page (internal-p)
  (let ((page (wal-init-private-page)))
    (set-btree-page-type page (if internal-p +btree-page-internal+ +btree-page-leaf+))
    page))

(defun btree-append-entry (page entry internal-p &optional workspace)
  "Append one entry. Bulk leaves carry either an encoded posting or a
packed TID. Reuse WORKSPACE only for singleton encodings after the copy."
  (page-add-item page
                 (cond (internal-p (encode-internal-entry (car entry) (cdr entry)))
                       ((and workspace (vectorp (cdr entry))) (cdr entry))
                       (workspace
                        (let ((tid (cdr entry)))
                          (setf (car workspace)
                                (encode-leaf-entry (car entry) (ash tid -16)
                                                   (ldb (byte 16 0) tid) (car workspace)))))
                       ((btree-leaf-posting-p entry) (encode-leaf-posting entry))
                       (t (encode-leaf-entry (first entry) (second entry) (third entry))))
                 :allow-reuse nil))

(defun btree-page-build (entries internal-p)
  (let ((page (btree-new-page internal-p)))
    (dolist (entry entries page)
      (unless (btree-append-entry page entry internal-p)
        ;; No reader has seen this attempt. Packing or splitting
        ;; can reuse its cleared page on the next build.
        (wal-recycle-retired-dirty-page page t)
        (return nil)))))

(defun leaf-entry-less-p (a b)
  (let ((c (key-compare (first a) (first b))))
    (if (zerop c)
        (or (< (second a) (second b))
            (and (= (second a) (second b))
                 (< (third a) (third b))))
        (minusp c))))

(defun btree-merge-posting-insert (posting entry)
  "Insert into the affected posting, spilling its largest TID if it reaches the size limit."
  (let ((key (btree-leaf-posting-key posting))
        (left nil)
        (right (btree-leaf-posting-entries posting))
        (count (1+ (btree-leaf-posting-count posting))))
    (loop while (and right (leaf-entry-less-p (first right) entry))
          do (push (pop right) left))
    (let ((members (nreconc left (cons entry right))))
      (if (<= count (btree-posting-tid-limit key))
          (list (make-btree-leaf-posting :key key :entries members :count count))
          (list (make-btree-leaf-posting :key key :entries (butlast members) :count (1- count))
                (car (last members)))))))

(defun btree-insert-packed-leaf-entry (entries new-entry)
  "Insert in TID order while preserving the original partition of unaffected postings."
  (let ((prefix nil))
    (loop for tail on entries
          for item = (first tail)
          for members = (when (btree-leaf-posting-p item) (btree-leaf-posting-entries item))
          for first-entry = (if members (first members) item)
          do (when (not (leaf-entry-less-p first-entry new-entry))
               (return-from btree-insert-packed-leaf-entry
                 (nreconc prefix (cons new-entry tail))))
             (when (and members (not (leaf-entry-less-p (car (last members)) new-entry)))
               (return-from btree-insert-packed-leaf-entry
                 (nreconc prefix (nconc (btree-merge-posting-insert item new-entry)
                                        (rest tail)))))
             (push item prefix))
    (nreconc prefix (list new-entry))))

;;; Internal-page insertion places a split's separator immediately after the
;;; child it came from (see btree-insert-rec) instead of re-sorting, so equal
;;; separators keep their key-range order even though KEY< is not a total order.

;;; ---- meta ----

(defun btree-init-unlocked (relfilenode)
  (with-wal-page-batch
    ;; Recheck while holding the page-batch lock: two initializers can both
    ;; observe an empty relation before either enters this batch.
    (unless (zerop (buf-nblocks relfilenode))
      (return-from btree-init-unlocked (values)))
    (let ((meta (page-init)))
      (set-btree-page-type meta +btree-page-meta+)
      (page-set-u32 meta 24 +btree-meta-magic+)
      (page-set-u16 meta 28 0)
      (page-set-u32 meta 30 1)
      (buf-write relfilenode 0 meta :main :take-ownership)
      (buf-write relfilenode 1 (btree-new-page nil) :main :take-ownership)
      (btree-record-mutation relfilenode))
    (mark-dirty relfilenode))
  (values))

(defun btree-init (relfilenode)
  (with-btree-relation-lock (relfilenode)
    (unless (or (current-relation-replacement relfilenode :main)
                (probe-file (relation-file-path relfilenode)))
      (smgr-create relfilenode))
    (btree-init-unlocked relfilenode)))

(defun btree-decode-meta (meta)
  (when (and meta (= (page-u32 meta 24) +btree-meta-magic+))
    (values (page-u16 meta 28) (page-u32 meta 30))))

(defstruct (btree-equality-probe-workspace (:conc-name btree-probe-))
  "Keep separate spill caches for the metapage and root. Alternating reads
would evict each other. Clean pages still use normal buffer admission."
  (meta (make-buf-spill-read-cache :spill-only-p t) :read-only t)
  (branch (make-buf-spill-read-cache :spill-only-p t) :read-only t)
  leaf)

(defvar *btree-equality-probe-pages* nil
  "Optional statement workspace for B-tree probes and metapage reads.")

(defun btree-read-meta (relfilenode &optional root-handle)
  (multiple-value-bind (level root) (buf-cached-index-meta relfilenode #'btree-decode-meta root-handle)
    (when level (return-from btree-read-meta (values level root))))
  (unless (buf-has-at-least-nblocks-p relfilenode 2)
    (ereport "XX001" "index storage is incomplete for relation ~a" relfilenode))
  (with-buf-read-page (meta relfilenode 0 :main
                            (and *btree-equality-probe-pages* (btree-probe-meta *btree-equality-probe-pages*)))
    (multiple-value-bind (level root) (btree-decode-meta meta)
      (unless level (ereport "XX000" "index meta page is corrupt"))
      (values level root))))

(defmacro with-btree-root-page ((page level block relfilenode &optional scratch) &body body)
  "Read the root under the caller's index lease and release it on every exit.
The metapage lookup can pin a visible clean root. Other versions need
ordinary page acquisition, including private and pending WAL pages."
  (let ((handle (gensym "HANDLE-"))
        (node (gensym "NODE-")))
    `(let ((,node ,relfilenode))
       (with-buf-page-handle (,handle)
         (multiple-value-bind (,level ,block) (btree-read-meta ,node ,handle)
           (let ((,page (or (buf-page-handle-page ,handle)
                            (buf-acquire-read-page ,handle ,node ,block :main ,scratch))))
             (unless ,page (ereport "XX000" "index page ~a is missing" ,block))
             ,@body))))))

(defun btree-write-meta (relfilenode level root)
  (let ((meta (buf-read relfilenode 0)))
    (page-set-u16 meta 28 level)
    (page-set-u32 meta 30 root)
    (buf-write relfilenode 0 meta :main :take-ownership)
    (mark-dirty relfilenode))
  (values))

;;; ---- search ----

(defun btree-equal-child-range (entries key)
  "Return inclusive child offsets for KEY in a nonempty internal page.
A split can leave equal keys in the child immediately before the equal run.
INSERT uses the right endpoint, the last separator at or below KEY, with
child zero as the fallback. The first separator may be stale after inserts
below the previous minimum, so examine every entry."
  (let ((equal-start nil)
        (first 0)
        (last 0))
    (loop for entry in entries
          for index from 0
          for order = (key-compare (car entry) key)
          do (cond
               ((zerop order)
                (unless equal-start
                  (setf equal-start (max 0 (1- index))))
                (setf first equal-start last index))
               (t
                (setf equal-start nil)
                (when (minusp order)
                  (setf first index last index)))))
    (values first last)))

(defstruct (btree-prefix-scan-workspace
            (:constructor make-btree-prefix-scan-workspace (relfilenode)))
  "Validated search state for repeated probes under one unchanged index lease."
  (relfilenode nil :read-only t)
  (pages (make-array 8 :fill-pointer 0) :read-only t)
  root level)

(defun btree-prefix-entries-unlocked (relfilenode prefix &optional workspace)
  "Return matching leaf entries in index order under the caller's relation lease."
  (let ((matches nil))
    (btree-map-prefix-entries-unlocked relfilenode prefix
                                       (lambda (entry) (push entry matches)) workspace)
    (nreverse matches)))

(defun btree-search-unlocked (relfilenode key)
  "Return matching heap TIDs in index order under the caller's relation lease."
  (let ((cursor (open-btree-equal-cursor-unlocked relfilenode key)))
    (loop for tid = (btree-cursor-next-tid cursor)
          while tid collect tid)))

(defun btree-search (relfilenode key)
  "Search one index while excluding its own concurrent page rewrites."
  (call-with-btree-relation-read-lock
   relfilenode (lambda () (btree-search-unlocked relfilenode key))))

(defstruct btree-scan-bound
  "An encoded key prefix, with equality defined over all of its components."
  (prefix nil :read-only t)
  (inclusive-p t :read-only t))

(defun btree-bound-slice-order (bytes start length bound)
  "Compare the bound prefix with an encoded key slice."
  (let ((prefix (btree-scan-bound-prefix bound)))
    (compare-octet-vector-to-span prefix bytes start (min length (length prefix)))))

(defun btree-bound-key-order (key bound)
  (let ((bytes (btree-logical-key key)))
    (btree-bound-slice-order bytes 0 (length bytes) bound)))

(defstruct btree-equal-cursor
  "TIDS holds NIL, one packed TID or a private buffer of matching leaf TIDs.
After the leaf, visit the pending BLOCK at LEVEL before the children in STACK."
  relfilenode key block level stack tids lease)

(defstruct btree-equal-cursor-frame
  "Child level and the ordered blocks still to visit at that level."
  level entries (next 0))

(defstruct btree-scan-frame
  "An internal frame owns immutable child blocks. A leaf retains a page image."
  level children page next end
  bounds-checked-p
  (posting-position 0 :type fixnum)
  (posting-remaining 0 :type fixnum))

(defstruct btree-scan-cursor
  relfilenode lower upper (step 1 :type (member -1 1)) stack)

(defun btree-scan-child-range (entries lower upper)
  "Retain children whose separator interval might intersect the scan.
The first child's separator can be stale. Inclusive endpoints can border
duplicates on either side of an equal separator."
  (let ((first 0)
        (last (1- (length entries))))
    (when lower
      (loop for child from 1 below (length entries)
            for order = (btree-bound-key-order (car (aref entries child)) lower)
            while (or (plusp order) (and (zerop order) (not (btree-scan-bound-inclusive-p lower))))
            do (setf first child)))
    (when upper
      (loop for child from 1 below (length entries)
            for order = (btree-bound-key-order (car (aref entries child)) upper)
            when (or (minusp order) (and (zerop order) (not (btree-scan-bound-inclusive-p upper))))
              do (setf last (1- child))
                 (return)))
    (values first last)))

(defun btree-scan-push-node (cursor level block &optional leaf-scratch)
  "Push a scan frame, using the caller-owned LEAF-SCRATCH cell when supplied."
  (check-for-interrupts)
  (with-buf-read-page (page (btree-scan-cursor-relfilenode cursor) block)
    (unless page (ereport "XX001" "index page ~a is missing" block))
    (let* ((leaf-p (zerop level))
           (lower (btree-scan-cursor-lower cursor))
           (upper (btree-scan-cursor-upper cursor))
           (children (unless leaf-p (btree-scan-page-children page lower upper))))
      (multiple-value-bind (first last checked)
          (if leaf-p
              (btree-scan-leaf-range page lower upper)
              (values 0 (1- (length children))))
        (when (<= first last)
          (when (minusp (btree-scan-cursor-step cursor))
            (rotatef first last))
          ;; The previous leaf has been popped before reusing the private image.
          (let ((leaf (when leaf-p
                        (if leaf-scratch
                            (setf (car leaf-scratch) (copy-private-page page (car leaf-scratch)))
                            (copy-private-page page)))))
            (push (make-btree-scan-frame :level level :children children
                                         :next first :end last :page leaf :bounds-checked-p checked)
                  (btree-scan-cursor-stack cursor))))))))

(defun btree-scan-bound-allows-p (key bound direction)
  (let ((bytes (btree-logical-key key)))
    (btree-key-slice-in-scan-p bytes 0 (length bytes) bound direction)))

(defun btree-key-slice-in-scan-p (bytes start length bound direction)
  (or (null bound)
      (let ((order (* direction (btree-bound-slice-order bytes start length bound))))
        (or (minusp order)
            (and (zerop order) (btree-scan-bound-inclusive-p bound))))))

(declaim (inline btree-leaf-item-shape))

(declaim (inline btree-leaf-item-fits-p))

(defun btree-leaf-item-fits-p (upper start size page-size)
  "Check that the leaf item can contain a key header and one complete TID."
  (and (>= size 8) (<= upper start (+ start size) page-size)))

(declaim (inline btree-return-header-p))

(defun btree-return-header-p (bytes tuple end)
  "Check the marker and exclude external pointers before accepting a
typed image from a leaf or a checksummed private build run."
  (and (>= (- end tuple) +btree-return-header-size+)
       (= +btree-return-tag+ (page-u16 bytes tuple))
       (not (logtest +heap-hasexternal+
                     (page-u16 bytes (+ tuple (- +heap-tuple-infomask-off+ +btree-return-prefix+)))))))

(defun btree-leaf-item-shape (page start size &optional decline-invalid-p)
  "Return the key field, TID count, key end and optional tuple start.
A leaf stores a singleton, a posting (bit 14) or one TID followed by
a typed return tuple (bit 13). Bit 15 marks a segmented key. All three
bits are outside the length of any item on an 8 KiB page."
  (flet ((invalid (message)
           (when decline-invalid-p (return-from btree-leaf-item-shape nil))
           (ereport "XX001" message)))
    (unless (btree-leaf-item-fits-p (page-upper page) start size (length page))
      (invalid "invalid index leaf entry"))
    (let* ((field (page-u16 page start))
           (key-field (logandc2 field (logior +btree-posting-flag+ +btree-return-flag+)))
           (key-size (+ 2 (logand key-field #x7fff)))
           (tid-bytes (- size key-size))
           (key-end (+ start key-size)))
      (cond ((logbitp 14 field)
             (multiple-value-bind (count remainder) (floor tid-bytes 6)
               (unless (and (not (logbitp 13 field))
                            (<= 2 count +btree-max-posting-tids+) (zerop remainder))
                 (invalid "invalid index leaf posting"))
               (values key-field count key-end)))
            ((logbitp 13 field)
             (let ((tuple (+ key-end 6)))
               (unless (and (>= tuple +btree-return-prefix+) (<= size +btree-max-return-item-size+)
                            (btree-return-header-p page tuple (+ start size)))
                 (invalid "invalid index leaf return tuple"))
               (values key-field 1 key-end tuple)))
            (t
             (unless (= tid-bytes 6)
               (invalid "invalid index leaf entry"))
             (values key-field 1 key-end))))))

(defun btree-page-entries (page internal-p &optional preserve-postings-p)
  "Decode detached entries. Preserve physical posting boundaries for insertion."
  (let ((entries nil)
        (postings-p nil))
    (do-live-page-items (page offnum off len)
      (if internal-p
          (push (decode-internal-entry (subseq page off (+ off len))) entries)
          (multiple-value-bind (field count key-end tuple) (btree-leaf-item-shape page off len)
            (let ((key (btree-unpack-key (subseq page off key-end) field)))
              (when tuple (setf key (btree-key-with-tuple key (subseq page tuple (+ off len)))))
              (cond ((and preserve-postings-p (> count 1))
                     (setf postings-p t)
                     (push (make-btree-leaf-posting
                            :key key :count count
                            :entries (loop repeat count for position from key-end by 6
                                           collect (list key (page-u32 page position)
                                                         (page-u16 page (+ position 4)))))
                           entries))
                    (t
                     (loop repeat count for position from key-end by 6
                           do (push (list key (page-u32 page position) (page-u16 page (+ position 4)))
                                    entries))))))))
    (values (nreverse entries) postings-p)))

(declaim (inline btree-read-scan-tid))

(declaim (inline btree-scan-tid-pair))

(defun btree-scan-tid-pair (block offset scratch)
  "Fill caller-owned SCRATCH when the caller can consume a borrowed pair."
  (if scratch
      (progn
        (setf (car scratch) block (cdr scratch) offset)
        scratch)
      (cons block offset)))

(defun btree-read-scan-tid (page position scratch)
  (declare (inline page-u16 page-u32))
  (btree-scan-tid-pair (page-u32 page position) (page-u16 page (+ position 4)) scratch))

(defun btree-scan-leaf-tid (page slot lower upper &optional equality-key (step 1) tid-scratch)
  "Return the first in-range TID and the byte position and count of any remaining TIDs."
  (with-live-page-item (page slot start length)
    (multiple-value-bind (field count tid-start) (btree-leaf-item-shape page start length)
      (let* ((key-start (+ start 2))
             (key-length (- tid-start key-start)))
        (when (if (logbitp 15 field)
                  (let ((key (btree-unpack-key (subseq page start tid-start) field)))
                    (if equality-key
                        (zerop (key-compare key equality-key))
                        (and (btree-scan-bound-allows-p key lower 1)
                             (btree-scan-bound-allows-p key upper -1))))
                  (if equality-key
                      (zerop (compare-octet-vector-to-span (btree-logical-key equality-key)
                                                           page key-start key-length))
                      (and (btree-key-slice-in-scan-p page key-start key-length lower 1)
                           (btree-key-slice-in-scan-p page key-start key-length upper -1))))
          (let ((position (if (plusp step) tid-start (+ tid-start (* 6 (1- count))))))
            (values (btree-read-scan-tid page position tid-scratch)
                    (+ position (* 6 step))
                    (1- count))))))))

(defun btree-scan-next-tid (cursor &optional leaf-scratch tid-scratch)
  "Yield one in-range heap TID. Hold the lease unless confined to a private prefix.
A detaching clone can give newly visited leaves a private LEAF-SCRATCH cell.
When supplied, return TID-SCRATCH itself. The caller must consume the TID
before reusing the cell."
  (let ((step (btree-scan-cursor-step cursor)))
    (loop for frame = (first (btree-scan-cursor-stack cursor))
          while frame
          for position = (btree-scan-frame-next frame)
          for level = (btree-scan-frame-level frame)
          do (cond ((plusp (btree-scan-frame-posting-remaining frame))
                    (let ((page (btree-scan-frame-page frame))
                          (offset (btree-scan-frame-posting-position frame)))
                      (decf (btree-scan-frame-posting-remaining frame))
                      (incf (btree-scan-frame-posting-position frame) (* 6 step))
                      (return (btree-read-scan-tid page offset tid-scratch))))
                   ((plusp (* step (- position (btree-scan-frame-end frame))))
                    (pop (btree-scan-cursor-stack cursor)))
                   (t
                    (incf (btree-scan-frame-next frame) step)
                    (if (plusp level)
                        (btree-scan-push-node cursor (1- level)
                                              (aref (btree-scan-frame-children frame) position)
                                              leaf-scratch)
                        (multiple-value-bind (tid next remaining)
                            (btree-scan-leaf-tid (btree-scan-frame-page frame) position
                                                 (btree-scan-cursor-lower cursor)
                                                 (btree-scan-cursor-upper cursor) nil step tid-scratch)
                          (when tid
                            (when (plusp remaining)
                              (setf (btree-scan-frame-posting-position frame) next
                                    (btree-scan-frame-posting-remaining frame) remaining))
                            (return tid)))))))))

#+x86-64
(defun btree-refill-plain-leaf-tids (page output position end step)
  "Decode a bounded run of singleton TIDs from an immutable leaf image.
Stop before a hole, invalid extent, segmented key, or posting so the scalar
reader handles that position at the next pull. Pin once to read the adjacent
line pointers and TIDs without pinning each field separately."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type (simple-array (unsigned-byte 64) (*)) output)
           (inline page-u16 page-u32)
           (type fixnum position end)
           (type (member -1 1) step)
           (optimize (speed 3)))
  (let ((upper (the (unsigned-byte 16) (page-upper page)))
        (page-size (length page))
        (slots (the fixnum (page-lp-count page)))
        (used 0))
    (unless (and (<= 1 position slots) (<= 1 end slots)
                 (<= (+ +size-of-page-header+ (* slots +size-of-item-id+)) page-size))
      (return-from btree-refill-plain-leaf-tids 0))
    (sb-sys:with-pinned-objects (page)
      (let ((sap (sb-sys:vector-sap page)))
        (loop while (and (< used (length output))
                         (if (plusp step) (<= position end) (>= position end)))
              for lp-offset of-type fixnum =
                                           (+ +size-of-page-header+ (* (1- position) +size-of-item-id+))
              do (multiple-value-bind (start flags size)
                     (decode-page-line-pointer (sb-sys:sap-ref-32 sap lp-offset))
                   (let ((item-end (+ start size)))
                     (unless (and (= flags +lp-normal+)
                                  (btree-leaf-item-fits-p upper start size page-size))
                       (return))
                     (let* ((field (sb-sys:sap-ref-16 sap start))
                            (tid (cond ((= field (- size 8)) (- item-end 6))
                                       ((<= +btree-return-flag+ field (1- +btree-posting-flag+))
                                        (nth-value 2 (btree-leaf-item-shape page start size t))))))
                       ;; Stop before an uncertain slot. Only the scalar
                       ;; reader may raise an error for a consumed item.
                       (unless tid (return))
                       (setf (aref output used)
                             (logior (sb-sys:sap-ref-32 sap tid)
                                     (ash (sb-sys:sap-ref-16 sap (+ tid 4)) 32))))
                     (incf used)))
                 (incf position step))))
    used))

#+x86-64
(defun make-btree-plain-leaf-tid-puller ()
  "Cache decoded TIDs for one cursor over checked leaf intervals, advancing only when consumed.
A detached clone reads from the ordinary frame position and never shares the
refill buffer. The buffer only contains packed TIDs and does not retain pages."
  (let ((buffer nil)
        (next 0)
        (end 0))
    (lambda (cursor leaf-scratch tid-scratch)
      (block next-tid
        (let ((frame (car (btree-scan-cursor-stack cursor))))
          (when (and frame (btree-scan-frame-bounds-checked-p frame)
                     (zerop (btree-scan-frame-posting-remaining frame)))
            (let ((position (btree-scan-frame-next frame))
                  (step (btree-scan-cursor-step cursor)))
              (when (= next end)
                (let ((last (btree-scan-frame-end frame))
                      (page (btree-scan-frame-page frame)))
                  (when (and (if (plusp step) (<= position last) (>= position last))
                             (typep page '(simple-array (unsigned-byte 8) (*))))
                    (unless buffer (setf buffer (make-array 32 :element-type '(unsigned-byte 64))))
                    (setf next 0
                          end (btree-refill-plain-leaf-tids page buffer position last step)))))
              (when (< next end)
                (let ((value (aref buffer next)))
                  (incf next)
                  (incf (btree-scan-frame-next frame) step)
                  (setf (car tid-scratch) (ldb (byte 32 0) value)
                        (cdr tid-scratch) (ldb (byte 16 32) value))
                  (return-from next-tid tid-scratch))))))
        (btree-scan-next-tid cursor leaf-scratch tid-scratch)))))

(defun btree-scan-empty-p (lower upper)
  "Detect crossing endpoints, taking inclusive suffixes into account."
  (when (and lower upper)
    (let ((low-key (btree-scan-bound-prefix lower))
          (high-key (btree-scan-bound-prefix upper)))
      (case (key-compare low-key high-key)
        (-1 (and (not (btree-scan-bound-inclusive-p lower))
                 (zerop (btree-bound-key-order high-key lower))))
        (0 (not (and (btree-scan-bound-inclusive-p lower)
                     (btree-scan-bound-inclusive-p upper))))
        (1 (or (not (btree-scan-bound-inclusive-p upper))
               (not (zerop (btree-bound-key-order low-key upper)))))))))

(defun open-btree-scan-cursor-unlocked (relfilenode lower upper &key backward-p leaf-scratch)
  "Open a prefix-bounded scan under the caller's relation read lease.
A caller supplying LEAF-SCRATCH owns the cell until the cursor is discarded."
  (let ((cursor (make-btree-scan-cursor :relfilenode relfilenode :lower lower :upper upper
                                        :step (if backward-p -1 1))))
    (unless (btree-scan-empty-p lower upper)
      (multiple-value-bind (level root) (btree-read-meta relfilenode)
        (btree-scan-push-node cursor level root leaf-scratch)))
    cursor))

(declaim (inline btree-internal-item-shape))

(defun btree-internal-item-shape (page start length value-size &optional decline-invalid-p)
  "Validate an internal item extent and return the key field and downlink position.
DECLINE-INVALID-P returns NIL when the extent cannot certify a shortcut."
  (unless (and (>= length (+ 2 value-size))
               (<= (page-upper page) start (+ start length) (length page)))
    (when decline-invalid-p (return-from btree-internal-item-shape nil))
    (ereport "XX001" "invalid B-tree page entry"))
  (let ((field (page-u16 page start))
        (key-end (- (+ start length) value-size)))
    (unless (= key-end (+ start 2 (logand field #x7fff)))
      (when decline-invalid-p (return-from btree-internal-item-shape nil))
      (ereport "XX001" "invalid B-tree page entry"))
    (values field key-end)))

(declaim (sb-ext:maybe-inline btree-compare-page-key))

(defun btree-compare-page-key (page slot logical value-size &optional (slot-count (page-lp-count page)))
  "Compare LOGICAL with the stored key at SLOT.
Return the ordering, value offset and count. Return NIL when SLOT is out of
bounds or is not live. SLOT-COUNT must come from the same immutable page
snapshot."
  (declare (inline page-upper page-u16 page-u32 page-get-lp compare-octet-vector-to-span)
           (optimize (speed 3)))
  (with-live-page-item (page slot start length slot-count)
    (multiple-value-bind (field count key-end)
        (if (= value-size 6)
            (btree-leaf-item-shape page start length)
            (multiple-value-bind (field key-end)
                (btree-internal-item-shape page start length value-size)
              (values field 1 key-end)))
      (let* ((key-start (+ start 2))
             (key-length (- key-end key-start)))
        (values (if (logbitp 15 field)
                    (key-compare logical (btree-unpack-key (subseq page start key-end) field))
                    (compare-octet-vector-to-span logical page key-start key-length))
                key-end count)))))

(defun btree-compare-prefix-to-page-key (prefix page start field key-end)
  "Compare PREFIX with the stored key's prefix. Return any key already decoded.
A negative result places the key above the prefix range, and a positive
result places it below, including when the key is shorter than PREFIX."
  (let ((key-start (+ start 2))
        (prefix-length (length prefix)))
    (if (logbitp 15 field)
        (let* ((key (btree-unpack-key (subseq page start key-end) field))
               (logical (btree-logical-key key)))
          (values (compare-octet-vector-to-span prefix logical 0
                                                (min prefix-length (length logical)))
                  key))
        (compare-octet-vector-to-span prefix page key-start
                                      (min prefix-length (- key-end key-start))))))

(defun btree-prefix-page-children (page prefix &optional ordered-p)
  "Collect downlinks whose separator ranges intersect the prefix range."
  (let* ((count (page-lp-count page))
         (first (when ordered-p
                  (btree-page-key-lower-bound page count prefix 1 (1+ count) 4)))
         (children nil) (previous nil) (previous-in-range nil))
    ;; A successful lower bound above slot 1 already probed its predecessor.
    (loop for slot from (if first (max 1 (1- first)) 1) to count
          do (with-live-page-item (page slot start length count)
               (multiple-value-bind (field position) (btree-internal-item-shape page start length 4)
                 (let ((order (btree-compare-prefix-to-page-key prefix page start field position)))
                   (when (and previous-in-range (not (plusp order)))
                     (push previous children))
                   (setf previous (page-u32 page position)
                         previous-in-range (not (minusp order)))
                   (when (and first (minusp order)) (return))))))
    (when previous-in-range (push previous children))
    (nreverse children)))

(defun btree-prefix-page-entries (page prefix &optional ordered-p)
  "Return detached leaf entries whose keys start with PREFIX."
  (let* ((count (page-lp-count page))
         (first (when ordered-p
                  (btree-page-key-lower-bound page count prefix 1 (1+ count) 6)))
         (entries nil))
    (loop for slot from (or first 1) to count
          do (with-live-page-item (page slot start length count)
               (multiple-value-bind (field count key-end) (btree-leaf-item-shape page start length)
                 (multiple-value-bind (order decoded)
                     (btree-compare-prefix-to-page-key prefix page start field key-end)
                   (when (and first (minusp order)) (return))
                   (when (zerop order)
                     (let ((key (or decoded (subseq page (+ start 2) key-end))))
                       (loop repeat count for offset from key-end by 6
                             do (push (list key (page-u32 page offset)
                                            (page-u16 page (+ offset 4))) entries))))))))
    (nreverse entries)))

(defun btree-plain-prefix-page-ordered-p (page leaf-p)
  "Check logical order without decoding key vectors. Segmented keys use the linear walker."
  (when (typep page '(simple-array (unsigned-byte 8) (*)))
    (let ((previous-start nil) (previous-length 0))
      (do-live-page-items (page slot start size)
        (multiple-value-bind (field key-end)
            (if leaf-p
                (multiple-value-bind (field count key-end) (btree-leaf-item-shape page start size)
                  (declare (ignore count))
                  (values field key-end))
                (btree-internal-item-shape page start size 4))
          (let* ((key-start (+ start 2))
                 (key-length (- key-end key-start)))
            (when (or (logbitp 15 field)
                      (and previous-start
                           (plusp (btree-compare-packed-key-spans
                                   page previous-start previous-length page key-start key-length))))
              (return-from btree-plain-prefix-page-ordered-p nil))
            (setf previous-start key-start previous-length key-length))))
      t)))

(defun btree-prefix-page-items (page prefix block leaf-p checked-pages)
  "Collect matching entries or children with an order check for this page version."
  (let* ((check (and checked-pages (find block checked-pages :key #'car)))
         (ordered-p (cdr check))
         (items (if leaf-p
                    (btree-prefix-page-entries page prefix ordered-p)
                    (btree-prefix-page-children page prefix ordered-p))))
    (when (and checked-pages (null check))
      (let ((entry (cons block (btree-plain-prefix-page-ordered-p page leaf-p))))
        (unless (vector-push entry checked-pages)
          (setf (fill-pointer checked-pages) 0)
          (vector-push entry checked-pages))))
    items))

(defun btree-map-prefix-entries-unlocked (relfilenode prefix function &optional workspace)
  "Visit matches in index order under the caller's relation lease.
Reuse WORKSPACE only for one uninterrupted lease that excludes index changes."
  (let* ((workspace (and workspace
                         (eql relfilenode (btree-prefix-scan-workspace-relfilenode workspace))
                         workspace))
         (checked-pages (and workspace (btree-prefix-scan-workspace-pages workspace)))
         (root (and workspace (btree-prefix-scan-workspace-root workspace)))
         (level (when root (btree-prefix-scan-workspace-level workspace))))
    (unless root
      (multiple-value-setq (level root) (btree-read-meta relfilenode))
      (when workspace
        (setf (btree-prefix-scan-workspace-level workspace) level
              (btree-prefix-scan-workspace-root workspace) root)))
    (labels ((walk (depth block)
               (let* ((leaf-p (zerop depth))
                      (items (with-buf-read-page (page relfilenode block)
                               (unless page (ereport "XX001" "index page ~a is missing" block))
                               (btree-prefix-page-items page prefix block leaf-p checked-pages))))
                 (if leaf-p
                     (dolist (entry items) (funcall function entry))
                     (dolist (child items) (walk (1- depth) child))))))
      (walk level root)))
  (values))

(defun btree-probe-scan-bound (page slot bound slot-count value-size)
  "Compare a scan prefix without decoding a speculative tuple.
Decline malformed and segmented entries for the ordinary decoder."
  (with-live-page-item (page slot start size slot-count)
    (multiple-value-bind (field count key-end)
        (if (= value-size 6)
            (btree-leaf-item-shape page start size t)
            (multiple-value-bind (field end) (btree-internal-item-shape page start size 4 t)
              (values field 1 end)))
      (when (and field (not (logbitp 15 field)))
        (values (btree-bound-slice-order page (+ start 2) field bound) key-end count)))))

(defun isolate-btree-scan-prefix (cursor)
  "After the first leaf TID, isolate a private prefix and return the next full key.
The last slot must be untouched and strictly beyond its predecessor. Its
key then restarts the scan inclusively even across a split or a duplicate
run. A posting in progress still belongs to the prefix. On uncertainty,
keep the path intact for ordinary traversal under the read lease.
The secondary value is the detached path, clipped by exactly one slot.
Only an unchanged-tree proof under a fresh lease permits restoring them."
  (let* ((frame (car (btree-scan-cursor-stack cursor)))
         (step (btree-scan-cursor-step cursor)))
    (when (and frame (btree-scan-frame-bounds-checked-p frame))
      (let* ((page (btree-scan-frame-page frame))
             (count (page-lp-count page))
             (end (btree-scan-frame-end frame))
             (prior (- end step)))
        (when (and (<= 1 prior count)
                   (not (minusp (* step (- end (btree-scan-frame-next frame))))))
          (with-live-page-item (page end start size count)
            (multiple-value-bind (field tids key-end) (btree-leaf-item-shape page start size t)
              (declare (ignore tids))
              (when (and field (not (logbitp 15 field)))
                (let* ((bound (make-btree-scan-bound :prefix (subseq page (+ start 2) key-end)))
                       (order (btree-probe-scan-bound page prior bound count 6)))
                  (when (and order (plusp (* step order)))
                    (setf (btree-scan-frame-end frame) prior)
                    (values bound (shiftf (btree-scan-cursor-stack cursor) (list frame)))))))))))))

(defun btree-page-key-lower-bound (page slot-count logical low high value-size &optional after-equal-p)
  "Search slots in [LOW, HIGH) for the first key not less than LOGICAL.
SLOT-COUNT is the line pointer count from the same immutable PAGE snapshot.
A scan bound compares only its prefix and declines speculative decoding.
With AFTER-EQUAL-P, search for the first key greater than LOGICAL instead.
Return the bound, the matching value offset or NIL, the value offset of
BOUND - 1 within the range, and the matching value count or NIL. An upper
bound never reports a match. If a probed slot is not live, return NIL so
the caller can use a linear scan."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type (signed-byte 32) slot-count low high)
           (type (member 4 6) value-size)
           (inline btree-compare-page-key) (optimize (speed 3)))
  (loop with matched = nil
        with matched-count = nil
        with predecessor = nil
        while (< low high)
        for mid = (ash (+ low high) -1)
        do (multiple-value-bind (order position count)
               (if (btree-scan-bound-p logical)
                   (btree-probe-scan-bound page mid logical slot-count value-size)
                   (btree-compare-page-key page mid logical value-size slot-count))
             (declare (type (or null (integer -1 1)) order))
             (cond ((null order) (return nil))
                   ((or (plusp order) (and after-equal-p (zerop order)))
                    (setf low (1+ mid) predecessor position))
                   (t (setf high mid matched (and (zerop order) position)
                            matched-count (and matched count)))))
        finally (return (values low matched predecessor matched-count))))

(defun btree-scan-leaf-range (page lower upper)
  "Restrict a sorted leaf to the slots satisfying both prefix bounds.
Probe the outside slots first so interior leaves cost two comparisons.
Leave the full interval for scalar checks if a probe cannot safely
compare a key, including holes, segmented keys and invalid extents."
  (let* ((lower-offset (page-lower page))
         (count (line-pointer-count-for-lower lower-offset)))
    (when (or (zerop count) (not (or lower upper)))
      (return-from btree-scan-leaf-range (values 1 count t)))
    (unless (and (= (length page) +blcksz+)
                 (btree-leaf-bounds-p lower-offset (page-upper page)
                                      (page-u16 page +pd-special-off+)))
      (return-from btree-scan-leaf-range (values 1 count nil)))
    (flet ((edge (bound lower-p low)
             (let* ((slot (if lower-p 1 count))
                    (order (btree-probe-scan-bound page slot bound count 6)))
               (unless order
                 (return-from btree-scan-leaf-range (values 1 count nil)))
               (if (or (if lower-p (minusp order) (plusp order))
                       (and (zerop order) (btree-scan-bound-inclusive-p bound)))
                   (if lower-p 1 (1+ count))
                   ;; Exclusive lower and inclusive upper both skip the equal run.
                   (btree-page-key-lower-bound
                    page count bound low (1+ count) 6
                    (if lower-p (not (btree-scan-bound-inclusive-p bound))
                        (btree-scan-bound-inclusive-p bound)))))))
      (let* ((first (if lower (edge lower t 1) 1))
             (past (when first
                     (if (and upper (<= first count)) (edge upper nil first) (1+ count)))))
        (if past (values first (1- past) t)
            (values 1 count nil))))))

(defstruct btree-rescan
  "Private root image and leaf prediction for equality probes. LEAF may
be pinned by the lease. Only SCRATCH can receive copies. Duplicate
traversal state remains local to each cursor."
  root level plain-branch-count leaf scratch block candidate
  (last-slot 0 :type fixnum) (step 1 :type fixnum))

(defun btree-hinted-leaf-bound (page count logical cache)
  "Try the previous slot displacement on a stable leaf image. As in _bt_binsrch,
the result must be the first equal slot. Verify the predecessor even when
the prediction hits, since duplicates can occupy several posting lists."
  (let* ((last (btree-rescan-last-slot cache))
         (slot (+ last (btree-rescan-step cache))))
    (when (and (plusp last) (<= 1 slot count))
      (multiple-value-bind (order position n)
          (btree-compare-page-key page slot logical 6 count)
        (when (and (eql order 0)
                   (or (= slot 1)
                       (eql 1 (btree-compare-page-key page (1- slot) logical 6 count))))
          (setf (btree-rescan-last-slot cache) slot)
          (return-from btree-hinted-leaf-bound (values slot position nil n)))))
    (multiple-value-bind (first position previous n)
        (btree-page-key-lower-bound page count logical 1 (1+ count) 6)
      (setf (btree-rescan-step cache) (if (and position (plusp last)) (- first last) 1)
            (btree-rescan-last-slot cache) (if position first 0))
      (values first position previous n))))

(defun btree-equal-page-some-span (page logical visit &optional cache)
  "Visit the matching runs of six-byte TIDs in leaf order, stopping on success."
  (let ((count (page-lp-count page)))
    (multiple-value-bind (first offset previous tid-count)
        (if cache
            (btree-hinted-leaf-bound page count logical cache)
            (btree-page-key-lower-bound page count logical 1 (1+ count) 6))
      (declare (ignore previous))
      (when first
        (unless offset (return-from btree-equal-page-some-span nil))
        (when (funcall visit offset tid-count) (return-from btree-equal-page-some-span t)))
      ;; A hole during binary search requires a scan from the beginning.
      (loop for slot from (if first (1+ first) 1) to count
            do (multiple-value-bind (order position n)
                   (btree-compare-page-key page slot logical 6 count)
                 (when order
                   (when (minusp order) (return nil))
                   (when (and (zerop order) (funcall visit position n)) (return t))))))))

(defun btree-equal-page-some-tid (page logical predicate)
  "Test matching leaf TIDs in order, stopping at the first successful call."
  (flet ((visit (offset tid-count)
           (loop repeat tid-count for position from offset by 6
                   thereis (funcall predicate (page-u32 page position)
                                    (page-u16 page (+ position 4))))))
    (declare (dynamic-extent #'visit))
    (btree-equal-page-some-span page logical #'visit)))

(declaim (inline btree-tid-key))

(defun btree-tid-key (block offset)
  "Pack a leaf TID into one integer for probes, index builds and vacuum."
  (declare (type (unsigned-byte 32) block)
           (type (unsigned-byte 16) offset))
  (logior (ash block 16) offset))

(declaim (inline packed-tid-block packed-tid-offset))

(defun packed-tid-block (tid)
  (ash tid -16))

(defun packed-tid-offset (tid)
  (ldb (byte 16 0) tid))

(declaim (inline btree-write-packed-tid))

(defun btree-write-packed-tid (buffer offset tid)
  (page-set-u32 buffer offset (packed-tid-block tid))
  (page-set-u16 buffer (+ offset 4) (packed-tid-offset tid)))

(declaim (inline btree-read-packed-tid))
(defun btree-read-packed-tid (bytes position)
  (btree-tid-key (page-u32 bytes position) (page-u16 bytes (+ position 4))))

(defstruct btree-equal-batch
  "Private matching TID bytes for one leaf. No reference to a borrowed page survives."
  (bytes #() :type vector)
  (next 0 :type fixnum)
  (end 0 :type fixnum))

(defun btree-append-equal-span (tids page offset count)
  "Keep a singleton in a register-sized integer. On a second match or
posting, copy contiguous TID bytes without building a list per leaf.
Valid spans occupy at most a page, even across several equal slots."
  (when (and (null tids) (= count 1))
    (return-from btree-append-equal-span
      (btree-tid-key (page-u32 page offset) (page-u16 page (+ offset 4)))))
  (let ((batch (if (btree-equal-batch-p tids) tids (make-btree-equal-batch))))
    (with-slots (bytes end) batch
      (let* ((start (if (integerp tids) 6 end))
             (size (* 6 count))
             (needed (+ start size)))
        (when (> needed +blcksz+) (ereport "XX001" "invalid index leaf posting size"))
        (when (> needed (length bytes))
          (setf bytes (replace (make-array (min +blcksz+ (max needed (* 2 (length bytes))))
                                           :element-type '(unsigned-byte 8))
                               bytes :end2 end)))
        (when (integerp tids) (btree-write-packed-tid bytes 0 tids))
        (replace bytes page :start1 start :start2 offset :end2 (+ offset size))
        (setf end needed)))
    batch))

(defun btree-load-equal-leaf (cursor page &optional cache)
  "Replace the consumed leaf's matches, reusing any private duplicate buffer."
  (with-slots (tids key) cursor
    (if (btree-equal-batch-p tids)
        (setf (btree-equal-batch-next tids) 0 (btree-equal-batch-end tids) 0)
        (setf tids nil))
    (flet ((collect-span (offset count)
             (setf tids (btree-append-equal-span tids page offset count))
             nil))
      (declare (dynamic-extent #'collect-span))
      (btree-equal-page-some-span page (btree-logical-key key) #'collect-span cache))))

(defun btree-equal-page-children-linear (page key)
  "Find the predecessor and equal separator run when a page contains unused slots."
  (let ((logical (btree-logical-key key))
        (predecessor nil)
        (equal-children nil))
    (loop for slot from 1 to (page-lp-count page)
          do (multiple-value-bind (order position) (btree-compare-page-key page slot logical 4)
               (when order
                 (let ((child (page-u32 page position)))
                   (cond
                     ;; The first live separator may be the stale lower fence.
                     ((or (null predecessor) (plusp order))
                      (setf predecessor child))
                     ((zerop order) (push child equal-children))
                     (t (return)))))))
    (cond (equal-children (coerce (cons predecessor (nreverse equal-children)) 'simple-vector))
          (predecessor (vector predecessor))
          (t #()))))

(defun btree-branch-bound (page logical count &optional after-equal-p)
  "Search branch separators starting at slot 2 and return the bound, the
preceding downlink offset, and the matching downlink offset or NIL. Slot 1
may have a stale key, so use its downlink when the bound is slot 2. If a
required slot is not live, return a NIL offset for linear fallback."
  (when (plusp count)
    (multiple-value-bind (bound matched previous)
        (btree-page-key-lower-bound page count logical 2 (1+ count) 4 after-equal-p)
      (when bound
        (values bound (or previous (nth-value 1 (btree-compare-page-key page 1 logical 4 count)))
                matched)))))

(defun btree-equal-page-children (page key)
  "Retain the predecessor and every child with an equal separator.
Only the first separator may be stale after an insert below the old minimum.
Return a block when binary search identifies a single child. A linear
fallback always returns a vector, which cannot supply an insertion hint."
  (let* ((logical (btree-logical-key key))
         (count (page-lp-count page)))
    (when (zerop count) (return-from btree-equal-page-children #()))
    (multiple-value-bind (first position match-offset) (btree-branch-bound page logical count)
      (unless position
        (return-from btree-equal-page-children (btree-equal-page-children-linear page key)))
      (let ((predecessor (page-u32 page position)))
        (unless match-offset (return-from btree-equal-page-children predecessor))
        (let ((children (list (page-u32 page match-offset))))
          (loop for slot from (1+ first) to count
                do (multiple-value-bind (order next) (btree-compare-page-key page slot logical 4 count)
                     ;; A hole in the equal run requires a scan of all live separators.
                     (unless order
                       (return-from btree-equal-page-children (btree-equal-page-children-linear page key)))
                     (unless (zerop order) (return))
                     (push (page-u32 page next) children)))
          (coerce (cons predecessor (nreverse children)) 'simple-vector))))))

(defun btree-plain-branch-count (page)
  "Return the number of slots if every private branch entry is a plain downlink.
Decline holes, packed keys and malformed entries without probing their data."
  (let ((count (page-lp-count page)))
    (and (plusp count)
         (<= (+ +size-of-page-header+ (* count +size-of-item-id+)) (page-upper page) (length page))
         (loop for i from 1 to count
               always (with-live-page-item (page i start len count)
                        (let ((field (btree-internal-item-shape page start len 4 t)))
                          (and field (not (logbitp 15 field))))))
         count)))

(declaim (inline btree-plain-downlink))

(defun btree-plain-downlink (page slot)
  "Read a block number after BTREE-PLAIN-BRANCH-COUNT has checked the page."
  (multiple-value-bind (start flags size) (page-get-lp page slot)
    (declare (ignore flags))
    (page-u32 page (- (+ start size) 4))))

(defun btree-scan-page-children (page lower upper)
  "Detach only the downlinks intersecting the scan, in ascending order.
The first separator may be stale. Search from slot two and retain the
predecessor of each cut, including the child before an inclusive lower
bound where duplicates can begin. Holes and segmented keys need the
decoded live separators used by BTREE-SCAN-CHILD-RANGE."
  (let* ((count (btree-plain-branch-count page))
         (entries (unless count (coerce (btree-page-entries page t) 'simple-vector))))
    (flet ((predecessor (bound after-equal-p)
             (1- (btree-page-key-lower-bound page count bound 2 (1+ count) 4 after-equal-p))))
      (multiple-value-bind (first last)
          (if entries
              (btree-scan-child-range entries lower upper)
              (values (if lower (predecessor lower (not (btree-scan-bound-inclusive-p lower))) 1)
                      (if upper (predecessor upper (btree-scan-bound-inclusive-p upper)) count)))
        (let ((children (make-array (max 0 (1+ (- last first))) :element-type '(unsigned-byte 32))))
          (loop for slot from first to last
                do (setf (aref children (- slot first))
                         (if entries (cdr (aref entries slot)) (btree-plain-downlink page slot))))
          children)))))

(defun btree-plain-branch-block (page key count)
  "Find a single downlink in a branch certified by BTREE-PLAIN-BRANCH-COUNT.
Unlike BTREE-BRANCH-BOUND this never needs a match position. Equality
requires the regular scan to collect every child, including the predecessor.
Slot one contributes only its downlink because its key may be stale."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type (integer 1 65535) count)
           (inline page-get-lp page-u32 compare-octet-vector-to-span)
           (optimize (speed 3)))
  (loop with low of-type (signed-byte 32) = 2
        with high of-type (signed-byte 32) = (1+ count)
        with logical = (btree-logical-key key)
        while (< low high)
        for mid = (ash (+ low high) -1)
        do (multiple-value-bind (start flags len) (page-get-lp page mid)
             (declare (ignore flags))
             (case (compare-octet-vector-to-span logical page (+ start 2) (- len 6))
               (0 (return nil))
               (-1 (setf high mid))
               (1 (setf low (1+ mid)))))
        finally (return (btree-plain-downlink page (1- low)))))

(defun btree-equal-cursor-visit (cursor level page &optional plain-branch-count)
  (let ((key (btree-equal-cursor-key cursor)))
    (if (zerop level)
        (btree-load-equal-leaf cursor page)
        (let ((children (or (and plain-branch-count
                                 (btree-plain-branch-block page key plain-branch-count))
                            (btree-equal-page-children page key))))
          (cond ((integerp children)
                 (setf (btree-equal-cursor-block cursor) children
                       (btree-equal-cursor-level cursor) (1- level)))
                ((plusp (length children))
                 (push (make-btree-equal-cursor-frame
                        :level (1- level) :entries children)
                       (btree-equal-cursor-stack cursor))))))))

(defconstant +btree-rescan-leaf-pins+ 32)

(defstruct (btree-rescan-pin (:include buf-page-handle))
  block plain-count)

(defconstant +btree-rescan-branch-pins+ 4)

(defconstant +btree-rescan-index-pins+ (+ +btree-rescan-leaf-pins+ +btree-rescan-branch-pins+))

(defun btree-note-rescan-leaf (cache block page pinned-p)
  "Predict slots after consecutive misses on one leaf. A lease pin is
already stable. For short reads copy into private scratch before release."
  (when (eql block (shiftf (btree-rescan-candidate cache) block))
    (with-slots (leaf scratch (cached-block block)) cache
      ;; Invalidate before changing scratch, including across cancellation.
      (setf cached-block nil
            (btree-rescan-last-slot cache) 0
            (btree-rescan-step cache) 1
            leaf (if pinned-p page
                     (setf scratch (if scratch (replace scratch page) (copy-seq page))))
            cached-block block))))

(defun btree-visit-rescan-page (cursor lease level block)
  "Return true after visiting a page under a read lease. A branch
below the root and its leaves compete for a single-page buffer reader.
Keep branches separate so leaves never displace their parents. Conflicts
use ordinary short reads instead of repeatedly certifying new branches.
The lease owns every handle before acquisition, including on cancellation."
  (let* ((node (btree-equal-cursor-relfilenode cursor))
         (pins (or (btree-read-lease-pins lease)
                   (setf (btree-read-lease-pins lease)
                         (make-array +btree-rescan-index-pins+
                                     :initial-element nil))))
         (slot (if (zerop level)
                   (mod block +btree-rescan-leaf-pins+)
                   (+ +btree-rescan-leaf-pins+ (mod block +btree-rescan-branch-pins+))))
         (pin (svref pins slot)))
    (flet ((visit (page)
             (when (zerop level)
               (btree-note-rescan-leaf (btree-read-lease-rescan lease) block page (btree-rescan-pin-block pin)))
             (btree-equal-cursor-visit cursor level page (btree-rescan-pin-plain-count pin))
             t))
      (cond
        ((null pin)
         ;; One admission attempt per slot. A NIL block after the attempt
         ;; keeps pressure or spill reads on the short-read path.
         (setf pin (make-btree-rescan-pin) (svref pins slot) pin)
         (unwind-protect
              (let ((page (buf-acquire-read-page pin node block)))
                (unless page (ereport "XX000" "index page ~a is missing" block))
                (when (buf-borrow-retainable-p pin)
                  (setf (btree-rescan-pin-plain-count pin) (and (plusp level) (btree-plain-branch-count page))
                        (btree-rescan-pin-block pin) block))
                (visit page))
           (unless (btree-rescan-pin-block pin) (buf-release-page pin))))
        ((eql block (btree-rescan-pin-block pin))
         (visit (buf-page-handle-page pin)))))))

(defvar *session-index-branches* nil)

(defstruct btree-branch-cache
  state token generation incarnation streams pgdata checksum
  level root count branches terminal-status)

(defun btree-branch-read-state (node)
  "Only a shared reader can reuse immutable routing pages between probes."
  (let* ((lease (first *btree-read-leases*))
         (state (and lease (btree-read-lease-lock-state lease))))
    (and state (eql node (btree-relation-lock-state-node state))
         (eq sb-thread:*current-thread* (btree-read-lease-thread lease))
         (btree-read-lease-active-p lease)
         (not (btree-read-lease-writer-reentrant-p lease))
         *wal-ready* (not *wal-poisoned*) (not *wal-page-batch*)
         (not *wal-pending-page-publication*) (not *wal-pending-page-publication-tail*)
         (not (recovery-in-progress-p))
         (not (smgr-deferred-relation-owner node :main))
         (not (current-relation-replacement node :main))
         state)))

(defun btree-branch-cache-current-p (cache node)
  (and (btree-branch-cache-p cache)
       (eq (btree-branch-cache-state cache) (btree-branch-read-state node))
       (eq *wal-page-cache* (car *wal-clean-read-token*))
       (eq (cdr *wal-clean-read-token*) (btree-branch-cache-token cache))
       (eql *smgr-page-generation* (btree-branch-cache-generation cache))
       (eq *wal-storage-incarnation* (btree-branch-cache-incarnation cache))
       (eq *relation-streams* (btree-branch-cache-streams cache))
       (equal *pgdata* (btree-branch-cache-pgdata cache))
       (eql (getf *wal-control-metadata* :page-checksum-version)
            (btree-branch-cache-checksum cache))))

(defun btree-new-branch-cache (node)
  "Issue a clean token under WAL exclusion. A split generation alone cannot
account for private batches, rollback or publication after the writer exits."
  (let ((state (btree-branch-read-state node)))
    ;; Alternating reads and writes in a transaction would repeatedly
    ;; pay for copies that the next write promptly invalidates.
    (when (and state *backend* (or (not (backend-explicit *backend*))
                                   (backend-transaction-read-only-p)))
      (with-wal-page-state-lock
        (when (wal-clean-token-under-lock)
          (make-btree-branch-cache
           :state state :token (cdr *wal-clean-read-token*)
           :generation *smgr-page-generation* :incarnation *wal-storage-incarnation*
           :checksum (getf *wal-control-metadata* :page-checksum-version)
           :streams *relation-streams* :pgdata *pgdata*))))))

(defun btree-visit-cached-branch (cursor level block node)
  (let ((cache *session-index-branches*))
    (when (and (btree-branch-cache-current-p cache node)
               (btree-branch-cache-branches cache))
      (let* ((slots (btree-branch-cache-branches cache))
             (slot (mod block (length slots)))
             (entry (svref slots slot)))
        (cond ((eql (first entry) block)
               (charge-statement-resource statement-resource-usage-clean-cache-hits))
              (entry (return-from btree-visit-cached-branch nil))
              (t
               (with-buf-read-page (page node block)
                 (unless page (ereport "XX000" "index page ~a is missing" block))
                 (setf entry (list block (copy-seq page) (btree-plain-branch-count page))
                       (svref slots slot) entry))))
        (btree-equal-cursor-visit cursor level (second entry) (third entry))
        t))))

(defun btree-equal-cursor-load-node (cursor level block)
  "Use the predicted leaf first, then lease pins for deep trees or scattered probes."
  (let* ((lease (btree-equal-cursor-lease cursor))
         (rescan (and lease (btree-read-lease-rescan lease)))
         (cache (and (zerop level) rescan))
         (node (btree-equal-cursor-relfilenode cursor)))
    (cond
      ((and (plusp level) (not lease) *session-index-branches*
            (btree-visit-cached-branch cursor level block node)))
      ((and cache (eql block (btree-rescan-block cache)))
       (btree-load-equal-leaf cursor (btree-rescan-leaf cache) cache))
      ((and rescan
            (or (> (btree-rescan-level rescan) 1)
                (btree-read-lease-pins lease)
                ;; A second leaf arrived before the first became the cached prediction.
                (let ((last (btree-rescan-candidate rescan)))
                  (and last (not (eql last block)) (not (eql last (btree-rescan-block rescan))))))
            (btree-visit-rescan-page cursor lease level block)))
      (t
       (with-buf-read-page (page node block)
         (unless page (ereport "XX000" "index page ~a is missing" block))
         (when cache (btree-note-rescan-leaf cache block page nil))
         (btree-equal-cursor-visit cursor level page))))))

(defun check-btree-rescan-lease (node lease)
  (unless (and (btree-read-lease-active-p lease)
               (eql node (btree-relation-lock-state-node (btree-read-lease-lock-state lease)))
               (eq (btree-read-lease-thread lease) sb-thread:*current-thread*))
    (error "B-tree rescan requires an active local lease for relation ~a" node)))

(defun btree-cursor-next-tid (cursor &optional tid-scratch)
  "Return a fresh pair or fill TID-SCRATCH, which the caller must consume before reuse."
  (let ((lease (btree-equal-cursor-lease cursor)))
    (when lease (check-btree-rescan-lease (btree-equal-cursor-relfilenode cursor) lease)))
  (loop
    (let ((tids (btree-equal-cursor-tids cursor)))
      (cond ((btree-equal-batch-p tids)
             (with-slots (bytes next end) tids
               (when (< next end)
                 (return (btree-read-scan-tid bytes (prog1 next (incf next 6)) tid-scratch)))))
            (tids
             (setf (btree-equal-cursor-tids cursor) nil)
             (return (btree-scan-tid-pair (ash tids -16) (ldb (byte 16 0) tids) tid-scratch)))))
    (let ((block (shiftf (btree-equal-cursor-block cursor) nil)))
      (cond (block
                (btree-equal-cursor-load-node cursor (btree-equal-cursor-level cursor) block))
            ((btree-equal-cursor-stack cursor)
             (let* ((frame (first (btree-equal-cursor-stack cursor)))
                    (entries (btree-equal-cursor-frame-entries frame))
                    (child (svref entries (btree-equal-cursor-frame-next frame))))
               (when (= (incf (btree-equal-cursor-frame-next frame)) (length entries))
                 (pop (btree-equal-cursor-stack cursor)))
               (btree-equal-cursor-load-node cursor (btree-equal-cursor-frame-level frame) child)))
            (t (return nil))))))

(defun open-btree-equal-cursor-unlocked (relfilenode key)
  "Start an equality scan under the caller's relation read or write lease."
  (let* ((cursor (make-btree-equal-cursor :relfilenode relfilenode :key key))
         (cache *session-index-branches*))
    (cond
      ((btree-branch-cache-current-p cache relfilenode)
       (charge-statement-resource statement-resource-usage-clean-cache-hits 2)
       (btree-equal-cursor-visit cursor (btree-branch-cache-level cache)
                                 (btree-branch-cache-root cache) (btree-branch-cache-count cache)))
      (t
       (when cache
         (setf *session-index-branches* :cold
               cache (and (eql cache relfilenode) (btree-new-branch-cache relfilenode))))
       (with-btree-root-page (page level block relfilenode)
         (when (and *session-index-branches* (plusp level))
           (setf *session-index-branches* relfilenode))
         (when (and cache (plusp level))
           (setf (btree-branch-cache-branches cache) (and (> level 1) (make-array 32 :initial-element nil))
                 (btree-branch-cache-root cache) (copy-seq page)
                 (btree-branch-cache-level cache) level
                 (btree-branch-cache-count cache) (btree-plain-branch-count page)
                 *session-index-branches* cache))
         (btree-equal-cursor-visit cursor level page))))
    cursor))

(defun clear-btree-equal-cursor (cursor)
  "Discard even unread duplicates and pending downlinks before recycling a private probe."
  (setf (btree-equal-cursor-key cursor) nil
        (btree-equal-cursor-block cursor) nil
        (btree-equal-cursor-level cursor) nil
        (btree-equal-cursor-stack cursor) nil
        (btree-equal-cursor-tids cursor) nil
        (btree-equal-cursor-lease cursor) nil)
  cursor)

(defun btree-predicted-leaf-tids (cache key)
  "Try the predicted interior slot on the leased leaf before descending.
Strict live neighbors prove that the entire equal run fits in one slot,
including its posting list. Leave uncertain entries to ordinary descent."
  (declare (optimize (speed 3)))
  (let* ((last (btree-rescan-last-slot cache))
         (slot (+ last (btree-rescan-step cache)))
         (page (btree-rescan-leaf cache)))
    (when (and (plusp last) (btree-rescan-block cache) page)
      (let ((count (page-lp-count page))
            (logical (btree-logical-key key)))
        (flet ((match (index expected)
                 (declare (inline page-get-lp page-u16 compare-octet-vector-to-span))
                 (with-live-page-item (page index start len count)
                   (multiple-value-bind (field n end) (btree-leaf-item-shape page start len t)
                     (when (and field (not (logbitp 15 field))
                                (= expected (compare-octet-vector-to-span logical page (+ start 2) field)))
                       (values end n))))))
          (declare (inline match))
          (when (and (< 1 slot count)
                     (<= (+ +size-of-page-header+ (* count +size-of-item-id+)) (page-upper page) (length page)))
            (multiple-value-bind (offset n) (match slot 0)
              (when (and offset (match (1- slot) 1) (match (1+ slot) -1))
                (setf (btree-rescan-last-slot cache) slot)
                (btree-append-equal-span nil page offset n)))))))))

(defun open-btree-equal-rescan (node key lease &optional spare)
  "Reuse the root starting with the second probe on a shared index lease.
SPARE must be a cleared, exclusively owned cursor from a closed probe.
One-off lookups need no lease-local copies. Writer leases and private replacement
files can change between probes and must read the current image each time.
Only cursors sharing the rescan images retain a lease reference. The caller
protects ordinary cursors for their full traversal as for any unlocked scan."
  (check-btree-rescan-lease node lease)
  (when (or (btree-read-lease-writer-reentrant-p lease)
            (current-relation-replacement node :main))
    (return-from open-btree-equal-rescan (open-btree-equal-cursor-unlocked node key)))
  (with-slots (rescan) lease
    (unless rescan
      (setf rescan :seen)
      (return-from open-btree-equal-rescan (open-btree-equal-cursor-unlocked node key)))
    (when (eq rescan :seen)
      (multiple-value-bind (root level)
          (with-btree-root-page (page height block node)
            (values (copy-seq page) height))
        (let ((count (and (plusp level) (btree-plain-branch-count root))))
          (setf rescan (make-btree-rescan :root root :level level :plain-branch-count count)))))
    (let ((cursor (or spare (make-btree-equal-cursor))))
      (setf (btree-equal-cursor-relfilenode cursor) node
            (btree-equal-cursor-key cursor) key
            (btree-equal-cursor-lease cursor) lease)
      (let ((tids (btree-predicted-leaf-tids rescan key)))
        (if tids
            (setf (btree-equal-cursor-tids cursor) tids)
            (btree-equal-cursor-visit cursor (btree-rescan-level rescan) (btree-rescan-root rescan)
                                      (btree-rescan-plain-branch-count rescan))))
      cursor)))

(defun clone-btree-equal-cursor (cursor)
  "Copy mutable frame positions and unread TID bytes for detachment.
The original may advance to another leaf and overwrite its buffer."
  (let ((copy (copy-btree-equal-cursor cursor))
        (tids (btree-equal-cursor-tids cursor)))
    (when (btree-equal-batch-p tids)
      (with-slots (bytes next end) tids
        (setf (btree-equal-cursor-tids copy)
              (when (< next end)
                (make-btree-equal-batch :bytes (subseq bytes next end) :end (- end next))))))
    (setf (btree-equal-cursor-stack copy)
          (mapcar #'copy-btree-equal-cursor-frame (btree-equal-cursor-stack cursor)))
    copy))

(defun call-with-btree-equal-cursor (relfilenode key function)
  "Call FUNCTION with an initialized cursor and its scoped read lease."
  (call-with-btree-relation-read-lease
   relfilenode
   (lambda (lease)
     (funcall function (open-btree-equal-cursor-unlocked relfilenode key) lease))))

(defun btree-probe-leaf-scratch (workspace)
  "Allocate a private leaf only on first use, separately from the pinned root."
  (or (btree-probe-leaf workspace)
      (setf (btree-probe-leaf workspace) (make-page))))

(defun call-with-btree-equal-tid-probe-unlocked (relfilenode function)
  "Call FUNCTION with an equality probe under the caller's index lease.
A probe also returns the insertion leaf block when no separator is ambiguous."
  (let ((scratch *btree-equality-probe-pages*))
    (with-btree-root-page (root root-level root-block relfilenode (and scratch (btree-probe-branch scratch)))
      ;; Downlinks are detached block numbers. Release each internal page
      ;; before descending so one spill buffer serves every intermediate level.
      (let ((branch-spill-cache (when (and scratch (> root-level 1))
                                  (make-buf-spill-read-cache :spill-only-p t)))
            ;; A callback may run another probe before either read ends.
            (*btree-equality-probe-pages* nil))
        (flet ((search-key (key predicate read-leaf)
                 (let ((logical (btree-logical-key key)))
                   (labels ((visit-child (level block)
                              (if (zerop level)
                                  (let ((leaf (funcall read-leaf block)))
                                    (unless leaf
                                      (ereport "XX000" "index page ~a is missing" block))
                                    (values (btree-equal-page-some-tid leaf logical predicate) block))
                                  (let ((children
                                          (with-buf-read-page (child relfilenode block :main branch-spill-cache)
                                            (unless child
                                              (ereport "XX000" "index page ~a is missing" block))
                                            (btree-equal-page-children child logical))))
                                    (visit-children children (1- level)))))
                            (visit-children (children level)
                              (if (integerp children)
                                  (visit-child level children)
                                  (loop for block across children
                                          thereis (nth-value 0 (visit-child level block))))))
                     (if (zerop root-level)
                         (values (btree-equal-page-some-tid root logical predicate) root-block)
                         (visit-children (btree-equal-page-children root logical) (1- root-level)))))))
          (call-with-buf-read-page-cache
           relfilenode
           (lambda (read-leaf)
             (let ((probing-p nil))
               (flet ((probe (key predicate)
                        ;; A nested probe must neither release the outer leaf
                        ;; nor overwrite its scratch buffer.
                        (if probing-p
                            (call-with-buf-read-page-cache
                             relfilenode
                             (lambda (nested-reader)
                               (search-key key predicate nested-reader)))
                            (unwind-protect
                                 (progn
                                   (setf probing-p t)
                                   (search-key key predicate read-leaf))
                              (setf probing-p nil)))))
                 (declare (dynamic-extent #'probe))
                 (funcall function #'probe))))
           (and scratch (btree-probe-leaf-scratch scratch))))))))

(defun call-with-btree-equal-tid-probe (relfilenode function)
  "Call FUNCTION with an equality probe sharing a read lease."
  (call-with-btree-relation-read-lease
   relfilenode
   (lambda (lease)
     (declare (ignore lease))
     (call-with-btree-equal-tid-probe-unlocked relfilenode function))))

(defun btree-some-equal-tid (relfilenode key predicate)
  "Test equal TIDs without allocating a resumable cursor."
  (flet ((search-key (probe) (funcall probe key predicate)))
    (declare (dynamic-extent #'search-key))
    (call-with-btree-equal-tid-probe relfilenode #'search-key)))

(defun btree-scan-equal (relfilenode key callback)
  "Stream matching TIDs to CALLBACK until it returns :STOP.

Like PostgreSQL's nbtree.c:btgettuple loop over _bt_first/_bt_next in
nbtsearch.c, this retains a scan position and one leaf's matching TIDs. PostgreSQL
uses page pins, page locks, and sibling links to survive concurrent splits; this
tree has key-only separators and no sibling links, so hold its relation-scoped
read lease for the scan to preserve the actual leaf traversal order. Readers can
nest and share this lease; relation writers wait until all scans finish."
  (call-with-btree-equal-cursor
   relfilenode key
   (lambda (cursor lease)
     (declare (ignore lease))
     (loop for tid = (btree-cursor-next-tid cursor)
           while tid
           do (when (eq (funcall callback tid) :stop)
                (return-from btree-scan-equal :stop))))))

;;; ---- insert ----

(defun btree-split-index (sizes capacity total rightmost-append-p)
  "Choose the first fitting boundary closest to the balance or fill target."
  (let ((left-target (when rightmost-append-p (floor (* capacity 9) 10)))
        (left 0)
        (best nil)
        (best-difference nil))
    (loop for (size next) on sizes
          for split from 1
          while next
          do (incf left size)
             (let* ((right (- total left))
                    (difference (abs (- left (or left-target right)))))
               (when (and (<= left capacity) (<= right capacity)
                          (or (null best-difference) (< difference best-difference)))
                 (setf best split best-difference difference))))
    best))

(defun btree-split-entries (entries internal-p &optional rightmost-append-p)
  "Split ENTRIES at a fitting boundary, balancing occupied page bytes by default.
For a rightmost leaf append, use C nbtree's default 90% leaf fillfactor
as the left-page target and leave space on the right for later appends.
Include alignment and line pointers in either case. Signal 54000 if no split fits."
  (let* ((sizes (mapcar (lambda (entry)
                          (multiple-value-bind (payload field)
                              (btree-pack-key (if internal-p (car entry) (btree-leaf-entry-key entry)))
                            (declare (ignore field))
                            (+ +size-of-item-id+
                               (maxalign (+ (length payload) 2
                                            (cond (internal-p 4)
                                                  ((btree-leaf-posting-p entry)
                                                   (* 6 (btree-leaf-posting-count entry)))
                                                  (t (+ 6 (length (btree-return-tuple (first entry)))))))))))
                        entries))
         (total (reduce #'+ sizes :initial-value 0))
         (capacity (- +blcksz+ +size-of-page-header+))
         (best (btree-split-index sizes capacity total (and rightmost-append-p (not internal-p)))))
    (unless best (ereport "54000" "index entry is too large"))
    (values (subseq entries 0 best) (subseq entries best))))

(defun btree-plain-leaf-items-valid-p (page count &optional allow-tuples-p)
  "Check every line pointer and entry shape before a plain-key insertion.
The pinned path shares the portable bounds checks across direct word loads."
  (let ((upper (page-upper page)))
    (macrolet ((valid-item-p (upper start flags len read-field allow-tuples-p)
                 `(and (= ,flags +lp-normal+)
                       (btree-leaf-item-fits-p ,upper ,start ,len +blcksz+)
                       (let ((field ,read-field))
                         (cond ((logbitp 15 field) nil)
                               ((or (logbitp 14 field) (and ,allow-tuples-p (logbitp 13 field)))
                                (btree-leaf-item-shape page ,start ,len)
                                t)
                               (t (= field (- ,len 8))))))))
      #+x86-64
      (when (and (typep page '(simple-array (unsigned-byte 8) (*)))
                 (= (length page) +blcksz+)
                 (<= 0 count (floor (- +blcksz+ +size-of-page-header+) +size-of-item-id+)))
        (return-from btree-plain-leaf-items-valid-p
          (sb-sys:with-pinned-objects (page)
            (let ((sap (sb-sys:vector-sap page)))
              (loop repeat count
                    for position fixnum from +size-of-page-header+ by +size-of-item-id+
                    always (multiple-value-bind (start flags len)
                               (decode-page-line-pointer (sb-sys:sap-ref-32 sap position))
                             (valid-item-p upper start flags len (sb-sys:sap-ref-16 sap start) allow-tuples-p)))))))
      (do-page-items (page slot start flags len)
        (unless (valid-item-p upper start flags len (page-u16 page start) allow-tuples-p)
          (return-from btree-plain-leaf-items-valid-p nil)))
      t)))

(defun btree-validated-leaf-insert-slot (page key block offset)
  "Search a leaf whose item shapes were checked before the current run of plain inserts."
  (let ((count (page-lp-count page)) (key (btree-logical-key key)))
    (flet ((before-or-at-p (position)
             (let ((other-block (page-u32 page position)))
               (or (< block other-block)
                   (and (= block other-block)
                        (<= offset (page-u16 page (+ position 4))))))))
      (let ((low 1)
            (high (1+ count)))
        (loop while (< low high)
              for middle = (ash (+ low high) -1)
              do (multiple-value-bind (start flags len) (page-get-lp page middle)
                   (declare (ignore flags))
                   (let* ((field (page-u16 page start))
                          (key-length (logand field +btree-leaf-key-length-mask+))
                          (order (compare-octet-vector-to-span key page (+ start 2) key-length)))
                     (if (or (minusp order)
                             (and (zerop order)
                                  (before-or-at-p (if (logbitp 13 field)
                                                      (+ start 2 key-length)
                                                      (- (+ start len) 6)))))
                         (setf high middle)
                         (setf low (1+ middle))))))
        (when (<= low count)
          (let* ((start (page-get-lp page low))
                 (field (page-u16 page start)))
            (when (logbitp 14 field)
              (let* ((key-length (logandc2 field +btree-posting-flag+))
                     (first-tid (+ start 2 key-length)))
                (when (and (zerop (compare-octet-vector-to-span key page (+ start 2) key-length))
                           (not (before-or-at-p first-tid)))
                  (return-from btree-validated-leaf-insert-slot nil))))))
        low))))

(defun btree-plain-leaf-insert-slot (page key block offset)
  "Find a slot for a plain key without crossing an existing posting's TID range.
A segmented key, non-normal pointer or overlapping posting needs a rebuild."
  (when (btree-plain-leaf-items-valid-p page (page-lp-count page) (btree-return-tuple key))
    (btree-validated-leaf-insert-slot page key block offset)))

(declaim (inline btree-page-layout-p))

(defun btree-page-layout-p (page)
  (btree-leaf-bounds-p (page-lower page) (page-upper page) (page-u16 page +pd-special-off+)))

(defun btree-right-edge-below-bound-p (relfilenode lower)
  "Prove the physical index ends before the inclusive LOWER bound.
The caller holds the index writer lock. Exclude every earlier child without
decoding branch keys, then apply the ordinary scan predicate to the last leaf.
Return NIL when the ordinary range scan is needed."
  (multiple-value-bind (level root) (btree-read-meta relfilenode)
    (loop with block = root
          for depth from level downto 0
          do (check-for-interrupts)
             (with-buf-read-page (page relfilenode block)
               (unless page (return-from btree-right-edge-below-bound-p nil))
               (when (zerop depth)
                 (return-from btree-right-edge-below-bound-p
                   (and (= (btree-page-type page) +btree-page-leaf+)
                        (btree-page-layout-p page)
                        (loop for slot from 1 to (page-lp-count page)
                              never (btree-scan-leaf-tid page slot lower nil)))))
               (unless (= (btree-page-type page) +btree-page-internal+)
                 (return-from btree-right-edge-below-bound-p nil))
               (let ((child nil))
                 (do-live-page-items (page slot start size)
                   (multiple-value-bind (field key-end) (btree-internal-item-shape page start size 4 t)
                     (let ((key-start (+ start 2)))
                       (unless (and field (not (logbitp 15 field))
                                    (or (null child)
                                        (plusp (btree-bound-slice-order
                                                page key-start (- key-end key-start) lower))))
                         (return-from btree-right-edge-below-bound-p nil))
                       (setf child (page-u32 page key-end)))))
                 (unless child (return-from btree-right-edge-below-bound-p nil))
                 (setf block child))))))

(defun btree-plain-leaf-room-p (page key)
  (and (not (btree-segmented-payload key))
       (>= (page-free-space page)
           (+ +size-of-item-id+ (maxalign (+ (length (btree-logical-key key)) 8
                                             (length (btree-return-tuple key))))))))

(defun btree-insert-plain-leaf (page key block offset)
  "Insert into an owned leaf with room for the new tuple and its line pointer.
Return NIL without changing PAGE when the general rebuild or split is needed."
  (when (and (btree-page-layout-p page) (btree-plain-leaf-room-p page key))
    (let ((slot (btree-plain-leaf-insert-slot page key block offset)))
      (when slot
        (page-add-item page (encode-leaf-entry key block offset) :offset-number slot)))))

(defun btree-insert-branch-entries (relfilenode block)
  "Decode detached internal entries and release the read handle before descending."
  (with-buf-read-page (page relfilenode block)
    (unless page
      (ereport "XX000" "index page ~a is missing" block))
    (btree-page-entries page t)))

(defun btree-insert-page-child (page block key)
  (unless page
    (ereport "XX000" "index page ~a is missing" block))
  (let ((count (page-lp-count page)))
    (multiple-value-bind (bound position) (btree-branch-bound page (btree-logical-key key) count t)
      (if position
          (values (page-u32 page position) (= bound (1+ count)) bound)
          (let ((entries (btree-page-entries page t)))
            (unless entries (ereport "XX001" "empty B-tree internal page"))
            (let ((remaining (nthcdr (nth-value 1 (btree-equal-child-range entries key)) entries)))
              (values (cdar remaining) (null (cdr remaining)))))))))

(defun btree-insert-branch-child (relfilenode block key &optional scratch)
  "Return the child, whether it is last, and the slot after it for an encoded search."
  (with-buf-read-page (page relfilenode block :main scratch)
    (btree-insert-page-child page block key)))

(defun btree-try-plain-insert (relfilenode block page key tid-block tid-off)
  "Insert into an owned plain leaf and write it.
Return NIL when the general insertion path is needed."
  (when (btree-insert-plain-leaf page key tid-block tid-off)
    (buf-write relfilenode block page :main :insert-leaf)
    (mark-dirty relfilenode)
    t))

(defun btree-compare-packed-key-spans (left left-start left-size right right-start right-size)
  "Compare packed key slices in unsigned byte order.
Walk the validated spans directly to avoid generic sequence dispatch."
  (declare (type (simple-array (unsigned-byte 8) (*)) left right)
           (type fixnum left-start left-size right-start right-size)
           (optimize (speed 3) (safety 1)))
  (loop for index fixnum from 0 below (min left-size right-size)
        for a = (aref left (the fixnum (+ left-start index)))
        for b = (aref right (the fixnum (+ right-start index)))
        unless (= a b) return (- a b)
          finally (return (- left-size right-size))))

(declaim (inline btree-packed-leaf-item))

(defun btree-packed-leaf-item (page incoming slot index)
  "Return the source, offset and size at one-based INDEX after inserting
INCOMING at SLOT on a validated leaf. Neither source is modified."
  (if (= index slot)
      (values incoming 0 (length incoming))
      (multiple-value-bind (start flags size)
          (page-get-lp page (if (< index slot) index (1- index)))
        (declare (ignore flags))
        (values page start size))))

(defun btree-packed-leaf-split (page key tid-block tid-off rightmost-p)
  "Split unsegmented keys without decoding their values. A typed
entry always owns its TID, so equal keys need only an order check.
Use the decoded path when singletons could form a posting instead."
  (unless (and (not (btree-segmented-payload key)) (btree-page-layout-p page))
    (return-from btree-packed-leaf-split nil))
  (let* ((slot (btree-plain-leaf-insert-slot page key tid-block tid-off))
         (count (page-lp-count page)))
    (unless slot (return-from btree-packed-leaf-split nil))
    (let ((incoming (encode-leaf-entry key tid-block tid-off))
          (typed (btree-return-tuple key))
          (capacity (- +blcksz+ +size-of-page-header+))
          (sizes nil)
          (total 0)
          (last-source nil)
          (last-start 0)
          (last-size 0)
          (last-singleton nil))
      (loop for index from 1 to (1+ count)
            do (multiple-value-bind (source start length) (btree-packed-leaf-item page incoming slot index)
                 (let* ((field (page-u16 source start))
                        (key-start (+ start 2))
                        (key-size (logand field +btree-leaf-key-length-mask+))
                        (singleton (not (logbitp 14 field)))
                        (size (+ +size-of-item-id+ (maxalign length))))
                   (when (and typed (not (logbitp 13 field)))
                     (return-from btree-packed-leaf-split nil))
                   (when last-source
                     (let ((order (btree-compare-packed-key-spans
                                   last-source last-start last-size source key-start key-size)))
                       (when (or (plusp order)
                                 (and (zerop order) singleton last-singleton
                                      (or (not typed)
                                          (> (btree-read-packed-tid last-source (+ last-start last-size))
                                             (btree-read-packed-tid source (+ key-start key-size))))))
                         (return-from btree-packed-leaf-split nil))))
                   (setf last-source source last-start key-start
                         last-size key-size last-singleton singleton)
                   (push size sizes)
                   (incf total size))))
      ;; Fragmentation can leave insufficient contiguous space on a page
      ;; whose compacted form still fits all items.
      (when (> total capacity)
        (let ((split (btree-split-index (nreverse sizes) capacity total
                                        (and rightmost-p (= slot (1+ count))))))
          (when split
            (let ((left (btree-new-page nil)) (right (btree-new-page nil)) (separator nil))
              (loop for index from 1 to (1+ count)
                    do (multiple-value-bind (source start length) (btree-packed-leaf-item page incoming slot index)
                         (unless (page-add-item (if (<= index split) left right)
                                                source :start start :end (+ start length))
                           (return-from btree-packed-leaf-split nil))
                         (when (= index (1+ split))
                           (let* ((key-start (+ start 2))
                                  (key-size (logand (page-u16 source start) +btree-leaf-key-length-mask+)))
                             (setf separator (subseq source key-start (+ key-start key-size)))))))
              (values left right separator))))))))

(defun btree-stage-split-pages (relfilenode block old-page new-page separator)
  "Transfer both private sibling pages to the caller's WAL batch."
  (buf-write relfilenode block old-page :main :take-ownership)
  (let ((new-block (buf-nblocks relfilenode)))
    (buf-write relfilenode new-block new-page :main :take-ownership)
    (btree-record-mutation relfilenode)
    (wal-mark-btree-split)
    (mark-dirty relfilenode)
    (values t separator new-block)))

(defun btree-stage-split (relfilenode block old-entries new-entries internal-p)
  "Validate both sibling pages before staging them in the caller's WAL batch."
  (let ((old-page (btree-page-build old-entries internal-p))
        (new-page (btree-page-build new-entries internal-p)))
    (unless (and old-page new-page)
      (ereport "54000" (if internal-p
                           "index internal entry is too large"
                           "index entry is too large")))
    (btree-stage-split-pages
     relfilenode block old-page new-page
     (if internal-p (caar new-entries) (btree-leaf-entry-key (first new-entries))))))

(defvar *btree-posting-scratch-cell* nil
  "The statement owns this cell. Its CAR holds a page allocated on the first posting rebuild.")

(defun btree-rebuild-packed-leaf (page key tid-block tid-off)
  "Return a rebuilt plain leaf, or NIL for the decoded insertion path.
Keep existing postings in packed form so rebuilding a page does not expand
all of their TIDs. Combine adjacent singletons only when needed to fit."
  (unless (and (not (btree-storage-key-p key)) (btree-page-layout-p page))
    (return-from btree-rebuild-packed-leaf nil))
  (let* ((slot (btree-plain-leaf-insert-slot page key tid-block tid-off))
         (count (1+ (page-lp-count page))))
    (unless slot (return-from btree-rebuild-packed-leaf nil))
    (let ((incoming (encode-leaf-entry key tid-block tid-off))
          (capacity (- +blcksz+ +size-of-page-header+))
          (total 0)
          (dedup-possible-p nil)
          (previous-source nil) (previous-key-start 0) (previous-key-size 0)
          (previous-tid 0) (previous-singleton-p nil))
      (flet ((same-singleton-p (source key-start key-size index)
               (multiple-value-bind (next start size) (btree-packed-leaf-item page incoming slot index)
                 (declare (ignore size))
                 (let ((field (page-u16 next start)))
                   (and (= field key-size)
                        (zerop (btree-compare-packed-key-spans
                                source key-start key-size next (+ start 2) field)))))))
        (loop for index from 1 to count
              do (multiple-value-bind (source start length) (btree-packed-leaf-item page incoming slot index)
                   (let* ((field (page-u16 source start))
                          (key-size (logandc2 field +btree-posting-flag+))
                          (key-start (+ start 2))
                          (singleton-p (not (logbitp 14 field))))
                     ;; Compare this span's first TID with the previous span's last.
                     (when previous-source
                       (let ((order (btree-compare-packed-key-spans
                                     previous-source previous-key-start previous-key-size
                                     source key-start key-size)))
                         (when (or (plusp order)
                                   (and (zerop order)
                                        (> previous-tid (btree-read-packed-tid source (+ key-start key-size)))))
                           (return-from btree-rebuild-packed-leaf nil))
                         (when (and (zerop order) singleton-p previous-singleton-p
                                    (>= (btree-posting-span-limit key-size) 2))
                           (setf dedup-possible-p t))))
                     (setf previous-source source
                           previous-key-start key-start
                           previous-key-size key-size
                           previous-tid (btree-read-packed-tid source (- (+ start length) 6))
                           previous-singleton-p singleton-p)
                     (incf total (+ +size-of-item-id+ (maxalign length))))))
        (unless (or (<= total capacity) dedup-possible-p)
          (return-from btree-rebuild-packed-leaf nil))
        (let ((replacement (btree-new-page nil))
              (scratch (car *btree-posting-scratch-cell*))
              (dedup-p (> total capacity))
              (upper +blcksz+)
              (slots 0))
          (declare (type fixnum upper slots) (inline maxalign page-set-lp page-set-u32))
          (loop with index = 1 while (<= index count)
                do (multiple-value-bind (source start length) (btree-packed-leaf-item page incoming slot index)
                     (let* ((field (page-u16 source start))
                            (key-start (+ start 2))
                            (group (if (and dedup-p (not (logbitp 14 field)))
                                       (loop for next from (1+ index)
                                               below (min (1+ count) (+ index (btree-posting-span-limit field)))
                                             while (same-singleton-p source key-start field next)
                                             count t into adjacent
                                             finally (return (1+ adjacent)))
                                       1)))
                       (when (> group 1)
                         (let ((key-end (+ 2 field)))
                           (unless scratch
                             (setf scratch (make-page))
                             (when *btree-posting-scratch-cell*
                               (setf (car *btree-posting-scratch-cell*) scratch)))
                           (replace scratch source :start2 start :end2 (+ start key-end))
                           (page-set-u16 scratch 0 (logior +btree-posting-flag+ field))
                           (dotimes (i group)
                             (multiple-value-bind (member member-start member-length) (btree-packed-leaf-item page incoming slot (+ index i))
                               (replace scratch member :start1 (+ key-end (* i 6))
                                                       :start2 (- (+ member-start member-length) 6)
                                                       :end2 (+ member-start member-length))))
                           (setf source scratch start 0 length (+ key-end (* group 6)))))
                       ;; A fresh page cannot recover space through compaction.
                       ;; Reserve both the line pointer and the aligned tuple before copying.
                       (incf slots)
                       (when (< (- upper (maxalign length))
                                (+ +size-of-page-header+ (* slots +size-of-item-id+)))
                         (return-from btree-rebuild-packed-leaf nil))
                       (setf upper (copy-normal-page-item source replacement slots start length upper))
                       (incf index group))))
          (setf (page-lower replacement) (+ +size-of-page-header+ (* slots +size-of-item-id+))
                (page-upper replacement) upper)
          replacement)))))

(declaim (inline btree-singleton-entry-fits-p))

(defun btree-singleton-entry-fits-p (key)
  "Check whether KEY and its TID can stand on an otherwise empty leaf."
  (<= (+ +size-of-item-id+ (maxalign (+ 8 (length (btree-pack-key key)) (length (btree-return-tuple key)))))
      (- +blcksz+ +size-of-page-header+)))

(defun btree-insert-downlink (node block slot child separator new-block)
  "Insert the new right sibling just after CHILD, as in _bt_insertonpg.
The writer lock keeps SLOT valid throughout the child split. Check the
old entries before copying them unchanged. A missing slot, compressed
separator or full page still needs the decoded rebuild."
  (let ((page (buf-read node block)))
    (unless (and page (= (btree-page-type page) +btree-page-internal+)
                 (btree-page-layout-p page)
                 (<= 2 slot (1+ (page-lp-count page))))
      (return-from btree-insert-downlink nil))
    (do-page-items (page i start flags size)
      (unless (= flags +lp-normal+) (return-from btree-insert-downlink nil))
      (multiple-value-bind (field end) (btree-internal-item-shape page start size 4)
        (when (or (logbitp 15 field)
                  (and (= i (1- slot)) (/= child (page-u32 page end))))
          (return-from btree-insert-downlink nil))))
    (when (page-add-item page (encode-internal-entry separator new-block) :offset-number slot)
      (buf-write node block page :main :take-ownership)
      (mark-dirty node)
      t)))

(defun btree-insert-rec (relfilenode level block key tid-block tid-off rightmost-p &optional branch-scratch)
  "Return split details and a rightmost leaf after a non-splitting plain insert.
A true fifth value certifies that no leaf split occurred anywhere below,
even when rebuilding a full leaf. A parent can absorb a split without
splitting itself, so the first value alone cannot certify leaf hints.
RIGHTMOST-P means descent used the last child of every ancestor."
  (if (zerop level)
      (let ((page (buf-read relfilenode block)))
        (unless page
          (ereport "XX000" "index page ~a is missing" block))
        (when (btree-try-plain-insert relfilenode block page key tid-block tid-off)
          (return-from btree-insert-rec (values nil nil nil (and rightmost-p block) t)))
        ;; A posting may reuse an older key's compressed representation.
        ;; Check that the incoming key can stand alone before deduplication.
        (unless (btree-singleton-entry-fits-p key)
          (ereport "54000" "index entry is too large"))
        (multiple-value-bind (left right separator)
            (btree-packed-leaf-split page key tid-block tid-off rightmost-p)
          (when left
            (return-from btree-insert-rec
              (btree-stage-split-pages relfilenode block left right separator))))
        (let ((built (btree-rebuild-packed-leaf page key tid-block tid-off)))
          (when built
            (buf-write relfilenode block built :main :take-ownership)
            (mark-dirty relfilenode)
            (return-from btree-insert-rec (values nil nil nil nil t))))
        (multiple-value-bind (entries postings-p) (btree-page-entries page nil t)
          (let* ((new-entry (list key tid-block tid-off))
                 (all (if postings-p
                          (btree-insert-packed-leaf-entry entries new-entry)
                          (sort (cons new-entry entries) #'leaf-entry-less-p)))
                 (rightmost-append-p (and rightmost-p (eq new-entry (car (last all)))))
                 (built (btree-page-build all nil)))
            (unless built
              (let ((packed (btree-pack-leaf-entries all)))
                (when packed
                  (setf all packed
                        built (btree-page-build all nil)))))
            (if built
                (progn
                  (buf-write relfilenode block built :main :take-ownership)
                  (mark-dirty relfilenode)
                  (values nil nil nil nil t))
                (multiple-value-bind (old-entries new-entries)
                    (btree-split-entries all nil rightmost-append-p)
                  (btree-stage-split relfilenode block old-entries new-entries nil))))))
      (multiple-value-bind (child last-child-p sibling-slot)
          (btree-insert-branch-child relfilenode block key branch-scratch)
        (multiple-value-bind (split-p sep new-block rightmost-leaf stable-p)
            (btree-insert-rec relfilenode (1- level) child
                              key tid-block tid-off (and rightmost-p last-child-p) branch-scratch)
          (cond ((not split-p)
                 ;; Only encoded searches certify the same probes for a larger key.
                 (values nil nil nil (and sibling-slot rightmost-leaf) stable-p))
                ((and sibling-slot (btree-insert-downlink relfilenode block sibling-slot child sep new-block))
                 (values nil nil nil))
                (t
                 (let* ((entries (btree-insert-branch-entries relfilenode block))
                        (chosen-index (nth-value 1 (btree-equal-child-range entries key)))
                        (all (append (subseq entries 0 (1+ chosen-index))
                                     (list (cons sep new-block))
                                     (subseq entries (1+ chosen-index))))
                        (built (btree-page-build all t)))
                   (if built
                       (progn
                         (buf-write relfilenode block built :main :take-ownership)
                         (mark-dirty relfilenode)
                         (values nil nil nil))
                       (multiple-value-bind (old-entries new-entries)
                           (btree-split-entries all t)
                         (btree-stage-split relfilenode block old-entries new-entries t))))))))))

(defstruct btree-insert-route
  "Insertion hints for one series of writes to an index.
Hold the writer lock and use this route for every insertion into the index
during the series. Discard the route if an enclosing WAL batch aborts.
ROOT-BLOCK is NIL until the first metapage read.
CHECKED-LEAVES holds target blocks by row from batch uniqueness probes
or a build descent. Rebuilding the contents of a leaf leaves its block
and parent downlinks intact. Any split invalidates the remaining hints."
  checked-leaves
  rightmost-leaf
  last-key
  root-level
  root-block)

(defun btree-insert-unlocked (relfilenode key tid-block tid-off &optional checked-leaf branch-scratch route)
  "Insert under the caller's writer lock.
CHECKED-LEAF is the target of an equality probe or build descent for KEY
under the same writer lock.
BRANCH-SCRATCH belongs to the writer and is reused after each branch read.
ROUTE belongs to this index until the writer lock is released. It caches the
metapage root block and level and records the last-child route for increasing keys."
  (let* ((rightmost (and route (btree-insert-route-rightmost-leaf route)
                         (key< (btree-insert-route-last-key route) key)
                         (btree-insert-route-rightmost-leaf route)))
         (target (or rightmost checked-leaf))
         (next-rightmost nil)
         (meta-level nil)
         (meta-root nil))
    (with-wal-page-batch
      (if (and target
               (let ((page (buf-read relfilenode target)))
                 (and page (btree-try-plain-insert relfilenode target page key tid-block tid-off))))
          (setf next-rightmost rightmost)
          (multiple-value-bind (level root)
              (if (and route (btree-insert-route-root-block route))
                  (values (btree-insert-route-root-level route)
                          (btree-insert-route-root-block route))
                  (btree-read-meta relfilenode))
            (setf meta-level level meta-root root)
            (multiple-value-bind (split-p sep new-block leaf stable-p)
                (btree-insert-rec relfilenode level root key tid-block tid-off t branch-scratch)
              (setf next-rightmost leaf)
              (when (and route (not stable-p))
                (setf (btree-insert-route-checked-leaves route) nil))
              (when split-p
                (wal-mark-btree-split)
                (let* ((new-root (buf-nblocks relfilenode))
                       (root-page (btree-page-build
                                   (list (cons (empty-key) root)
                                         (cons sep new-block))
                                   t)))
                  (unless root-page
                    (ereport "54000" "index root is too large"))
                  (buf-write relfilenode new-root root-page :main :take-ownership)
                  (btree-write-meta relfilenode (1+ level) new-root)
                  (setf meta-level (1+ level) meta-root new-root))))))
      ;; Count every insertion for scan invalidation, including plain appends.
      (btree-record-mutation relfilenode))
    (when route
      (setf (btree-insert-route-rightmost-leaf route) next-rightmost
            (btree-insert-route-last-key route) (when next-rightmost key))
      (when meta-root
        (setf (btree-insert-route-root-level route) meta-level
              (btree-insert-route-root-block route) meta-root))))
  (values))

(defun btree-append-rightmost-run (node route keys position stride tids)
  "Return the number of consecutive increasing keys added to the rightmost leaf.
The caller holds the writer lock across the previous insertion and this run.
If the first insertion lands inside the leaf, stop after that one key.
Only extend the page after validating its last slot. Each subsequent key
must strictly exceed its predecessor so no equal-key TID can intervene."
  (let ((target (btree-insert-route-rightmost-leaf route))
        (last (btree-insert-route-last-key route))
        (added 0))
    (when (and target tids (key< last (svref keys position)))
      (with-wal-page-batch
        (let* ((page (buf-read node target))
               (key (svref keys position))
               (slot (and page (btree-insert-plain-leaf page key (caar tids) (cdar tids)))))
          (when slot
            (setf added 1 last key)
            (when (= slot (page-lp-count page))
              (loop for (block . offset) in (cdr tids)
                    for i from (+ position stride) by stride
                    for next = (svref keys i)
                    while (and (key< last next) (btree-plain-leaf-room-p page next))
                    while (page-add-item page (encode-leaf-entry next block offset))
                    do (incf added)
                       (setf last next)))
            (buf-write node target page :main :insert-leaf)
            (mark-dirty node)
            (btree-record-mutation node added))))
      (setf (btree-insert-route-last-key route) last))
    added))

(defun btree-fill-checked-leaf (node target first-key visit)
  "Let VISIT offer entries for one checked leaf under the writer lock.
Stop at the first refusal. Only plain insertions preserve the validated
item shapes and the routes to other leaves."
  (declare (dynamic-extent visit))
  (let ((added 0))
    (with-wal-page-batch
      (let ((page (buf-read node target)))
        (when (and page (btree-page-layout-p page)
                   (btree-plain-leaf-room-p page first-key)
                   (btree-plain-leaf-items-valid-p page (page-lp-count page) (btree-return-tuple first-key)))
          (flet ((offer (key tid &optional checked-slot)
                   (let ((slot (and (btree-plain-leaf-room-p page key)
                                    (or checked-slot (btree-validated-leaf-insert-slot page key (car tid) (cdr tid))))))
                     (when (and slot (page-add-item page (encode-leaf-entry key (car tid) (cdr tid))
                                                    :offset-number slot))
                       (incf added)))))
            (declare (dynamic-extent #'offer))
            (funcall visit #'offer))
          (when (plusp added)
            (buf-write node target page :main :insert-leaf)
            (mark-dirty node)
            (btree-record-mutation node added)))))
    added))

(defun btree-insert-checked-run (node leaves row keys position stride tids)
  "Consume consecutive probes for one leaf. Leave singletons to the scalar writer."
  (let ((target (svref leaves row)))
    (if (and target (cdr tids) (eql target (svref leaves (1+ row))))
        (btree-fill-checked-leaf
         node target (svref keys position)
         (lambda (offer)
           (loop for tid in tids for i from position by stride for j from row
                 while (and (eql target (svref leaves j)) (funcall offer (svref keys i) tid)))))
        0)))

(defstruct btree-insert-groups
  heads links slots
  (direction nil :type (member nil -1 1) :read-only t))

(declaim (inline btree-extend-key-order))

(defun btree-extend-key-order (order before after)
  "Return 1 or -1 while keys stay strictly ordered. Start with NIL.
A tie or reversal ends the ordered prefix and returns zero."
  (let ((step (key-compare after before)))
    (if (or (null order) (= step order)) step 0)))

(defun btree-key-batch-direction (keys)
  "Return 1 or -1 only for strict key order, which also proves distinctness."
  (loop with order = nil
        for i from 1 below (length keys)
        do (setf order (btree-extend-key-order order (svref keys (1- i)) (svref keys i)))
           (when (zerop order) (return nil))
        finally (return order)))

(defun btree-absent-key-slot (page count key gap direction)
  "Return the insertion gap only for a physically absent key.
On an unchanged leaf, the next key in strict order can start at the last
gap. Check up to three neighbors for dense runs before binary search.
A physical match or an unused slot makes the proof inconclusive."
  (declare (inline btree-compare-page-key)
           (type (or null fixnum) gap)
           (type (member nil 1 -1) direction))
  (when (and gap direction)
    (loop repeat 3
          for slot = (if (plusp direction) gap (1- gap))
          do (unless (<= 1 slot count) (return-from btree-absent-key-slot gap))
             (let ((order (btree-compare-page-key page slot key 6 count)))
               (cond ((or (null order) (zerop order)) (return-from btree-absent-key-slot nil))
                     ((/= order direction) (return-from btree-absent-key-slot gap))
                     (t (incf gap direction))))))
  (multiple-value-bind (slot match) (btree-page-key-lower-bound page count key 1 (1+ count) 6)
    (unless match slot)))

(defun btree-probe-insert-groups (node keys)
  "Check a batch of unique octet keys while holding the index writer lock.
Group by downlink at each level to borrow each page once. Retain strict
order, row links and original lower bounds. Ambiguous routes, repeated
keys and physical matches need the ordinary visibility-aware path."
  (multiple-value-bind (level root) (btree-read-meta node)
    (let* ((size (length keys))
           (direction (btree-key-batch-direction keys))
           (heads (make-hash-table :size size))
           (links (make-array size))
           (targets (make-array size :initial-element root))
           (scratch *btree-equality-probe-pages*))
      (flet ((regroup ()
               (clrhash heads)
               (loop for i downfrom (1- size) to 0
                     for target = (svref targets i)
                     do (setf (svref links i) (gethash target heads)
                              (gethash target heads) i))))
        (regroup)
        (loop for depth downfrom level to 0
              for leaf-p = (zerop depth)
              do (call-with-buf-read-page-cache
                  node
                  (lambda (read-page)
                    (maphash
                     (lambda (block first)
                       (let ((page (funcall read-page block)))
                         (unless page (ereport "XX000" "index page ~a is missing" block))
                         ;; REGROUP preserves input order on each page.
                         (loop with gap = nil
                               with count = (and leaf-p (page-lp-count page))
                               for i = first then (svref links i) while i
                               for key = (svref keys i)
                               for target = (if leaf-p
                                                (setf gap (btree-absent-key-slot page count key gap direction))
                                                (btree-equal-page-children page key))
                               do (unless (integerp target)
                                    (return-from btree-probe-insert-groups nil))
                                  (setf (svref targets i) target))))
                     heads))
                  (when scratch (if leaf-p (btree-probe-leaf-scratch scratch) (btree-probe-branch scratch))))
              unless leaf-p do (regroup)))
      (unless direction
        (let ((seen (make-hash-table :size size :test #'equalp :hash-function #'wal-crc32)))
          (loop for key across keys
                do (when (gethash key seen) (return-from btree-probe-insert-groups nil))
                   (setf (gethash key seen) t))))
      (make-btree-insert-groups :heads heads :links links :slots targets :direction direction))))

(defun btree-adjusted-insert-slot (keys slots links start i)
  "Shift the original gap by earlier plain inserts on this leaf.
Keys in the same gap are distinct and must be compared directly."
  (let ((at (svref slots i)))
    (+ at (loop for j = start then (svref links j) until (= i j)
                for other = (svref slots j)
                count (or (< other at)
                          (and (= other at) (key< (svref keys j) (svref keys i))))))))

(defun btree-offer-checked-group (keys groups start pending offer)
  "Reuse the original insertion gaps for distinct, physically absent keys.
Regrouping preserves strict batch order. Otherwise track this leaf's
ordered prefix. Earlier inserts shift every ascending gap and no descending
gap. After a turn, adjust only short prefixes before searching the page."
  (let ((links (btree-insert-groups-links groups))
        (slots (btree-insert-groups-slots groups))
        (direction (btree-insert-groups-direction groups)))
    (loop with order = direction
          for i = start then next while i
          for rank from 0
          for next = (svref links i)
          for key = (svref keys i)
          for gap = (svref slots i)
          for slot = (case order
                       ((nil -1) gap)
                       (1 (+ gap rank))
                       (0 (when (< rank 16) (btree-adjusted-insert-slot keys slots links start i))))
          while (funcall offer key (svref pending i) slot)
          do (setf (svref pending i) nil)
             (when (and next (null direction) (not (eql order 0)))
               (setf order (btree-extend-key-order order key (svref keys next)))))))

(defun btree-insert-checked-groups (node groups keys tids scratch)
  "Consume GROUPS before releasing the writer lock or splitting a leaf.
Retry every unconsumed suffix in input order by descending from the root."
  (let ((slots (btree-insert-groups-slots groups))
        (pending (coerce tids 'simple-vector)))
    (maphash
     (lambda (target start)
       (btree-fill-checked-leaf
        node target (svref keys start)
        (lambda (offer)
          (btree-offer-checked-group keys groups start pending offer))))
     (btree-insert-groups-heads groups))
    (let ((first (position-if #'identity pending)))
      (when first
        ;; The first refusal often needs a split. Finish it before
        ;; routing the remaining keys from the current root.
        (let ((tid (svref pending first)))
          (btree-insert-unlocked node (svref keys first) (car tid) (cdr tid) nil scratch))
        (let* ((start (1+ first))
               (count (count-if #'identity pending :start start)))
          (when (plusp count)
            (let* ((remaining (make-array count))
                   (entries (loop with index = 0 for i from start below (length pending)
                                  for tid = (svref pending i) when tid
                                  do (setf (svref remaining index) (svref keys i)) (incf index)
                                  and collect tid)))
              ;; After the first scalar write the old lower bounds are unusable.
              ;; Reuse their vector only as storage for fresh downlinks.
              (btree-insert-routed-batch node remaining entries scratch slots)))))))
  (values))

(defun btree-insert-batch-unlocked (node route keys position stride tids scratch &optional refresh)
  "Insert one index's column of the prepared key matrix in input order.
The writer lock protects ROUTE through every page batch and split.
REFRESH may reroute the unwritten suffix when a scalar write invalidates
the checked downlinks, even if the root did not change."
  (loop with row = 0
        while tids
        for leaves = (btree-insert-route-checked-leaves route)
        for added = (cond (leaves (btree-insert-checked-run node leaves row keys position stride tids))
                          ((btree-insert-route-rightmost-leaf route)
                           (btree-append-rightmost-run node route keys position stride tids))
                          (t 0))
        do (when (zerop added)
             (btree-insert-unlocked node (svref keys position) (caar tids) (cdar tids)
                                    (and leaves (svref leaves row)) scratch route)
             (when (and refresh leaves (cdr tids) (null (btree-insert-route-checked-leaves route)))
               (funcall refresh (1+ row)))
             (setf added 1))
           (setf tids (nthcdr added tids))
           (incf row added)
           (incf position (* added stride)))
  (values))

(defun btree-try-build-posting (node posting)
  "Try the longest prefix that fits in the leaf's free space during a single-writer build.
Return the TID count, zero for a full plain leaf or NIL for scalar insertion."
  (let* ((key (btree-leaf-posting-key posting))
         (entries (btree-leaf-posting-entries posting))
         (first (car entries)))
    (with-wal-page-batch
      (multiple-value-bind (level block) (btree-read-meta node)
        (loop repeat level do (setf block (btree-insert-branch-child node block key)))
        (let* ((page (buf-read node block))
               (count (and page (btree-page-layout-p page)
                           (min (btree-leaf-posting-count posting)
                                (btree-posting-span-limit (length key) (page-free-space page)))))
               (slot (and count (btree-plain-leaf-insert-slot page key (second first) (third first))))
               (last (when (and slot (>= count 2)) (nth (1- count) entries))))
          (cond ((null slot) nil)
                ((null last) 0)
                ((and (eql slot (btree-validated-leaf-insert-slot page key (second last) (third last)))
                      (page-add-item page (encode-leaf-posting posting count) :offset-number slot))
                 (buf-write node block page :main :take-ownership)
                 (mark-dirty node)
                 (btree-record-mutation node count)
                 count)))))))

(defun btree-insert-build-posting (node posting)
  "Consume a private posting. Retry after a scalar insert can split or compact
a full leaf. On overlap or segmented keys, finish the entire run individually."
  (loop for left = (btree-leaf-posting-count posting)
        for entries = (btree-leaf-posting-entries posting)
        for added = (and (> left 1) (btree-try-build-posting node posting))
        do (cond ((null added)
                  (loop for (key block offset) in entries
                        do (btree-insert-unlocked node key block offset))
                  (return))
                 ((= added left) (return))
                 ((zerop added)
                  (destructuring-bind (key block offset) (car entries)
                    (btree-insert-unlocked node key block offset))
                  (setf added 1)))
           (setf (btree-leaf-posting-count posting) (- left added)
                 (btree-leaf-posting-entries posting) (nthcdr added entries))))

(defun btree-route-batch-leaves (node keys leaves start scratch)
  "Fill LEAVES from START through the end of the key batch in input order.
Restart from the current root even if only a leaf appears to have split.
All branch borrows end before the caller resumes writes."
  (multiple-value-bind (level root) (btree-read-meta node)
    (fill leaves root :start start :end (length keys))
    (loop repeat level do
      (call-with-buf-read-page-cache
       node
       (lambda (read-page)
         (loop for i from start below (length keys)
               for block = (svref leaves i)
               do (setf (svref leaves i)
                        (btree-insert-page-child (funcall read-page block) block (svref keys i)))))
       scratch)))
  leaves)

(defun btree-insert-routed-batch (node keys tids scratch leaves &key sorted-p)
  "Route a dense batch from the current root under the index writer lock.
After a split recompute at most one batch worth of downlinks in total.
Only sorted builds can use matching old endpoints to predict a single
leaf run and let the rightmost append path handle it. Unordered inserts
can cross many leaves or run backwards even within one old leaf."
  (let* ((count (length keys))
         (route (make-btree-insert-route
                 :checked-leaves (when (> count 1)
                                   (btree-route-batch-leaves node keys leaves 0 scratch))))
         (budget count))
    (flet ((refresh (start)
             (let ((remaining (- count start)))
               (when (and (<= 2 remaining budget)
                          (or (not sorted-p)
                              (/= (svref leaves start) (svref leaves (1- count)))))
                 (decf budget remaining)
                 (setf (btree-insert-route-checked-leaves route)
                       (btree-route-batch-leaves node keys leaves start scratch))))))
      (declare (dynamic-extent #'refresh))
      (btree-insert-batch-unlocked node route keys 0 1 tids scratch #'refresh))))

(defun btree-insert-grouped-build-batch (node keys count tids)
  "Order a nonunique build batch by key and route one level at a time.
Equal keys retain physical TID order. Ordered probes share a branch
page until the next downlink, including when dirty pages have spilled."
  (let* ((rows (loop for tid in tids for i from 0 collect (cons (svref keys i) tid)))
         (ordered (stable-sort rows #'key< :key #'car))
         (grouped (make-array count))
         (scratch (make-buf-spill-read-cache :spill-only-p t)))
    ;; Reuse the sorted list spine for the writer's parallel TID list.
    (loop for cell on ordered for i from 0
          do (setf (svref grouped i) (caar cell)
                   (car cell) (cdar cell)))
    (btree-insert-routed-batch node grouped ordered scratch (make-array count) :sorted-p t)))

(defun btree-insert-build-batch (node keys count tids unique remaining)
  "Pack dense duplicates in a bounded nonunique build batch under the writer lock.
Sample both halves before packing. Group unordered plain keys by leaf
when there is room for the sort and routing vectors. Allow
128 bytes per row for the three-cell entry, list cells and posting groups.
Unique checks and ordinary DML require their original insertion order.
Return true only when packing halved the item count, so the caller
can amortize later descents over longer runs of repeated keys."
  (flet ((repeats-p (start)
           (loop for i from (1+ start) below (min count (+ start 17))
                   thereis (key= (svref keys start) (svref keys i)))))
    (let ((packed
            (when (and (not unique) (>= remaining (* count 128))
                       (repeats-p 0) (repeats-p (floor count 2)))
              (btree-pack-leaf-entries
               (sort (loop for (block . offset) in tids for i from 0
                           collect (list (svref keys i) block offset))
                     #'leaf-entry-less-p)))))
      ;; Keep the routed writer unless packing removes at least half the items.
      (cond ((and packed (<= (* 2 (length packed)) count))
             (dolist (entry packed)
               (if (btree-leaf-posting-p entry)
                   (btree-insert-build-posting node entry)
                   (btree-insert-unlocked node (first entry) (second entry) (third entry))))
             t)
            ((and (not unique) (not packed)
                  ;; Two conses and two pointer slots per key. A spilled
                  ;; branch can require one shared scratch page.
                  (>= remaining (+ +blcksz+ 256 (* count 48)))
                  ;; Sample only. Rechecking an entire increasing batch
                  ;; duplicates the rightmost writer's comparisons.
                  (loop for i from 1 below (min count 17)
                          thereis (key< (svref keys i) (svref keys (1- i)))))
             (btree-insert-grouped-build-batch node keys count tids)
             nil)
            (t (btree-insert-batch-unlocked node (make-btree-insert-route) keys 0 1 tids nil)
               nil)))))

(defun btree-private-build-key-p (key)
  "Keep compressed keys on the posting-aware path and leave room for
multiple downlinks on every full internal page."
  (and (not (btree-storage-key-p key))
       (<= (length key) (floor +blcksz+ 3))))

(defun btree-pack-private-postings (entries)
  "Coalesce plain (key . packed-TID) cells in stable heap order.
Reuse the first cell for each group. Its cdr holds a complete leaf
item instead of a packed TID. Ordinary posting lists use three-cell
entries, which would require rebuilding every input TID here."
  (loop for tail on entries
        for key = (caar tail)
        for index from 0
        when (zerop (logand index 1023)) do (check-for-interrupts)
          when (and (cdr tail) (key= key (caadr tail)))
            do (let* ((limit (btree-posting-tid-limit key))
                      (count (loop for (other) in tail repeat (max 0 limit)
                                   while (key= key other) count t)))
                 (when (> count 1)
                   (multiple-value-bind (item start) (btree-allocate-posting-item key count)
                     (loop for (nil . tid) in tail repeat count for pos from start by 6
                           do (btree-write-packed-tid item pos tid))
                     (setf (cdar tail) item
                           (cdr tail) (nthcdr count tail))))))
  entries)

(defun btree-build-private-level (relfilenode entries level first-block &optional next-leaf)
  "Pack a sorted level into private pages and return its parent downlinks.
Leaves start at block one, replacing the empty root. Internal pages keep
their first child's low key, as in BTREE-STAGE-SPLIT. A parent needs at
least two children per full page so that successive levels converge.
For a merged leaf stream, the key and leaf bytes expire at the next
pull. Copy the first key for the parent before appending the page."
  (let* ((internal-p (plusp level))
         (capacity (- +blcksz+ +size-of-page-header+))
         (reserve (floor (* capacity (if internal-p 3 1)) 10))
         (block first-block)
         (workspace (unless internal-p (list nil)))
         (parents nil))
    (loop while entries
          for low = (if next-leaf (copy-seq (caar entries)) (caar entries))
          for page = (btree-new-page internal-p)
          do (check-for-interrupts)
             (loop while entries
                   while (btree-append-entry page (car entries) internal-p workspace)
                   do (if next-leaf
                          (unless (setf (car entries) (funcall next-leaf)) (setf entries nil))
                          (pop entries))
                   until (< (page-free-space page) reserve))
             (when (or (zerop (page-lp-count page))
                       (and internal-p entries (< (page-lp-count page) 2)))
               (ereport "54000" "index entry is too large"))
             (with-wal-page-batch
               (buf-write relfilenode block page :main :recycle))
             (push (cons low block) parents)
             (incf block))
    (values (nreverse parents) block)))

(defun btree-build-private (relfilenode entries &key detached-p next-leaf)
  "Load ordered leaf entries into an empty replacement or detached index.
DETACHED-P requires the unpublished relfile owned by CREATE INDEX.
NEXT-LEAF supplies remaining entries in key and physical TID order.
Only the owning transaction can see the pages before the root is installed.
The caller discards the fork on error."
  (with-btree-relation-lock (relfilenode)
    (unless (and entries (or detached-p (current-relation-replacement relfilenode :main))
                 (= (buf-nblocks relfilenode) 2)
                 (multiple-value-bind (level root) (btree-read-meta relfilenode)
                   (and (zerop level) (= root 1)))
                 (zerop (page-lp-count (buf-read relfilenode 1))))
      (error "Expected an empty private index for relation ~d" relfilenode))
    (loop with block = 1
          for level from 0
          do (multiple-value-setq (entries block)
               (btree-build-private-level relfilenode entries level block (and (zerop level) next-leaf)))
             (unless (cdr entries)
               (with-wal-page-batch
                 (btree-write-meta relfilenode level (cdar entries))
                 (btree-record-mutation relfilenode))
               (return)))))

(defun btree-insert (relfilenode key tid-block tid-off)
  (with-btree-relation-lock (relfilenode)
    (btree-insert-unlocked relfilenode key tid-block tid-off)))

(declaim (inline btree-vacuum-encoded-tid))

(defun btree-vacuum-encoded-tid (page start)
  "Read the singleton TID from a validated item. A return image can
follow the TID, so locate it from the end of the key."
  (btree-read-packed-tid page (+ start 2 (logand (page-u16 page start) +btree-leaf-key-length-mask+))))

(defstruct btree-vacuum-tid-blocks
  (table (make-hash-table :test #'eql) :read-only t)
  block
  offsets)

(defconstant +btree-vacuum-offset-limit+ (1+ (floor +blcksz+ 4)))

(defconstant +btree-vacuum-inline-offset-width+
  (integer-length +btree-vacuum-offset-limit+))

(declaim (inline btree-vacuum-inline-offset-p))

(defun btree-vacuum-inline-offset-p (entry offset)
  (let ((encoded (1+ offset))
        (width +btree-vacuum-inline-offset-width+))
    (or (= encoded (ldb (byte width 0) entry))
        (= encoded (ldb (byte width width) entry))
        (= encoded (ldb (byte width (* 2 width)) entry)))))

(defun btree-vacuum-tid-bitmap-capacity (offset)
  (min +btree-vacuum-offset-limit+ (ash 1 (max 6 (integer-length offset)))))

(defun btree-vacuum-add-block-offset (entry offset)
  (let ((width +btree-vacuum-inline-offset-width+))
    (cond
      ((typep entry 'simple-bit-vector)
       (when (>= offset (length entry))
         (let ((grown (make-array (btree-vacuum-tid-bitmap-capacity offset)
                                  :element-type 'bit :initial-element 0)))
           (replace grown entry)
           (setf entry grown)))
       (setf (sbit entry offset) 1)
       entry)
      ((not entry)
       (1+ offset))
      ((btree-vacuum-inline-offset-p entry offset) entry)
      ((< entry (ash 1 (* 2 width)))
       (logior (ash entry width) (1+ offset)))
      (t
       (let* ((highest (loop for index below 3
                             maximize (1- (ldb (byte width (* index width)) entry)) into prior
                             finally (return (max prior offset))))
              (bits (make-array (btree-vacuum-tid-bitmap-capacity highest)
                                :element-type 'bit :initial-element 0)))
         (dotimes (index 3)
           (setf (sbit bits (1- (ldb (byte width (* index width)) entry))) 1))
         (setf (sbit bits offset) 1)
         bits)))))

(defun map-btree-vacuum-block-offsets (function entry)
  "Visit the offsets of one indexed vacuum block.
Bitmap entries are visited in ascending order. Inline entry order is unspecified."
  (declare (dynamic-extent function))
  (if (typep entry 'simple-bit-vector)
      (loop for start = 1 then (1+ offset)
            for offset = (position 1 entry :start start)
            while offset
            do (funcall function offset))
      (loop with width = +btree-vacuum-inline-offset-width+
            for packed = (or entry 0) then (ash packed (- width))
            while (plusp packed)
            do (funcall function (1- (ldb (byte width 0) packed)))))
  (values))

(defun make-flat-btree-vacuum-dead-tids (tids)
  "Retain exact encoded keys if offsets do not fit the heap block representation."
  (let ((dead (make-hash-table :test #'eql :size (length tids))))
    (loop for (block . offset) in tids
          do (setf (gethash (btree-tid-key block offset) dead) t))
    dead))

(defun make-btree-vacuum-dead-tids (tids)
  "Group heap offsets by block for the index scan's membership probes."
  (let* ((store (make-btree-vacuum-tid-blocks))
         (table (btree-vacuum-tid-blocks-table store)))
    (loop for (block . offset) in tids
          do (unless (< 0 offset +btree-vacuum-offset-limit+)
               (return-from make-btree-vacuum-dead-tids
                 (make-flat-btree-vacuum-dead-tids tids)))
             (setf (gethash block table)
                   (btree-vacuum-add-block-offset (gethash block table) offset)))
    store))

(declaim (inline btree-vacuum-dead-tid-p))

(defun btree-vacuum-dead-tid-p (dead key)
  (if (hash-table-p dead)
      (gethash key dead)
      (let ((block (ash key -16))
            (offset (ldb (byte 16 0) key)))
        (unless (eql block (btree-vacuum-tid-blocks-block dead))
          (setf (btree-vacuum-tid-blocks-block dead) block
                (btree-vacuum-tid-blocks-offsets dead)
                (gethash block (btree-vacuum-tid-blocks-table dead))))
        (let ((entry (btree-vacuum-tid-blocks-offsets dead)))
          (when (and entry (< offset +btree-vacuum-offset-limit+))
            (if (typep entry 'simple-bit-vector)
                (and (< offset (length entry)) (= (sbit entry offset) 1))
                (btree-vacuum-inline-offset-p entry offset)))))))

(defun btree-vacuum-leaf-action (page dead)
  "Validate every leaf item and return :COPY for a deletion, plus whether
the TIDs need the general layout decoder during survivor copying."
  (flet ((scan (page standard-page-p)
           (declare (optimize (speed 3)) (inline page-u16))
           (let ((upper (when standard-page-p (page-upper page)))
                 (limit (length page))
                 (delete-p nil)
                 (postings-p nil))
             (do-live-page-items (page slot start size t)
               (locally (declare (type (unsigned-byte 15) start size))
                 (cond
                   ;; Within an 8 KiB page, this exact length proves both flags
                   ;; clear and leaves six bytes for a single TID.
                   ((and standard-page-p (>= size 8) (<= upper start)
                         (<= (+ start size) limit)
                         (= (page-u16 page start) (- size 8)))
                    (when (and dead (not delete-p))
                      (setf delete-p (btree-vacuum-dead-tid-p
                                      dead (btree-read-packed-tid page (- (+ start size) 6))))))
                   (t
                    (multiple-value-bind (field count key-end) (btree-leaf-item-shape page start size)
                      (when (> count 1)
                        (setf postings-p t))
                      (when (logbitp 15 field)
                        (map-btree-key-segments
                         page (+ start 2) key-end
                         (lambda (flag payload next raw)
                           (when (= flag 1)
                             (pglz-validate page raw :start payload :end next)))))
                      (when (and dead (not delete-p))
                        (setf delete-p
                              (loop repeat count for position from key-end by 6
                                      thereis (btree-vacuum-dead-tid-p
                                               dead (btree-read-packed-tid page position))))))))))
             (values (when delete-p :copy) postings-p))))
    (declare (inline scan))
    (if (and (typep page '(simple-array (unsigned-byte 8) (*))) (= (length page) +blcksz+))
        (scan page t)
        (scan page nil))))

(defun btree-vacuum-copy-leaf-survivors (page replacement dead actions from to)
  "Pack the same validated items on the primary and during redo.
With DEAD, record the offsets of removed entries in ACTIONS if supplied.
Without DEAD, consume the validated WAL offsets in [FROM, TO)."
  (let ((pos from))
    (declare (type fixnum pos))
    (flet ((copy-survivors (source destination)
             (let ((lower (page-lower destination))
                   (upper (page-upper destination))
                   (destination-slot 0))
               (declare (type fixnum lower upper destination-slot)
                        (inline maxalign page-u16 page-u32 page-set-lp page-set-u32))
               (do-live-page-items (source slot start size t)
                 (locally (declare (type (unsigned-byte 15) start size))
                   (cond ((if dead
                              (btree-vacuum-dead-tid-p dead (btree-vacuum-encoded-tid source start))
                              (and (< pos to) (= slot (page-u16 actions pos))))
                          (setf pos (if (and dead actions)
                                        (wal-set-vacuum-action actions pos slot 0)
                                        (+ pos 2))))
                         (t
                          (incf lower +size-of-item-id+)
                          (setf upper (or (copy-normal-page-item source destination (incf destination-slot)
                                                                 start size upper lower)
                                          (ereport "XX000" "could not rebuild B-tree leaf page")))))))
               (setf (page-lower destination) lower
                     (page-upper destination) upper))))
      (declare (inline copy-survivors))
      (if (and (typep page '(simple-array (unsigned-byte 8) (*)))
               (typep replacement '(simple-array (unsigned-byte 8) (*))))
          (locally (declare (optimize (speed 3))) (copy-survivors page replacement))
          (copy-survivors page replacement)))
    (when (and (not dead) (/= pos to))
      (error "vacuum WAL refers to a missing B-tree item"))
    (values replacement pos)))

(defun btree-vacuum-posting-survivor-item (page start size dead positions)
  "Return the surviving item's source span, or NIL if all its TIDs died."
  (declare (type (simple-array (unsigned-byte 16) (*)) positions))
  (flet ((pack-survivors (page)
           (multiple-value-bind (field count key-end) (btree-leaf-item-shape page start size)
             (let ((kept 0))
               (loop repeat count for position from key-end by 6
                     unless (btree-vacuum-dead-tid-p dead (btree-read-packed-tid page position))
                       do (setf (aref positions kept) position)
                          (incf kept))
               (cond ((zerop kept) nil)
                     ((= kept count) (values page start (+ start size)))
                     (t
                      (let* ((key-size (- key-end start))
                             (item (make-array (+ key-size (* 6 kept)) :element-type '(unsigned-byte 8))))
                        (replace item page :start2 start :end2 key-end)
                        (when (= kept 1)
                          (page-set-u16 item 0 field))
                        (dotimes (i kept)
                          (let ((position (aref positions i)))
                            (replace item page :start1 (+ key-size (* 6 i))
                                               :start2 position :end2 (+ position 6))))
                        (values item 0 (length item)))))))))
    (declare (inline pack-survivors))
    ;; Let the compiler specialize reads and copies from simple byte vectors.
    (if (typep page '(simple-array (unsigned-byte 8) (*)))
        (locally (declare (type (simple-array (unsigned-byte 8) (*)) page))
          (pack-survivors page))
        (pack-survivors page))))

(defun btree-vacuum-copy-leaf-with-postings (page dead)
  "Repack a validated leaf, shortening or removing postings with dead TIDs."
  (let ((replacement (btree-new-page nil))
        (positions (make-array +btree-max-posting-tids+ :element-type '(unsigned-byte 16))))
    (declare (dynamic-extent positions))
    (do-live-page-items (page slot start size t)
      (multiple-value-bind (item from to)
          (btree-vacuum-posting-survivor-item page start size dead positions)
        (when (and item (not (page-add-item replacement item :start from :end to :allow-reuse nil)))
          (ereport "XX000" "could not rebuild B-tree leaf page"))))
    replacement))

(defun btree-vacuum-replay-leaf (page destination actions start end)
  "Replay deletions of entire B-tree items, never a partial posting."
  (unless (and (typep page '(simple-array (unsigned-byte 8) (#.+blcksz+)))
               (typep destination '(simple-array (unsigned-byte 8) (#.+blcksz+)))
               (not (or (eq page destination) (eq actions destination)))
               (= (btree-page-type page) +btree-page-leaf+)
               (btree-page-layout-p page)
               (not (nth-value 1 (btree-vacuum-leaf-action page nil))))
    (error "invalid B-tree leaf for vacuum WAL"))
  (wal-map-vacuum-actions actions start end (page-lp-count page) nil t)
  (page-init destination)
  (set-btree-page-type destination +btree-page-leaf+)
  (btree-vacuum-copy-leaf-survivors page destination nil actions start end))

(defun btree-vacuum-rebuild-leaf (page dead &optional actions)
  "Build a replacement only when a validated leaf contains an entry to remove."
  (multiple-value-bind (action postings-p) (btree-vacuum-leaf-action page dead)
    (when action
      (if postings-p
          (values (btree-vacuum-copy-leaf-with-postings page dead) nil)
          (btree-vacuum-copy-leaf-survivors page (btree-new-page nil) dead actions 0 nil)))))

(defvar *btree-vacuum-deletions* nil
  "Reusable deletion offsets for a scan that can log complete leaf-item removals.")

(defun btree-vacuum-stage-page (node block replacement btree-p &optional source used)
  "Stage the replacement under the caller's index gate. Only the B-tree
packing paths certify an empty gap. SOURCE is a borrowed, stamped leaf."
  (with-wal-page-batch
    (buf-write node block replacement :main :recycle nil
               (if (and btree-p *wal-certified-page-gaps-p*)
                   (- (page-upper replacement) (page-lower replacement))
                   0))
    (when source
      (vacuum-note-leaf-deletions node block source *btree-vacuum-deletions* used))
    (btree-record-mutation node))
  t)

(defun btree-vacuum-delete-page-tids (relfilenode block dead handle scratch rebuild)
  (let ((replacement
          (with-buf-read-page (page relfilenode block :main scratch handle)
            (cond (rebuild (funcall rebuild block page dead))
                  ((and page (= (btree-page-type page) +btree-page-leaf+))
                   (multiple-value-bind (next used)
                       (btree-vacuum-rebuild-leaf page dead *btree-vacuum-deletions*)
                     (when (and *btree-vacuum-deletions* used (plusp (page-u64 page +pd-lsn-off+)))
                       (return-from btree-vacuum-delete-page-tids
                         (btree-vacuum-stage-page relfilenode block next t page used)))
                     next))))))
    ;; Release a dirty predecessor before replacing it so that it can
    ;; return to the writer's pool. Unstamped pages cannot authorize redo.
    (when replacement
      (btree-vacuum-stage-page relfilenode block replacement (not rebuild)))))

(defun btree-vacuum-scan-tids (relfilenode dead nblocks
                               &key exclusive after-page-function stop-requested-p maintenance-write-interval rebuild)
  (let* ((handle (make-buf-page-handle))
         (scratch (make-page))
         (*smgr-read-window* (when (>= nblocks 4) (make-smgr-read-window scratch nblocks)))
         (writes 0)
         (writes-until-maintenance maintenance-write-interval))
    (dotimes (block nblocks writes)
      (when (and stop-requested-p (funcall stop-requested-p))
        (return-from btree-vacuum-scan-tids :stopped))
      (check-for-interrupts)
      (let ((result (flet ((prune ()
                             (btree-vacuum-delete-page-tids relfilenode block dead handle scratch rebuild)))
                      (if exclusive
                          (prune)
                          (with-btree-relation-lock (relfilenode :stop-requested-p stop-requested-p)
                            (prune))))))
        (cond ((eq result :stopped) (return-from btree-vacuum-scan-tids :stopped))
              (result
               (incf writes)
               (when (and writes-until-maintenance
                          (zerop (decf writes-until-maintenance)))
                 (wal-commit-maintenance)
                 (setf writes-until-maintenance maintenance-write-interval)))))
      ;; Tests use this hook to force splits between page visits. The final pass
      ;; deliberately omits it while holding the split barrier.
      (when (and after-page-function (not exclusive))
        (funcall after-page-function relfilenode block)))))

(defun btree-vacuum-delete-from-store (relfilenode dead &key after-page-function stop-requested-p maintenance-write-interval rebuild)
  "Remove index entries in DEAD, retrying before a write-locked final scan.
Commit accepted index edits before returning, including on cooperative stop.
A heap batch can reuse the same store for sequential index scans.
MAINTENANCE-WRITE-INTERVAL allows incremental publication between page locks
during the retryable scan. The final pass keeps its relation lock until commit.
REBUILD supplies another TID method's (block, borrowed page, dead) callback."
  (when dead
    (let* ((retries 0)
           (*vacuum-redo-candidates*
             (when (and *wal-ready* (not rebuild)
                        (with-wal-page-state-lock (wal-current-claim-directory)))
               (make-hash-table :test #'eql)))
           (*wal-maintenance-redo-candidate-function* (vacuum-make-redo-candidate-function relfilenode))
           (*btree-vacuum-deletions* (when *vacuum-redo-candidates*
                                       (make-array +vacuum-redo-action-buffer-size+
                                                   :element-type '(unsigned-byte 8)))))
      (flet ((scan-and-commit (exclusive)
               (let ((outcome (btree-vacuum-scan-tids
                               relfilenode dead (buf-nblocks relfilenode)
                               :exclusive exclusive :rebuild rebuild :after-page-function after-page-function
                               :stop-requested-p stop-requested-p
                               :maintenance-write-interval
                               (unless exclusive maintenance-write-interval))))
                 (wal-commit-maintenance)
                 (when *vacuum-redo-candidates* (clrhash *vacuum-redo-candidates*))
                 (when (eq outcome :stopped)
                   (return-from btree-vacuum-delete-from-store :stopped))
                 outcome)))
        (loop for generation = (btree-split-generation relfilenode)
              ;; Every leaf write is counted here and bumps the generation.
              ;; Any additional advance means another writer changed the index.
              do (let ((writes (scan-and-commit nil)))
                   (when (= (+ generation writes) (btree-split-generation relfilenode))
                     (return)))
                 (if (< retries +btree-vacuum-max-split-retries+)
                     (incf retries)
                     (progn
                       ;; Stabilize the page set without blocking unrelated indexes.
                       (when (eq :stopped
                                 (with-btree-relation-lock (relfilenode :stop-requested-p stop-requested-p)
                                   (scan-and-commit t)))
                         (return-from btree-vacuum-delete-from-store :stopped))
                       (return)))))))
  (values))

(defun btree-vacuum-delete-tids (relfilenode tids &key after-page-function stop-requested-p)
  (when tids
    (btree-vacuum-delete-from-store relfilenode (make-btree-vacuum-dead-tids tids)
                                    :after-page-function after-page-function
                                    :stop-requested-p stop-requested-p)))

;;; ---- key encoding ----

(declaim (ftype function encode-index-key))

(defun encode-jsonb-index-value (jsonb)
  "Encode JSONB in the same ordering as SQL-JSONB-COMPARE."
  (let ((out (make-array 0 :element-type '(unsigned-byte 8)
                           :adjustable t :fill-pointer 0)))
    (labels ((byte-out (byte) (vector-push-extend byte out))
             (count-out (number)
               (loop for shift from 24 downto 0 by 8
                     do (byte-out (ldb (byte 8 shift) number))))
             (string-out (value)
               (loop for byte across (string->bytes value)
                     do (if (zerop byte) (progn (byte-out 0) (byte-out 255))
                            (byte-out byte)))
               (byte-out 0) (byte-out 0))
             (emit (value root-p)
               (cond
                 ((eq value :json-null) (byte-out 1))
                 ((stringp value) (byte-out 2) (string-out value))
                 ((sql-numeric-p value)
                  (byte-out 3)
                  (loop for byte across (encode-index-key (list value) '(:numeric))
                        do (byte-out byte)))
                 ((member value '(:json-false :json-true))
                  (byte-out 4) (byte-out (if (eq value :json-true) 1 0)))
                 ((vectorp value)
                  (if (and root-p (zerop (length value)))
                      (byte-out 0)
                      (progn (byte-out 5) (count-out (length value))
                             (loop for child across value do (emit child nil)))))
                 ((and (consp value) (eq (car value) :object))
                  (byte-out 6) (count-out (length (cdr value)))
                  (dolist (pair (cdr value))
                    (string-out (car pair)) (emit (cdr pair) nil)))
                 (t (error "invalid JSONB index value")))))
      (emit (sql-jsonb-value jsonb) t))
    (coerce out '(simple-array (unsigned-byte 8) (*)))))

(declaim (notinline sql-array-elements sql-array-dimensions sql-array-lower-bounds))

(defconstant +btree-text-key-tag+ 3)

(declaim (inline index-key-buffer))

(defun index-key-buffer (size scratch)
  "Use SCRATCH only for an exact fit. Key comparisons include the vector length."
  (declare (type (or null (simple-array (unsigned-byte 8) (*))) scratch))
  (if (and scratch (= (length scratch) size))
      scratch
      (make-array size :element-type '(unsigned-byte 8))))

(defun encode-index-octet-key (tag octets terminator-width &optional scratch)
  "Build an exact-size key for one tagged octet value."
  (let ((key (index-key-buffer (+ 1 (length octets) terminator-width) scratch)))
    (setf (aref key 0) tag)
    (replace key octets :start1 1)
    (when (plusp terminator-width) (fill key 0 :start (1+ (length octets))))
    key))

(declaim (inline signed-index-bits))

(defun encode-index-inline-text-key (octets &optional scratch)
  "Encode an already-transcoded singleton text key, or defer zero escaping."
  (unless (zero-octet-position octets)
    (encode-index-octet-key +btree-text-key-tag+ octets 2 scratch)))

(defun encode-index-text-key (text &optional scratch)
  "Encode directly into a singleton key. Embedded zeros need the general
component encoder's escaping, so defer them as for inline text keys."
  (let* ((end (1+ (sql-text-octet-length text)))
         (key (index-key-buffer (+ end 2) scratch)))
    (when (and (eql end (try-copy-utf8-string-to-octets text key 1 end))
               (not (position 0 key :start 1 :end end)))
      (setf (aref key 0) +btree-text-key-tag+
            (aref key end) 0 (aref key (1+ end)) 0)
      key)))

(defun signed-index-bits (value width)
  (let ((bits (* width 8)))
    (logxor (ldb (byte bits 0) value) (ash 1 (1- bits)))))

(defun fixed-index-key-component (value type)
  "Return the tag, ordered bits and byte width of a scalar index component."
  (case type
    (:int2 (values 5 (signed-index-bits value 2) 2))
    (:int4 (values 1 (signed-index-bits value 4) 4))
    (:int8 (values 2 (signed-index-bits value 8) 8))
    (:date (values 8 (signed-index-bits value 4) 4))
    (:time (values 9 (signed-index-bits value 8) 8))
    (:timestamp (values 10 (signed-index-bits value 8) 8))
    (:timestamptz (values 11 (signed-index-bits value 8) 8))
    (:float4 (values 6 (sql-float-index-bits value type) 4))
    (:float8 (values 7 (sql-float-index-bits value type) 8))
    (:interval (values 12 (signed-index-bits (sql-interval-comparison-value value) 16) 16))
    ((:oid :regcollation) (check-type value (unsigned-byte 32)) (values 14 value 4))
    ((:pg-lsn :xid8 :oid8) (check-type value (unsigned-byte 64)) (values 24 value 8))
    (:bool (values 19 (if value 1 0) 1))))

(defun append-bit-index-key (bits output)
  "Append seven-bit groups ranked in prefix order. A short final group
(including an empty group after a multiple of seven bits) is a distinct
terminal rank, so subsequent composite columns cannot extend this key.
In a preorder walk of the seven-level binary tree, following a zero skips
the parent, while following a one skips the parent and the zero subtree."
  (vector-push-extend 21 output)
  (loop with length = (length bits)
        for start from 0 to length by 7
        for end = (min (+ start 7) length)
        do (vector-push-extend
            (loop for i from start below end
                  for remaining downfrom 7
                  sum (if (char= (char bits i) #\1) (ash 1 remaining) 1))
            output)))

(defun append-inet-index-key (value output)
  "Encode family, a self-delimiting network prefix, and the full host address."
  (multiple-value-bind (address prefix) (sql-inet-parts value)
    (vector-push-extend 22 output)
    (vector-push-extend (length address) output)
    ;; Seven-bit groups are ranked in preorder so a shorter prefix sorts first.
    (loop for start from 0 to prefix by 7
          for end = (min (+ start 7) prefix)
          do (vector-push-extend
              (loop for i from start below end
                    for remaining downfrom 7
                    sum (if (logbitp (- 7 (logand i 7)) (aref address (ash i -3)))
                            (ash 1 remaining)
                            1))
              output))
    (loop for octet across address do (vector-push-extend octet output))))

(defun unsigned-array-index-key-size (array)
  (let ((elements (sql-array-elements array)))
    (+ 6 (* 8 (length (sql-array-dimensions array)))
       (length elements) (* 8 (- (length elements) (count +null+ elements))))))

(defun write-unsigned-array-index-key (array key start)
  "Write one complete unsigned array component into a pre-sized key span."
  (declare (type (vector (unsigned-byte 8)) key) (type fixnum start))
  (let ((position start)
        (dimensions (sql-array-dimensions array)))
    (declare (type fixnum position))
    (flet ((store-byte (byte)
             (setf (aref key position) byte)
             (incf position))
           (store-word (word width)
             (declare (type (unsigned-byte 64) word) (type fixnum width))
             (loop for shift fixnum from (* 8 (1- width)) downto 0 by 8
                   do (setf (aref key position) (ldb (byte 8 shift) word))
                      (incf position))))
      (declare (inline store-byte store-word))
      (store-byte 25)
      (loop for value across (sql-array-elements array)
            do (if (eq value +null+)
                   (store-byte 2)
                   (progn
                     (check-type value (unsigned-byte 64))
                     (store-byte 1)
                     (store-word value 8))))
      (store-byte 0)
      (store-word (length dimensions) 4)
      (dolist (dimension dimensions)
        (store-word dimension 4))
      (dolist (lower (sql-array-lower-bounds array))
        (store-word (logxor (logand lower #xffffffff) #x80000000) 4))))
  key)

(declaim (inline encode-single-index-component))

(declaim (inline write-fixed-index-key-component))

(declaim (inline write-fixed-index-key-component))

(defun write-fixed-index-key-component (key start tag bits width)
  "Fill one fixed-width component using the ordered tag and bits."
  (setf (aref key start) tag)
  (loop for offset from (1+ start)
        for shift from (* 8 (1- width)) downto 0 by 8
        do (setf (aref key offset) (ldb (byte 8 shift) bits)))
  key)

(defun encode-single-index-component (value type &optional scratch)
  "Encode common standalone keys directly, returning NIL for the general path."
  (unless (eq value +null+)
    (multiple-value-bind (tag bits width) (fixed-index-key-component value type)
      (when tag
        (return-from encode-single-index-component
          (write-fixed-index-key-component
           (index-key-buffer (1+ width) scratch)
           0 tag bits width)))))
  (case type
    ((:pg-lsn-array :xid8-array :oid8-array)
     (when (sql-array-p value)
       (write-unsigned-array-index-key
        value (make-array (unsigned-array-index-key-size value)
                          :element-type '(unsigned-byte 8)) 0)))
    (:uuid
     (when (sql-uuid-p value)
       (encode-index-octet-key 20 (sql-uuid-bytes value) 0 scratch)))
    ((:varchar :text :name)
     (when (stringp value)
       (encode-index-text-key value scratch)))))

(defun append-numeric-index-key (value output)
  "Order by sign, decimal exponent and significant digits, as in
cmp_var_common. The heap's base-10000 representation preserves scale
but cannot be compared bytewise. Pack the comparison digits so a wide
key still fits beside its typed return tuple.

A leading pair fits in one byte. Each further seven digits fit in three
bytes with a nonzero first byte. Right-pad the last group with zeros.
The zero terminator sorts before any further group, even in a composite
key. Complement magnitude bytes, including the terminator, for negatives."
  (vector-push-extend 4 output)
  (case value
    (:numeric-negative-infinity (vector-push-extend 0 output))
    (:numeric-positive-infinity (vector-push-extend 4 output))
    (:numeric-nan (vector-push-extend 5 output))
    (otherwise
     (let* ((coefficient (sql-numeric-coefficient value))
            (negative (minusp coefficient)))
       (when (zerop coefficient)
         (return-from append-numeric-index-key (vector-push-extend 2 output)))
       (vector-push-extend (if negative 1 3) output)
       (let* ((digits (format nil "~d" (abs coefficient)))
              (end (length digits))
              (exponent (- end (sql-numeric-scale value))))
         (loop while (char= (char digits (1- end)) #\0) do (decf end))
         (flet ((emit (bits width)
                  (loop for shift from (* 8 (1- width)) downto 0 by 8
                        for byte = (ldb (byte 8 shift) bits)
                        do (vector-push-extend (if negative (logxor byte #xff) byte) output)))
                (group (start width)
                  (loop with n = 0 for i from start below (+ start width)
                        do (setf n (+ (* n 10) (if (< i end) (digit-char-p (char digits i)) 0)))
                        finally (return n))))
           (emit (signed-index-bits exponent 4) 4)
           (emit (1+ (group 0 2)) 1)
           (loop for start from 2 below end by 7
                 do (emit (+ #x10000 (group start 7)) 3))
           (emit 0 1)))))))

(defun encode-index-key (values types &optional scratch)
  "Encode index column values so that byte-wise order matches SQL order for
supported types. Null sorts before any non-null value; ints are sign-flipped.
Bytea escapes zero octets and uses a zero terminator to preserve lexicographic
order, including prefixes, in composite keys. SCRATCH may be a private octet vector from a
closed scan. A singleton encoder can overwrite it even on fallback."
  (when (and (null (rest values)) (null (rest types)))
    (let ((key (encode-single-index-component (first values) (first types) scratch)))
      (when key (return-from encode-index-key key))))
  ;; Reserve one small buffer for common fixed-width keys and their type tag.
  (let ((out (make-array 17 :adjustable t :fill-pointer 0
                            :element-type '(unsigned-byte 8))))
    (labels ((push-byte (b) (vector-push-extend b out))
             (push-int-be (v bytes)
               (loop for shift from (* 8 (1- bytes)) downto 0 by 8
                     do (push-byte (ldb (byte 8 shift) v))))
             (push-terminated-octets (bytes)
               (cond ((zero-octet-position bytes)
                      (loop for byte across bytes
                            do (push-byte byte)
                               (when (zerop byte) (push-byte 255))))
                     (t
                      ;; The common text case needs no escaping. Append it as
                      ;; one contiguous span, including within a composite key.
                      (let* ((start (fill-pointer out))
                             (end (+ start (length bytes))))
                        (when (> (+ end 2) (array-total-size out))
                          (setf out (adjust-array out (max (+ end 2) (* 2 (array-total-size out))))))
                        (setf (fill-pointer out) end)
                        (replace out bytes :start1 start))))
               (push-byte 0)
               (push-byte 0)))
      (loop for v in values
            for ty in types
            do (multiple-value-bind (tag bits width)
                   (unless (eq v +null+) (fixed-index-key-component v ty))
                 (cond
                   ((eq v +null+)
                    (push-byte 0))
                   (tag
                    (push-byte tag)
                    (push-int-be bits width))
                   ((eq ty :uuid)
                    (push-byte 20)
                    (loop for octet across (sql-uuid-bytes v) do (push-byte octet)))
                   ((eq ty :timetz)
                    (push-byte 13)
                    (multiple-value-bind (utc zone) (sql-timetz-comparison-values v)
                      (push-int-be (signed-index-bits utc 8) 8)
                      (push-int-be (signed-index-bits zone 4) 4)))
                   ((eq ty :numeric) (append-numeric-index-key v out))
                   ((member ty '(:pg-lsn-array :xid8-array :oid8-array))
                    (let* ((start (fill-pointer out))
                           (end (+ start (unsigned-array-index-key-size v))))
                      (when (> end (array-total-size out))
                        (setf out (adjust-array out (max end (* 2 (array-total-size out))))))
                      (setf (fill-pointer out) end)
                      (write-unsigned-array-index-key v out start)))
                   ((member ty '(:bytea-array :jsonb-array :inet-array))
                    (push-byte (ecase ty (:bytea-array 17) (:jsonb-array 18) (:inet-array 23)))
                    (loop for item across (sql-array-elements v)
                          do (if (eq item +null+)
                                 (push-byte 2)
                                 (progn
                                   (push-byte 1)
                                   (ecase ty
                                     (:bytea-array (push-terminated-octets item))
                                     (:jsonb-array (push-terminated-octets (encode-jsonb-index-value item)))
                                     (:inet-array (append-inet-index-key item out))))))
                    (push-byte 0)
                    (push-int-be (length (sql-array-dimensions v)) 4)
                    (dolist (dimension (sql-array-dimensions v))
                      (push-int-be dimension 4))
                    (dolist (lower (sql-array-lower-bounds v))
                      (push-int-be (logxor (logand lower #xffffffff) #x80000000) 4)))
                   ((eq ty :inet)
                    (append-inet-index-key v out))
                   ((eq ty :jsonb)
                    (push-byte 16)
                    (loop for byte across (encode-jsonb-index-value v) do (push-byte byte)))
                   ((eq ty :bytea)
                    (check-type v (vector (unsigned-byte 8)))
                    (push-byte 15)
                    (push-terminated-octets v))
                   ((member ty '(:bit :varbit))
                    (append-bit-index-key v out))
                   ((member ty '(:varchar :text :name))
                    (push-byte +btree-text-key-tag+)
                    (push-terminated-octets (string->bytes v)))
                   (t
                    (ereport "XX000" "unsupported index key type ~a" ty))))))
    (coerce out '(simple-array (unsigned-byte 8) (*)))))
