;;;; btree.lisp -- file-backed unique/duplicate B+tree index.
;;;;
;;;; Page 0 is the meta page, page 1 the initial root (also a leaf).
;;;; Internal pages carry (separator, child) entries where the separator is
;;;; the smallest key in the child subtree; the first entry may have an empty
;;;; separator (minus infinity). Leaf pages carry (key, heap TID) entries.
;;;; Heap visibility guards stale entries until VACUUM removes their TIDs.

(in-package #:pg)

(defconstant +btree-meta-magic+ #x42545245)   ; "BTRE"
(defconstant +btree-page-meta+ 1)
(defconstant +btree-page-leaf+ 2)
(defconstant +btree-page-internal+ 3)
(defconstant +btree-vacuum-max-split-retries+ 2)
(defvar *btree-split-generations* (make-hash-table :test #'eql))
(defvar *btree-split-lock* (sb-thread:make-mutex :name "pg btree split generation"))
(defvar *btree-relation-locks* (make-hash-table :test #'eql))
(defvar *btree-relation-lock-map-lock*
  (sb-thread:make-mutex :name "pg btree relation lock map"))

(defstruct btree-relation-lock-state
  mutex
  waitqueue
  (reader-count 0)
  (reader-owners (make-hash-table :test #'eq))
  (waiting-writers 0)
  writer-owner
  (writer-depth 0))

(defun btree-relation-lock (relfilenode)
  (sb-thread:with-mutex (*btree-relation-lock-map-lock*)
    (or (gethash relfilenode *btree-relation-locks*)
        (setf (gethash relfilenode *btree-relation-locks*)
              (make-btree-relation-lock-state
               :mutex (sb-thread:make-mutex
                       :name (format nil "pg btree relation ~a" relfilenode))
               :waitqueue (sb-thread:make-waitqueue
                           :name (format nil "pg btree relation ~a waiters"
                                         relfilenode)))))))

(defmacro with-btree-relation-lock ((relfilenode &key stop-requested-p) &body body)
  (let ((relation (gensym "BTREE-RELATION-")))
    `(let ((,relation ,relfilenode))
       (call-with-btree-relation-write-lock
        ,relation (lambda () ,@body)
        ,@(when stop-requested-p (list :stop-requested-p stop-requested-p))))))

(declaim (notinline btree-relation-condition-wait))

(defun btree-relation-condition-wait (state)
  (check-for-interrupts)
  (with-backend-wait-state (*backend* backend-activity-wait-event :btree)
    (condition-wait-with-timeout (btree-relation-lock-state-waitqueue state)
                                 (btree-relation-lock-state-mutex state)))
  (check-for-interrupts))

(defstruct btree-read-lease
  "A thread-owned read lease with :NEW, :HELD and :RELEASED states.

A writer-reentrant lease does not add a reader count.  A held or released
lease cannot be acquired again."
  lock-state thread (status :new) writer-reentrant-p)

(defun btree-read-lease-active-p (lease)
  (eq (btree-read-lease-status lease) :held))

(defvar *btree-read-leases* nil
  "Leases in the enclosing dynamic scopes, including leases released early.
Callers auditing current ownership must select the held leases.")

(defun call-with-btree-read-lease-lock (state function)
  "Call FUNCTION with STATE's mutex, releasing it only if this thread owns it.

A condition wait can unwind with the mutex either held or released."
  (let ((mutex (btree-relation-lock-state-mutex state)))
    (sb-sys:without-interrupts
      (sb-thread:grab-mutex mutex)
      (unwind-protect
           (sb-sys:allow-with-interrupts (funcall function))
        (when (eq (sb-thread:mutex-owner mutex) sb-thread:*current-thread*)
          (sb-thread:release-mutex mutex))))))

(defun acquire-btree-read-lease (lease)
  "Acquire a new lease for its owning thread, respecting waiting writers.
A thread already reading may nest while a writer waits."
  (unless (and (eq (btree-read-lease-thread lease) sb-thread:*current-thread*)
               (eq (btree-read-lease-status lease) :new))
    (error "B-tree read lease must be new and owned by this thread"))
  (let ((state (btree-read-lease-lock-state lease))
        (thread (btree-read-lease-thread lease)))
    (call-with-btree-read-lease-lock
     state
     (lambda ()
       (if (eq (btree-relation-lock-state-writer-owner state) thread)
           (sb-sys:without-interrupts
             (setf (btree-read-lease-writer-reentrant-p lease) t
                   (btree-read-lease-status lease) :held))
           (progn
             (loop while (or (btree-relation-lock-state-writer-owner state)
                             (and (zerop (gethash thread
                                                  (btree-relation-lock-state-reader-owners state) 0))
                                  (plusp (btree-relation-lock-state-waiting-writers state))))
                   do (btree-relation-condition-wait state))
             (sb-sys:without-interrupts
               (let ((next-count (1+ (btree-relation-lock-state-reader-count state)))
                     (next-depth (1+ (gethash thread
                                              (btree-relation-lock-state-reader-owners state) 0))))
                 (setf (gethash thread (btree-relation-lock-state-reader-owners state)) next-depth
                       (btree-relation-lock-state-reader-count state) next-count
                       (btree-read-lease-status lease) :held))))))))
  lease)

(defun release-btree-read-lease (lease)
  "Release the owner's lease; repeated release is harmless.

A foreign thread cannot release it.  If a deadline interrupts the mutex wait,
finish removing the reader credit and waking waiters before reporting it."
  (sb-sys:without-interrupts
    (unless (eq (btree-read-lease-thread lease) sb-thread:*current-thread*)
      (error "B-tree read lease belongs to another thread"))
    (unless (btree-read-lease-active-p lease)
      (setf (btree-read-lease-status lease) :released)
      (return-from release-btree-read-lease nil))
    (let ((state (btree-read-lease-lock-state lease))
          (thread (btree-read-lease-thread lease))
          (pending nil))
      (loop
        (handler-case
            (return
              (call-with-btree-read-lease-lock
               state
               (lambda ()
                 (unless (btree-read-lease-writer-reentrant-p lease)
                   (let ((depth (gethash thread (btree-relation-lock-state-reader-owners state) 0))
                         (count (btree-relation-lock-state-reader-count state)))
                     (unless (and (plusp depth) (plusp count))
                       (error "B-tree read lease ownership mismatch"))
                     (if (= depth 1)
                         (remhash thread (btree-relation-lock-state-reader-owners state))
                         (setf (gethash thread (btree-relation-lock-state-reader-owners state))
                               (1- depth)))
                     (setf (btree-relation-lock-state-reader-count state) (1- count))))
                 (setf (btree-read-lease-status lease) :released)
                 (when (zerop (btree-relation-lock-state-reader-count state))
                   (sb-thread:condition-broadcast (btree-relation-lock-state-waitqueue state))))))
          (sb-ext:timeout (condition) (setf pending condition))))
      (when pending (error pending)))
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
  (call-with-btree-relation-read-lease
   relfilenode
   (lambda (lease)
     (declare (ignore lease))
     (funcall function))))

(defun call-with-btree-relation-write-lock (relfilenode function &key stop-requested-p)
  "Call FUNCTION with the writer lock, or return :STOPPED before acquiring it.
STOP-REQUESTED-P runs under the lock-state mutex and must not enter this lock."
  (let* ((state (btree-relation-lock relfilenode))
         (thread sb-thread:*current-thread*)
         (registered-waiter nil)
         (writer-held nil))
    ;; Install release cleanup before acquiring ownership, so an interrupt at
    ;; the acquisition boundary cannot strand the relation lock.
    (unwind-protect
         (progn
           (sb-thread:with-mutex ((btree-relation-lock-state-mutex state))
             (if (eq (btree-relation-lock-state-writer-owner state) thread)
                 (sb-sys:without-interrupts
                   (incf (btree-relation-lock-state-writer-depth state))
                   (setf writer-held t))
                 (progn
                   (when (plusp (gethash thread
                                         (btree-relation-lock-state-reader-owners state)
                                         0))
                     (error "cannot upgrade a B-tree scan lock to a writer lock"))
                   (unwind-protect
                        (progn
                          ;; Like LWLockDequeueSelf() in
                          ;; src/backend/storage/lmgr/lwlock.c, every interrupted
                          ;; wait must remove its waiter registration.
                          (sb-sys:without-interrupts
                            (incf (btree-relation-lock-state-waiting-writers state))
                            (setf registered-waiter t))
                          (loop do (when (and stop-requested-p (funcall stop-requested-p))
                                     (return-from call-with-btree-relation-write-lock :stopped))
                                while (or (btree-relation-lock-state-writer-owner state)
                                          (plusp (btree-relation-lock-state-reader-count state)))
                                do (btree-relation-condition-wait state))
                          (sb-sys:without-interrupts
                            (decf (btree-relation-lock-state-waiting-writers state))
                            (setf registered-waiter nil
                                  (btree-relation-lock-state-writer-owner state) thread
                                  (btree-relation-lock-state-writer-depth state) 1
                                  writer-held t)))
                     (when registered-waiter
                       (sb-sys:without-interrupts
                         (decf (btree-relation-lock-state-waiting-writers state))
                         (setf registered-waiter nil)
                         (sb-thread:condition-broadcast
                          (btree-relation-lock-state-waitqueue state))))))))
           (funcall function))
      (when writer-held
        (sb-thread:with-mutex ((btree-relation-lock-state-mutex state))
          (decf (btree-relation-lock-state-writer-depth state))
          (when (zerop (btree-relation-lock-state-writer-depth state))
            (setf (btree-relation-lock-state-writer-owner state) nil)
            (sb-thread:condition-broadcast
             (btree-relation-lock-state-waitqueue state))))))))

(defun btree-ordered-relfilenodes (relfilenodes)
  "Return a sorted, duplicate-free copy for read and write lock ordering."
  (sort (remove-duplicates (copy-list relfilenodes) :test #'eql) #'<))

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

(defun btree-record-split (relfilenode)
  "Compatibility name for the per-relation mutation generation bump."
  (btree-record-mutation relfilenode))

(defun btree-record-mutation (relfilenode)
  (sb-thread:with-mutex (*btree-split-lock*)
    (incf (gethash relfilenode *btree-split-generations* 0))))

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

(defstruct btree-storage-key logical payload)

(defun btree-logical-key (key)
  (if (btree-storage-key-p key) (btree-storage-key-logical key) key))

(defun key-compare (a b)
  (setf a (btree-logical-key a) b (btree-logical-key b))
  (compare-octet-vector-to-span a b 0 (length b)))

(defun key< (a b) (minusp (key-compare a b)))
(defun key= (a b) (zerop (key-compare a b)))

;;; ---- entry encoding ----

(defun btree-pack-key (key)
  "Return the persistent payload and length field for a logical or storage key."
  (if (btree-storage-key-p key)
      (let ((payload (btree-storage-key-payload key)))
        (when (>= (length payload) #x8000)
          (ereport "54000" "index entry is too large"))
        (values payload (logior #x8000 (length payload))))
      (progn
        (when (>= (length key) #x8000)
          (ereport "54000" "index entry is too large"))
        (values key (length key)))))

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

(defun encode-leaf-entry (key block off)
  (multiple-value-bind (payload field) (btree-pack-key key)
    (let* ((klen (length payload))
           (v (make-array (+ 2 klen 6) :element-type '(unsigned-byte 8)
                                       :initial-element 0)))
      (page-set-u16 v 0 field)
      (replace v payload :start1 2)
      (page-set-u32 v (+ 2 klen) block)
      (page-set-u16 v (+ 6 klen) off)
      v)))

(defconstant +btree-posting-flag+ #x4000)
(defconstant +btree-max-posting-tids+ 200)

(defstruct btree-leaf-posting key entries count)

(defun btree-leaf-entry-key (entry)
  (if (btree-leaf-posting-p entry) (btree-leaf-posting-key entry) (first entry)))

(defun encode-leaf-posting (posting)
  "Encode one shared key followed by every ordered six-byte TID."
  (multiple-value-bind (payload field) (btree-pack-key (btree-leaf-posting-key posting))
    (let* ((key-end (+ 2 (length payload)))
           (item (make-array (+ key-end (* 6 (btree-leaf-posting-count posting)))
                             :element-type '(unsigned-byte 8))))
      (page-set-u16 item 0 (logior +btree-posting-flag+ field))
      (replace item payload :start1 2)
      (loop for (nil block off) in (btree-leaf-posting-entries posting)
            for position from key-end by 6
            do (page-set-u32 item position block)
               (page-set-u16 item (+ position 4) off))
      item)))

(defun btree-posting-span-limit (key-length)
  "Bound a physical posting, including alignment and its line pointer."
  (let ((available (* +maxalign+ (floor (- (floor +blcksz+ 6) +size-of-item-id+) +maxalign+))))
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

(defun btree-page-build (entries internal-p)
  (let ((page (page-init)))
    (set-btree-page-type page (if internal-p
                                  +btree-page-internal+
                                  +btree-page-leaf+))
    (dolist (e entries)
      (let ((item (cond (internal-p (encode-internal-entry (car e) (cdr e)))
                        ((btree-leaf-posting-p e) (encode-leaf-posting e))
                        (t (encode-leaf-entry (first e) (second e) (third e))))))
        (unless (page-add-item page item :allow-reuse nil)
          (return-from btree-page-build nil))))
    page))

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
      (let ((leaf (page-init)))
        (set-btree-page-type leaf +btree-page-leaf+)
        (buf-write relfilenode 1 leaf :main :take-ownership))
      (btree-record-mutation relfilenode))
    (mark-dirty relfilenode))
  (values))

(defun btree-init (relfilenode)
  (with-btree-relation-lock (relfilenode)
    (unless (or (current-relation-replacement relfilenode :main)
                (probe-file (relation-file-path relfilenode)))
      (smgr-create relfilenode))
    (btree-init-unlocked relfilenode)))

(defun btree-read-meta (relfilenode)
  (unless (buf-has-at-least-nblocks-p relfilenode 2)
    (ereport "XX001" "index storage is incomplete for relation ~a" relfilenode))
  (with-buf-read-page (meta relfilenode 0)
    (unless (and meta (= (page-u32 meta 24) +btree-meta-magic+))
      (ereport "XX000" "index meta page is corrupt"))
    (values (page-u16 meta 28) (page-u32 meta 30))))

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
  relfilenode key stack)

(defstruct btree-equal-cursor-frame
  level entries (next 0) (end -1))

(defstruct btree-scan-frame
  level entries page next end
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
    (let ((entries (when (plusp level) (coerce (btree-page-entries page t) 'simple-vector))))
      (multiple-value-bind (first last)
          (if (zerop level)
              (values 1 (page-lp-count page))
              (btree-scan-child-range entries (btree-scan-cursor-lower cursor)
                                      (btree-scan-cursor-upper cursor)))
        (when (<= first last)
          (when (minusp (btree-scan-cursor-step cursor))
            (rotatef first last))
          ;; The previous leaf has been popped before reusing the private image.
          (let ((leaf (when (zerop level)
                        (if leaf-scratch
                            (replace (or (car leaf-scratch)
                                         (setf (car leaf-scratch) (make-page)))
                                     page)
                            (copy-seq page)))))
            (push (make-btree-scan-frame :level level :entries entries
                                         :next first :end last :page leaf)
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

(defun btree-leaf-item-shape (page start size)
  "Return the key field, TID count and key end of a legacy singleton or posting.
The posting flag occupies bit 14, which cannot occur in a valid legacy
key length on an 8 KiB page. Bit 15 still marks a segmented key."
  (unless (btree-leaf-item-fits-p (page-upper page) start size (length page))
    (ereport "XX001" "invalid index leaf entry"))
  (let* ((field (page-u16 page start))
         (key-field (logandc2 field +btree-posting-flag+))
         (key-size (+ 2 (logand key-field #x7fff)))
         (tid-bytes (- size key-size))
         (key-end (+ start key-size)))
    (if (logbitp 14 field)
        (multiple-value-bind (count remainder) (floor tid-bytes 6)
          (unless (and (<= 2 count +btree-max-posting-tids+) (zerop remainder))
            (ereport "XX001" "invalid index leaf posting"))
          (values key-field count key-end))
        (progn
          (unless (= tid-bytes 6)
            (ereport "XX001" "invalid index leaf entry"))
          (values key-field 1 key-end)))))

(defun btree-page-entries (page internal-p &optional preserve-postings-p)
  "Decode detached entries. Preserve physical posting boundaries for insertion."
  (let ((entries nil)
        (postings-p nil))
    (do-live-page-items (page offnum off len)
      (if internal-p
          (push (decode-internal-entry (subseq page off (+ off len))) entries)
          (multiple-value-bind (field count key-end) (btree-leaf-item-shape page off len)
            (let ((key (btree-unpack-key (subseq page off key-end) field)))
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

(defun btree-read-scan-tid (page position scratch)
  "Read a heap TID into caller-owned SCRATCH, or return a fresh cons."
  (let ((block (page-u32 page position))
        (offset (page-u16 page (+ position 4))))
    (if scratch
        (progn
          (setf (car scratch) block (cdr scratch) offset)
          scratch)
        (cons block offset))))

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
          (let ((position (if (plusp step) tid-start (- (+ start length) 6))))
            (values (btree-read-scan-tid page position tid-scratch)
                    (+ position (* 6 step))
                    (1- count))))))))

(defun btree-scan-next-tid (cursor &optional leaf-scratch tid-scratch)
  "Yield one in-range heap TID while the caller holds the relation lease.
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
                                              (cdr (aref (btree-scan-frame-entries frame) position))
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
                     ;; A plain singleton stores a two-byte key length, key, and six-byte TID.
                     (unless (and (= flags +lp-normal+)
                                  (btree-leaf-item-fits-p upper start size page-size)
                                  (= (sb-sys:sap-ref-16 sap start) (- size 8)))
                       (return))
                     (let ((tid (- item-end 6)))
                       (setf (aref output used)
                             (logior (sb-sys:sap-ref-32 sap tid)
                                     (ash (sb-sys:sap-ref-16 sap (+ tid 4)) 32))))
                     (incf used)))
                 (incf position step))))
    used))

#+x86-64
(defun make-btree-plain-leaf-tid-puller ()
  "Cache decoded TIDs for one unbounded cursor, advancing only when consumed.
A detached clone reads from the ordinary frame position and never shares the
refill buffer. The buffer only contains packed TIDs and does not retain pages."
  (let ((buffer nil)
        (next 0)
        (end 0))
    (lambda (cursor leaf-scratch tid-scratch)
      (block next-tid
        (let ((frame (car (btree-scan-cursor-stack cursor))))
          (when (and frame (zerop (btree-scan-frame-level frame))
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

(defun open-btree-scan-cursor-unlocked (relfilenode lower upper &key backward-p)
  "Open a prefix-bounded scan under the caller's relation read lease."
  (let ((cursor (make-btree-scan-cursor :relfilenode relfilenode :lower lower :upper upper
                                        :step (if backward-p -1 1))))
    (unless (btree-scan-empty-p lower upper)
      (multiple-value-bind (level root) (btree-read-meta relfilenode)
        (btree-scan-push-node cursor level root)))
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

(defun btree-compare-page-key (page slot logical value-size)
  "Compare LOGICAL with a stored key and return the value offset and count."
  (with-live-page-item (page slot start length)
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
                  (btree-page-key-lower-bound page prefix 1 (1+ count) 4)))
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
                  (btree-page-key-lower-bound page prefix 1 (1+ count) 6)))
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

(defun btree-page-key-lower-bound (page logical low high value-size &optional after-equal-p)
  "Search ordered slots in [LOW, HIGH), skipping equal keys when requested.
An unused probe requires linear search."
  (loop while (< low high)
        for mid = (ash (+ low high) -1)
        for order = (btree-compare-page-key page mid logical value-size)
        do (cond ((null order) (return-from btree-page-key-lower-bound nil))
                 ((or (plusp order) (and after-equal-p (zerop order)))
                  (setf low (1+ mid)))
                 (t (setf high mid))))
  low)

(defun btree-equal-page-some-tid (page logical predicate)
  "Test matching leaf TIDs in order, stopping at the first successful call."
  (let* ((count (page-lp-count page))
         (first (btree-page-key-lower-bound page logical 1 (1+ count) 6)))
    (loop for slot from (or first 1) to count
          do (multiple-value-bind (order offset tid-count)
                 (btree-compare-page-key page slot logical 6)
               (cond ((null order))
                     ((minusp order) (return nil))
                     ((and (zerop order)
                           (loop repeat tid-count for position from offset by 6
                                   thereis (funcall predicate (page-u32 page position)
                                                    (page-u16 page (+ position 4)))))
                      (return t)))))))

(defun btree-equal-page-leaf-tids (page key)
  "Collect equal TIDs for a cursor that can outlive the page handle."
  (let ((tids nil))
    (btree-equal-page-some-tid
     page (btree-logical-key key)
     (lambda (block offnum)
       (push (cons block offnum) tids)
       nil))
    (nreverse tids)))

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

(defun btree-equal-page-children (page key &optional scalar-p)
  "Retain the predecessor and every child with an equal separator.
Only the first separator may be stale after an insert below the old minimum.
With SCALAR-P, an ordered page with one result can return the block directly."
  (let* ((logical (btree-logical-key key))
         (count (page-lp-count page))
         (first (btree-page-key-lower-bound page logical 2 (1+ count) 4)))
    (when (zerop count) (return-from btree-equal-page-children #()))
    (unless first (return-from btree-equal-page-children (btree-equal-page-children-linear page key)))
    (multiple-value-bind (order child) (btree-compare-page-key page (1- first) logical 4)
      (declare (ignore order))
      (unless child (return-from btree-equal-page-children (btree-equal-page-children-linear page key)))
      (let ((predecessor (page-u32 page child)) (equal-children nil))
        (loop for slot from first to count
              do (multiple-value-bind (order next) (btree-compare-page-key page slot logical 4)
                   (unless order
                     (return-from btree-equal-page-children (btree-equal-page-children-linear page key)))
                   (unless (zerop order) (return))
                   (push (page-u32 page next) equal-children)))
        (cond (equal-children
               (coerce (cons predecessor (nreverse equal-children)) 'simple-vector))
              (scalar-p predecessor)
              (t (vector predecessor)))))))

(defun btree-cursor-push-node (cursor level block)
  (with-buf-read-page (page (btree-equal-cursor-relfilenode cursor) block)
    (unless page
      (ereport "XX000" "index page ~a is missing" block))
    (if (zerop level)
        (let* ((key (btree-equal-cursor-key cursor))
               (tids (btree-equal-page-leaf-tids page key)))
          (when tids
            (push (make-btree-equal-cursor-frame
                   :level 0 :entries (coerce tids 'simple-vector) :next 0 :end (1- (length tids)))
                  (btree-equal-cursor-stack cursor))))
        (let ((children (btree-equal-page-children page (btree-equal-cursor-key cursor))))
          (when (plusp (length children))
            (push (make-btree-equal-cursor-frame
                   :level level :entries children :next 0 :end (1- (length children)))
                  (btree-equal-cursor-stack cursor)))))))

(defun btree-cursor-next-tid (cursor)
  (loop while (btree-equal-cursor-stack cursor)
        for frame = (first (btree-equal-cursor-stack cursor))
        for next = (btree-equal-cursor-frame-next frame)
        for level = (btree-equal-cursor-frame-level frame)
        do (cond
             ((> next (btree-equal-cursor-frame-end frame))
              (pop (btree-equal-cursor-stack cursor)))
             (t
              (let ((entry (elt (btree-equal-cursor-frame-entries frame) next)))
                (incf (btree-equal-cursor-frame-next frame))
                (if (zerop level)
                    (return (cons (car entry) (cdr entry)))
                    (btree-cursor-push-node cursor (1- level) entry)))))))

(defun open-btree-equal-cursor-unlocked (relfilenode key)
  "Start an equality scan under the caller's relation read or write lease."
  (multiple-value-bind (level root) (btree-read-meta relfilenode)
    (let ((cursor (make-btree-equal-cursor :relfilenode relfilenode :key key)))
      (btree-cursor-push-node cursor level root)
      cursor)))

(defun clone-btree-equal-cursor (cursor)
  "Copy the cursor's mutable frames while sharing their immutable decoded entries."
  (let ((copy (copy-btree-equal-cursor cursor)))
    (setf (btree-equal-cursor-stack copy)
          (mapcar #'copy-btree-equal-cursor-frame (btree-equal-cursor-stack cursor)))
    copy))

(defun call-with-btree-equal-cursor (relfilenode key function)
  "Call FUNCTION with an initialized cursor and its scoped read lease."
  (call-with-btree-relation-read-lease
   relfilenode
   (lambda (lease)
     (funcall function (open-btree-equal-cursor-unlocked relfilenode key) lease))))

(defvar *btree-equality-probe-pages* nil
  "Optional statement workspace for the simultaneously held equality root and leaf.")

(defun call-with-btree-equal-tid-probe-unlocked (relfilenode function)
  "Call FUNCTION with an equality probe under the caller's index lease.
A probe also returns the insertion leaf block when no separator is ambiguous."
  (let* ((workspace *btree-equality-probe-pages*)
         (scratch (when (and workspace (or (car workspace) *wal-dirty-store*))
                    (unless (car workspace)
                      (setf (cdr workspace) (make-page)
                            (car workspace) (make-buf-spill-read-cache)))
                    workspace))
         ;; A callback may run another equality probe before either read ends.
         (*btree-equality-probe-pages* nil))
    (multiple-value-bind (root-level root-block) (btree-read-meta relfilenode)
      (with-buf-read-page (root relfilenode root-block :main (and scratch (car scratch)))
        (unless root (ereport "XX000" "index page ~a is missing" root-block))
        (flet ((search-key (key predicate read-leaf)
                 (let ((logical (btree-logical-key key)))
                   (labels ((visit-child (level block)
                              (if (zerop level)
                                  (let ((leaf (funcall read-leaf block)))
                                    (unless leaf
                                      (ereport "XX000" "index page ~a is missing" block))
                                    (values (btree-equal-page-some-tid leaf logical predicate) block))
                                  (with-buf-read-page (child relfilenode block)
                                    (unless child
                                      (ereport "XX000" "index page ~a is missing" block))
                                    (visit level block child))))
                            (visit (level block page)
                              (if (zerop level)
                                  (values (btree-equal-page-some-tid page logical predicate) block)
                                  (let ((children (btree-equal-page-children page logical t))
                                        (child-level (1- level)))
                                    (if (integerp children)
                                        (visit-child child-level children)
                                        (loop for block across children
                                                thereis (nth-value 0 (visit-child child-level block))))))))
                     (visit root-level root-block root)))))
          (call-with-buf-read-page-cache
           relfilenode
           (lambda (read-leaf)
             (let ((probing-p nil))
               (flet ((probe (key predicate)
                        (cond ((null scratch)
                               (search-key key predicate read-leaf))
                              (probing-p
                               ;; Reentry through this same closure must not refill
                               ;; the leaf still being walked by the outer probe.
                               (call-with-buf-read-page-cache
                                relfilenode
                                (lambda (nested-reader)
                                  (search-key key predicate nested-reader))))
                              (t
                               (setf probing-p t)
                               (unwind-protect
                                    (search-key key predicate read-leaf)
                                 (setf probing-p nil))))))
                 (declare (dynamic-extent #'probe))
                 (funcall function #'probe))))
           (and scratch (cdr scratch))))))))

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
nbtsearch.c, this retains only a scan position and one TID at a time. PostgreSQL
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
                                                  (t 6)))))))
                        entries))
         (total (reduce #'+ sizes :initial-value 0))
         (capacity (- +blcksz+ +size-of-page-header+))
         (best (btree-split-index sizes capacity total (and rightmost-append-p (not internal-p)))))
    (unless best (ereport "54000" "index entry is too large"))
    (values (subseq entries 0 best) (subseq entries best))))

(defun btree-plain-leaf-items-valid-p (page count)
  "Check every line pointer and entry shape before a plain-key insertion.
The pinned path shares the portable bounds checks across direct word loads."
  (let ((upper (page-upper page)))
    (macrolet ((valid-item-p (upper start flags len read-field)
                 `(and (= ,flags +lp-normal+)
                       (btree-leaf-item-fits-p ,upper ,start ,len +blcksz+)
                       (let ((field ,read-field))
                         (cond ((logbitp 15 field) nil)
                               ((logbitp 14 field)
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
                             (valid-item-p upper start flags len (sb-sys:sap-ref-16 sap start))))))))
      (do-page-items (page slot start flags len)
        (unless (valid-item-p upper start flags len (page-u16 page start))
          (return-from btree-plain-leaf-items-valid-p nil)))
      t)))

(defun btree-plain-leaf-insert-slot (page key block offset)
  "Find a slot for a plain key without crossing an existing posting's TID range.
A segmented key, non-normal pointer or overlapping posting needs a rebuild."
  (let ((count (page-lp-count page)))
    (unless (btree-plain-leaf-items-valid-p page count)
      (return-from btree-plain-leaf-insert-slot nil))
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
                   (let* ((key-length (logandc2 (page-u16 page start) +btree-posting-flag+))
                          (order (compare-octet-vector-to-span key page (+ start 2) key-length)))
                     (if (or (minusp order)
                             (and (zerop order) (before-or-at-p (- (+ start len) 6))))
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
                  (return-from btree-plain-leaf-insert-slot nil))))))
        low))))

(declaim (inline btree-leaf-page-layout-p))

(defun btree-leaf-page-layout-p (page)
  (and (<= +size-of-page-header+ (page-lower page) (page-upper page) +blcksz+)
       (= (page-u16 page +pd-special-off+) +blcksz+)
       (zerop (mod (- (page-lower page) +size-of-page-header+) +size-of-item-id+))))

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
                        (btree-leaf-page-layout-p page)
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

(defun btree-insert-plain-leaf (page key block offset)
  "Insert into an owned leaf with room for the new tuple and its line pointer.
Return NIL without changing PAGE when the general rebuild or split is needed."
  (when (and (not (btree-storage-key-p key))
             (btree-leaf-page-layout-p page)
             (>= (page-free-space page) (+ +size-of-item-id+ (maxalign (+ (length key) 8)))))
    (let ((slot (btree-plain-leaf-insert-slot page key block offset)))
      (when slot
        (page-add-item page (encode-leaf-entry key block offset) :offset-number slot)))))

(defun btree-insert-branch-entries (relfilenode block)
  "Decode detached internal entries and release the read handle before descending."
  (with-buf-read-page (page relfilenode block)
    (unless page
      (ereport "XX000" "index page ~a is missing" block))
    (btree-page-entries page t)))

(defun btree-insert-branch-child (relfilenode block key &optional scratch)
  "Return the downlink, whether it is last, and whether the encoded search found it."
  (with-buf-read-page (page relfilenode block :main scratch)
    (unless page
      (ereport "XX000" "index page ~a is missing" block))
    (let* ((count (page-lp-count page))
           (logical (btree-logical-key key))
           ;; The first live separator is a fallback and may be stale.
           (bound (and (plusp count)
                       (btree-page-key-lower-bound page logical 2 (1+ count) 4 t)))
           (position (and bound
                          (nth-value 1 (btree-compare-page-key page (1- bound) logical 4)))))
      (if position
          (values (page-u32 page position) (= bound (1+ count)) t)
          (let ((entries (btree-page-entries page t)))
            (unless entries (ereport "XX001" "empty B-tree internal page"))
            (let ((remaining (nthcdr (nth-value 1 (btree-equal-child-range entries key)) entries)))
              (values (cdar remaining) (null (cdr remaining)))))))))

(defun btree-try-plain-insert (relfilenode block page key tid-block tid-off)
  "Insert into an owned plain leaf and write it.
Return NIL when the general insertion path is needed."
  (when (btree-insert-plain-leaf page key tid-block tid-off)
    (buf-write relfilenode block page :main :recycle)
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

(defun btree-packed-leaf-split (page key tid-block tid-off rightmost-p)
  "Split packed plain keys when no posting merge or singleton compaction is needed.
Return private left and right pages and their separator, or NIL for the decoded path."
  (unless (and (not (btree-storage-key-p key)) (btree-leaf-page-layout-p page))
    (return-from btree-packed-leaf-split nil))
  (let* ((slot (btree-plain-leaf-insert-slot page key tid-block tid-off))
         (count (page-lp-count page)))
    (unless slot (return-from btree-packed-leaf-split nil))
    (let ((incoming (encode-leaf-entry key tid-block tid-off))
          (capacity (- +blcksz+ +size-of-page-header+))
          (sizes nil)
          (total 0)
          (last-source nil)
          (last-start 0)
          (last-size 0)
          (last-singleton nil))
      (flet ((item (index)
               (if (= index slot)
                   (values incoming 0 (length incoming))
                   (multiple-value-bind (start flag size)
                       (page-get-lp page (if (< index slot) index (1- index)))
                     (declare (ignore flag))
                     (values page start size)))))
        (loop for index from 1 to (1+ count)
              do (multiple-value-bind (source start length) (item index)
                   (let* ((field (page-u16 source start))
                          (key-start (+ start 2))
                          (key-size (logandc2 field +btree-posting-flag+))
                          (singleton (not (logbitp 14 field)))
                          (size (+ +size-of-item-id+ (maxalign length))))
                     (when last-source
                       (let ((order (btree-compare-packed-key-spans
                                     last-source last-start last-size source key-start key-size)))
                         ;; The decoded path can reorder singletons or compact equal keys.
                         (when (or (plusp order) (and (zerop order) singleton last-singleton))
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
              (let ((left (page-init)) (right (page-init)) (separator nil))
                (set-btree-page-type left +btree-page-leaf+)
                (set-btree-page-type right +btree-page-leaf+)
                (loop for index from 1 to (1+ count)
                      do (multiple-value-bind (source start length) (item index)
                           (unless (page-add-item (if (<= index split) left right)
                                                  source :start start :end (+ start length))
                             (return-from btree-packed-leaf-split nil))
                           (when (= index (1+ split))
                             (let* ((key-start (+ start 2))
                                    (key-size (logandc2 (page-u16 source start)
                                                        +btree-posting-flag+)))
                               (setf separator (subseq source key-start (+ key-start key-size)))))))
                (values left right separator)))))))))

(defun btree-stage-split-pages (relfilenode block old-page new-page separator)
  "Transfer both private sibling pages to the caller's WAL batch."
  (buf-write relfilenode block old-page :main :take-ownership)
  (let ((new-block (buf-nblocks relfilenode)))
    (buf-write relfilenode new-block new-page :main :take-ownership)
    (btree-record-split relfilenode)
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
  (unless (and (not (btree-storage-key-p key)) (btree-leaf-page-layout-p page))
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
      (labels ((item (index)
                 (if (= index slot)
                     (values incoming 0 (length incoming))
                     (multiple-value-bind (start flags size)
                         (page-get-lp page (if (< index slot) index (1- index)))
                       (declare (ignore flags))
                       (values page start size))))
               (packed-tid (source position)
                 (logior (ash (page-u32 source position) 16)
                         (page-u16 source (+ position 4))))
               (same-singleton-p (source key-start key-size index)
                 (multiple-value-bind (next start size) (item index)
                   (declare (ignore size))
                   (let ((field (page-u16 next start)))
                     (and (= field key-size)
                          (zerop (btree-compare-packed-key-spans
                                  source key-start key-size next (+ start 2) field)))))))
        (loop for index from 1 to count
              do (multiple-value-bind (source start length) (item index)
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
                                        (> previous-tid (packed-tid source (+ key-start key-size)))))
                           (return-from btree-rebuild-packed-leaf nil))
                         (when (and (zerop order) singleton-p previous-singleton-p
                                    (>= (btree-posting-span-limit key-size) 2))
                           (setf dedup-possible-p t))))
                     (setf previous-source source
                           previous-key-start key-start
                           previous-key-size key-size
                           previous-tid (packed-tid source (- (+ start length) 6))
                           previous-singleton-p singleton-p)
                     (incf total (+ +size-of-item-id+ (maxalign length))))))
        (unless (or (<= total capacity) dedup-possible-p)
          (return-from btree-rebuild-packed-leaf nil))
        (let ((replacement (page-init))
              (scratch (car *btree-posting-scratch-cell*))
              (dedup-p (> total capacity)))
          (set-btree-page-type replacement +btree-page-leaf+)
          (loop with index = 1 while (<= index count)
                do (multiple-value-bind (source start length) (item index)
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
                             (multiple-value-bind (member member-start member-length) (item (+ index i))
                               (replace scratch member :start1 (+ key-end (* i 6))
                                                       :start2 (- (+ member-start member-length) 6)
                                                       :end2 (+ member-start member-length))))
                           (setf source scratch start 0 length (+ key-end (* group 6)))))
                       (unless (page-add-item replacement source :start start :end (+ start length))
                         (return-from btree-rebuild-packed-leaf nil))
                       (incf index group))))
          replacement)))))

(declaim (inline btree-singleton-entry-fits-p))

(defun btree-singleton-entry-fits-p (key)
  "Check whether KEY and its TID can stand on an otherwise empty leaf."
  (<= (+ +size-of-item-id+ (maxalign (+ 8 (length (btree-pack-key key)))))
      (- +blcksz+ +size-of-page-header+)))

(defun btree-insert-rec (relfilenode level block key tid-block tid-off rightmost-p &optional branch-scratch)
  "Return split details and a rightmost leaf after a non-splitting plain insert.
RIGHTMOST-P means descent used the last child of every ancestor."
  (if (zerop level)
      (let ((page (buf-read relfilenode block)))
        (unless page
          (ereport "XX000" "index page ~a is missing" block))
        (when (btree-try-plain-insert relfilenode block page key tid-block tid-off)
          (return-from btree-insert-rec (values nil nil nil (and rightmost-p block))))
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
            (return-from btree-insert-rec (values nil nil nil))))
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
                  (values nil nil nil))
                (multiple-value-bind (old-entries new-entries)
                    (btree-split-entries all nil rightmost-append-p)
                  (btree-stage-split relfilenode block old-entries new-entries nil))))))
      (multiple-value-bind (child last-child-p encoded-route-p)
          (btree-insert-branch-child relfilenode block key branch-scratch)
        (multiple-value-bind (split-p sep new-block rightmost-leaf)
            (btree-insert-rec relfilenode (1- level) child
                              key tid-block tid-off (and rightmost-p last-child-p) branch-scratch)
          (if (not split-p)
              ;; Only encoded searches certify the same probes for a larger key.
              (values nil nil nil (and encoded-route-p rightmost-leaf))
              ;; The relation lock protects this parent through the split.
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
                      (btree-stage-split relfilenode block old-entries new-entries t)))))))))

(defstruct btree-insert-route
  "Insertion hints for one series of writes to an index.
Hold the writer lock and use this route for every insertion into the index
during the series. Discard the route if an enclosing WAL batch aborts.
ROOT-BLOCK is NIL until the first metapage read."
  rightmost-leaf
  last-key
  root-level
  root-block)

(defun btree-insert-unlocked (relfilenode key tid-block tid-off &optional checked-leaf branch-scratch route)
  "Insert under the caller's writer lock.
CHECKED-LEAF comes from an equality probe for KEY under the same writer lock.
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
            (multiple-value-bind (split-p sep new-block leaf)
                (btree-insert-rec relfilenode level root key tid-block tid-off t branch-scratch)
              (setf next-rightmost leaf)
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

(defun btree-insert (relfilenode key tid-block tid-off)
  (with-btree-relation-lock (relfilenode)
    (btree-insert-unlocked relfilenode key tid-block tid-off)))

(declaim (inline btree-vacuum-tid-key))

(defun btree-vacuum-tid-key (block offset)
  "Pack the leaf's 32-bit block and 16-bit offset into a hash key without a cons pair."
  (declare (type (unsigned-byte 32) block)
           (type (unsigned-byte 16) offset))
  (logior (ash block 16) offset))

(declaim (inline btree-vacuum-encoded-tid))

(defun btree-vacuum-encoded-tid (page start size)
  (let ((tid (- (+ start size) 6)))
    (btree-vacuum-tid-key (page-u32 page tid) (page-u16 page (+ tid 4)))))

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
          do (setf (gethash (btree-vacuum-tid-key block offset) dead) t))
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
  "Validate every leaf item and return :COPY for a deletion, plus posting presence."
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
                    (unless delete-p
                      (setf delete-p (btree-vacuum-dead-tid-p
                                      dead (btree-vacuum-encoded-tid page start size)))))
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
                      (unless delete-p
                        (setf delete-p
                              (loop repeat count for position from key-end by 6
                                      thereis (btree-vacuum-dead-tid-p
                                               dead (btree-vacuum-encoded-tid page position 6))))))))))
             (values (when delete-p :copy) postings-p))))
    (declare (inline scan))
    (if (and (typep page '(simple-array (unsigned-byte 8) (*))) (= (length page) +blcksz+))
        (scan page t)
        (scan page nil))))

(defun btree-vacuum-copy-leaf-survivors (page dead)
  "Pack validated encoded leaf entries into a new WAL-owned page."
  (let* ((recycled (wal-take-recycled-dirty-page))
         (replacement (if recycled (page-init recycled) (page-init))))
    (set-btree-page-type replacement +btree-page-leaf+)
    (flet ((copy-survivors (source destination)
             (let ((lower (page-lower destination))
                   (upper (page-upper destination))
                   (destination-slot 0))
               (declare (type fixnum lower upper destination-slot)
                        (inline maxalign page-u16 page-u32 page-set-lp page-set-u32))
               (do-live-page-items (source slot start size t)
                 (locally (declare (type (unsigned-byte 15) start size))
                   (unless (btree-vacuum-dead-tid-p dead (btree-vacuum-encoded-tid source start size))
                     (incf lower +size-of-item-id+)
                     (decf upper (the fixnum (maxalign size)))
                     (when (< upper lower)
                       (ereport "XX000" "could not rebuild B-tree leaf page"))
                     (if (<= size 256)
                         (replace destination source :start1 upper :start2 start :end2 (+ start size))
                         (locally (declare (notinline replace))
                           (replace destination source :start1 upper :start2 start :end2 (+ start size))))
                     (page-set-lp destination (incf destination-slot) upper +lp-normal+ size))))
               (setf (page-lower destination) lower
                     (page-upper destination) upper))))
      (declare (inline copy-survivors))
      (if (and (typep page '(simple-array (unsigned-byte 8) (*)))
               (typep replacement '(simple-array (unsigned-byte 8) (*))))
          (locally (declare (optimize (speed 3))) (copy-survivors page replacement))
          (copy-survivors page replacement)))
    replacement))

(defun btree-vacuum-posting-survivor-item (page start size dead positions)
  "Return the surviving item's source span, or NIL if all its TIDs died."
  (declare (type (simple-array (unsigned-byte 16) (*)) positions))
  (flet ((pack-survivors (page)
           (multiple-value-bind (field count key-end) (btree-leaf-item-shape page start size)
             (let ((kept 0))
               (loop repeat count for position from key-end by 6
                     unless (btree-vacuum-dead-tid-p dead (btree-vacuum-encoded-tid page position 6))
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
  (let ((replacement (page-init))
        (positions (make-array +btree-max-posting-tids+ :element-type '(unsigned-byte 16))))
    (declare (dynamic-extent positions))
    (set-btree-page-type replacement +btree-page-leaf+)
    (do-live-page-items (page slot start size t)
      (multiple-value-bind (item from to)
          (btree-vacuum-posting-survivor-item page start size dead positions)
        (when (and item (not (page-add-item replacement item :start from :end to :allow-reuse nil)))
          (ereport "XX000" "could not rebuild B-tree leaf page"))))
    replacement))

(defun btree-vacuum-rebuild-leaf (page dead)
  "Build a replacement only when a validated leaf contains an entry to remove."
  (multiple-value-bind (action postings-p) (btree-vacuum-leaf-action page dead)
    (when action
      (if postings-p
          (btree-vacuum-copy-leaf-with-postings page dead)
          (btree-vacuum-copy-leaf-survivors page dead)))))

(defun btree-vacuum-delete-page-tids (relfilenode block dead handle scratch)
  (let ((replacement
          (with-buf-read-page (page relfilenode block :main scratch handle)
            (when (and page (= (btree-page-type page) +btree-page-leaf+))
              (btree-vacuum-rebuild-leaf page dead)))))
    (when replacement
      ;; The caller's relation gate keeps the leaf stable after the borrow ends.
      ;; Rebuilding writes into a zeroed page, so the gap has no older data.
      (with-wal-page-batch
        (buf-write relfilenode block replacement :main :recycle nil
                   (if *wal-certified-page-gaps-p*
                       (- (page-upper replacement) (page-lower replacement))
                       0))
        (btree-record-mutation relfilenode))
      t)))

(defun btree-vacuum-scan-tids (relfilenode dead nblocks
                               &key exclusive after-page-function stop-requested-p maintenance-write-interval)
  (let* ((handle (make-buf-page-handle))
         (scratch (make-page))
         (*smgr-read-window* (when (>= nblocks 4) (make-smgr-read-window scratch nblocks)))
         (writes 0)
         (writes-until-maintenance maintenance-write-interval))
    (dotimes (block nblocks writes)
      (when (and stop-requested-p (funcall stop-requested-p))
        (return-from btree-vacuum-scan-tids :stopped))
      (check-for-interrupts)
      (let ((result (if exclusive
                        (btree-vacuum-delete-page-tids relfilenode block dead handle scratch)
                        (with-btree-relation-lock (relfilenode :stop-requested-p stop-requested-p)
                          (btree-vacuum-delete-page-tids relfilenode block dead handle scratch)))))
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

(defun btree-vacuum-delete-from-store (relfilenode dead &key after-page-function stop-requested-p maintenance-write-interval)
  "Remove index entries in DEAD, retrying before a write-locked final scan.
Commit accepted index edits before returning, including on cooperative stop.
A heap batch can reuse the same store for sequential index scans.
MAINTENANCE-WRITE-INTERVAL allows incremental publication between page locks
during the retryable scan. The final pass keeps its relation lock until commit."
  (when dead
    (let ((retries 0))
      (flet ((scan-and-commit (exclusive)
               (let ((outcome (btree-vacuum-scan-tids
                               relfilenode dead (buf-nblocks relfilenode)
                               :exclusive exclusive :after-page-function after-page-function
                               :stop-requested-p stop-requested-p
                               :maintenance-write-interval
                               (unless exclusive maintenance-write-interval))))
                 (wal-commit-maintenance)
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

(defun encode-index-octet-key (tag octets terminator-width)
  "Build an exact-size key for one tagged octet value."
  (let ((key (make-array (+ 1 (length octets) terminator-width)
                         :element-type '(unsigned-byte 8) :initial-element 0)))
    (setf (aref key 0) tag)
    (replace key octets :start1 1)
    key))

(declaim (inline signed-index-bits))

(defun encode-index-inline-text-key (octets)
  "Encode an already-transcoded singleton text key, or defer zero escaping."
  (unless (position 0 octets)
    (encode-index-octet-key +btree-text-key-tag+ octets 2)))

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

(defun write-fixed-index-key-component (key start tag bits width)
  "Fill one fixed-width component using the ordered tag and bits."
  (setf (aref key start) tag)
  (loop for offset from (1+ start)
        for shift from (* 8 (1- width)) downto 0 by 8
        do (setf (aref key offset) (ldb (byte 8 shift) bits)))
  key)

(defun encode-single-index-component (value type)
  "Encode common standalone keys directly, returning NIL for the general path."
  (unless (eq value +null+)
    (multiple-value-bind (tag bits width) (fixed-index-key-component value type)
      (when tag
        (return-from encode-single-index-component
          (write-fixed-index-key-component
           (make-array (1+ width) :element-type '(unsigned-byte 8))
           0 tag bits width)))))
  (case type
    ((:pg-lsn-array :xid8-array :oid8-array)
     (when (sql-array-p value)
       (write-unsigned-array-index-key
        value (make-array (unsigned-array-index-key-size value)
                          :element-type '(unsigned-byte 8)) 0)))
    (:uuid
     (when (sql-uuid-p value)
       (encode-index-octet-key 20 (sql-uuid-bytes value) 0)))
    ((:varchar :text :name)
     (when (stringp value)
       (encode-index-inline-text-key (string->bytes value))))))

(defun encode-index-key (values types)
  "Encode index column values so that byte-wise order matches SQL order for
supported types. Null sorts before any non-null value; ints are sign-flipped.
Bytea escapes zero octets and uses a zero terminator to preserve lexicographic
order, including prefixes, in composite keys."
  (when (and (null (rest values)) (null (rest types)))
    (let ((key (encode-single-index-component (first values) (first types))))
      (when key (return-from encode-index-key key))))
  ;; Reserve one small buffer for common fixed-width keys and their type tag.
  (let ((out (make-array 17 :adjustable t :fill-pointer 0
                            :element-type '(unsigned-byte 8))))
    (labels ((push-byte (b) (vector-push-extend b out))
             (push-int-be (v bytes)
               (loop for shift from (* 8 (1- bytes)) downto 0 by 8
                     do (push-byte (ldb (byte 8 shift) v))))
             (push-terminated-octets (bytes)
               (cond ((position 0 bytes)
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
                   ((eq ty :numeric)
                    (push-byte 4)
                    (cond ((eq v :numeric-negative-infinity) (push-byte 0))
                          ((eq v :numeric-positive-infinity) (push-byte 4))
                          ((eq v :numeric-nan) (push-byte 5))
                          (t
                           (let* ((coefficient (sql-numeric-coefficient v))
                                  (negative (minusp coefficient)))
                             (cond ((zerop coefficient) (push-byte 2))
                                   (t
                                    (push-byte (if negative 1 3))
                                    (let* ((digits (format nil "~d" (abs coefficient)))
                                           (exponent (- (length digits) (sql-numeric-scale v)))
                                           (end (length digits))
                                           (biased (logxor (logand exponent #xffffffff) #x80000000)))
                                      (loop while (and (> end 1) (char= (char digits (1- end)) #\0))
                                            do (decf end))
                                      (labels ((ordered-byte (byte)
                                                 (push-byte (if negative (logxor byte #xff) byte))))
                                        (loop for shift from 24 downto 0 by 8
                                              do (ordered-byte (ldb (byte 8 shift) biased)))
                                        (loop for i below end
                                              do (ordered-byte (1+ (digit-char-p (char digits i)))))
                                        (ordered-byte 0)))))))))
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
