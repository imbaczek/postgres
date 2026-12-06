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

(defun decode-leaf-entry (v)
  (multiple-value-bind (key end) (btree-unpack-key v (page-u16 v 0))
    (unless (= (length v) (+ end 6))
      (ereport "XX001" "invalid index leaf entry"))
    (list key (page-u32 v end) (page-u16 v (+ end 4)))))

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

(defun btree-page-entries (page internal-p)
  (let ((entries '()))
    (do-live-page-items (page offnum off len)
      (let ((raw (subseq page off (+ off len))))
        (push (if internal-p
                  (decode-internal-entry raw)
                  (decode-leaf-entry raw))
              entries)))
    (nreverse entries)))

(defun btree-page-build (entries internal-p)
  (let ((page (page-init)))
    (set-btree-page-type page (if internal-p
                                  +btree-page-internal+
                                  +btree-page-leaf+))
    (dolist (e entries)
      (let ((item (if internal-p
                      (encode-internal-entry (car e) (cdr e))
                      (encode-leaf-entry (first e) (second e) (third e)))))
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

(defun btree-map-prefix-entries-unlocked (relfilenode prefix function)
  "Visit matching leaf entries in index order under the caller's relation lease."
  (multiple-value-bind (level root) (btree-read-meta relfilenode)
    (let ((upper (copy-seq prefix)))
      (loop for i downfrom (1- (length upper)) to 0
            when (< (aref upper i) 255)
              do (incf (aref upper i))
                 (setf upper (subseq upper 0 (1+ i)))
                 (return)
            finally (setf upper nil))
      (labels ((walk (depth block)
                 (let ((entries
                         (with-buf-read-page (page relfilenode block)
                           (unless page (ereport "XX001" "index page ~a is missing" block))
                           (btree-page-entries page (plusp depth)))))
                   (if (zerop depth)
                       (dolist (entry entries)
                         (let ((key (btree-logical-key (first entry))))
                           (when (and (<= (length prefix) (length key))
                                      (loop for i below (length prefix)
                                            always (= (aref prefix i) (aref key i))))
                             (funcall function entry))))
                       (loop for remaining on entries
                             for entry = (first remaining)
                             for next = (second remaining)
                             when (and (or (null next) (not (key< (car next) prefix)))
                                       (or (null upper) (key< (car entry) upper)))
                               do (walk (1- depth) (cdr entry)))))))
        (walk level root))))
  (values))

(defun btree-prefix-entries-unlocked (relfilenode prefix)
  "Return matching leaf entries in index order under the caller's relation lease."
  (let ((matches nil))
    (btree-map-prefix-entries-unlocked relfilenode prefix
                                       (lambda (entry) (push entry matches)))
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
  level entries page next end)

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

(declaim (inline validate-btree-leaf-item))

(defun validate-btree-leaf-item (page start size)
  "Return a validated leaf entry's encoded key-length field."
  (unless (and (>= size 8) (<= (page-upper page) start (+ start size) (length page)))
    (ereport "XX001" "invalid index leaf entry"))
  (let ((field (page-u16 page start)))
    (unless (= size (+ (logand field #x7fff) 8))
      (ereport "XX001" "invalid index leaf entry"))
    field))

(defun btree-scan-leaf-tid (page slot lower upper &optional equality-key)
  (with-live-page-item (page slot start length)
    (let* ((field (validate-btree-leaf-item page start length))
           (key-length (logand field #x7fff))
           (key-start (+ start 2))
           (end (+ start length)))
      (cond ((logbitp 15 field)
             (let* ((entry (decode-leaf-entry (subseq page start end)))
                    (key (first entry)))
               (when (if equality-key
                         (zerop (key-compare key equality-key))
                         (and (btree-scan-bound-allows-p key lower 1)
                              (btree-scan-bound-allows-p key upper -1)))
                 (cons (second entry) (third entry)))))
            ((if equality-key
                 (zerop (compare-octet-vector-to-span (btree-logical-key equality-key)
                                                      page key-start key-length))
                 (and (btree-key-slice-in-scan-p page key-start key-length lower 1)
                      (btree-key-slice-in-scan-p page key-start key-length upper -1)))
             (let ((tid (+ key-start key-length)))
               (cons (page-u32 page tid) (page-u16 page (+ tid 4)))))))))

(defun btree-scan-next-tid (cursor &optional leaf-scratch)
  "Yield one in-range heap TID while the caller holds the relation lease.
A detaching clone can give newly visited leaves a private LEAF-SCRATCH cell."
  (let ((step (btree-scan-cursor-step cursor)))
    (loop for frame = (first (btree-scan-cursor-stack cursor))
          while frame
          for position = (btree-scan-frame-next frame)
          for level = (btree-scan-frame-level frame)
          do (if (plusp (* step (- position (btree-scan-frame-end frame))))
                 (pop (btree-scan-cursor-stack cursor))
                 (progn
                   (incf (btree-scan-frame-next frame) step)
                   (if (plusp level)
                       (btree-scan-push-node cursor (1- level)
                                             (cdr (aref (btree-scan-frame-entries frame) position))
                                             leaf-scratch)
                       (let ((tid (btree-scan-leaf-tid (btree-scan-frame-page frame) position
                                                       (btree-scan-cursor-lower cursor)
                                                       (btree-scan-cursor-upper cursor))))
                         (when tid (return tid)))))))))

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

(defun btree-compare-page-key (page slot logical value-size)
  "Compare LOGICAL with a stored key and return the offset of its value."
  (with-live-page-item (page slot start length)
    (unless (and (>= length (+ 2 value-size))
                 (<= (page-upper page) start (+ start length) (length page)))
      (ereport "XX001" "invalid B-tree page entry"))
    (let* ((field (page-u16 page start))
           (key-length (logand field #x7fff))
           (key-start (+ start 2)))
      (unless (= length (+ 2 key-length value-size))
        (ereport "XX001" "invalid B-tree page entry"))
      (values (if (logbitp 15 field)
                  (key-compare logical
                               (btree-unpack-key (subseq page start (+ start length)) field))
                  (compare-octet-vector-to-span logical page key-start key-length))
              (+ key-start key-length)))))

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
          do (multiple-value-bind (order offset) (btree-compare-page-key page slot logical 6)
               (cond ((null order))
                     ((minusp order) (return nil))
                     ((and (zerop order)
                           (funcall predicate (page-u32 page offset) (page-u16 page (+ offset 4))))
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

(defun btree-split-entries (entries internal-p)
  "Split ENTRIES at a fitting boundary that balances occupied page bytes.
Include each encoded entry's alignment and line pointer, as page-add-item does.
Both pages must be nonempty; signal 54000 if no boundary fits."
  (let* ((sizes (mapcar (lambda (entry)
                          (multiple-value-bind (payload field)
                              (btree-pack-key (if internal-p (car entry) (first entry)))
                            (declare (ignore field))
                            (+ +size-of-item-id+
                               (maxalign (+ (length payload) (if internal-p 6 8))))))
                        entries))
         (total (reduce #'+ sizes :initial-value 0))
         (capacity (- +blcksz+ +size-of-page-header+))
         (left 0)
         (best nil)
         (best-difference nil))
    (loop for size in (butlast sizes)
          for split from 1
          do (incf left size)
             (let ((right (- total left)))
               (when (and (<= left capacity) (<= right capacity)
                          (or (null best-difference)
                              (< (abs (- left right)) best-difference)))
                 (setf best split best-difference (abs (- left right))))))
    (unless best (ereport "54000" "index entry is too large"))
    (values (subseq entries 0 best) (subseq entries best))))

(defun btree-plain-leaf-insert-slot (page key block offset)
  "Validate a packed plain-key leaf and find the lower bound of KEY and its TID.
Return NIL when a segmented key or non-normal pointer needs the rebuild path."
  (let ((count (page-lp-count page))
        (upper (page-upper page)))
    (loop for i from 1 to count
          do (multiple-value-bind (start flags len) (page-get-lp page i)
               (unless (and (= flags +lp-normal+) (>= len 8)
                            (<= upper start (+ start len) +blcksz+)
                            (= (page-u16 page start) (- len 8)))
                 (return-from btree-plain-leaf-insert-slot nil))))
    (let ((low 1)
          (high (1+ count)))
      (loop while (< low high)
            for middle = (ash (+ low high) -1)
            do (multiple-value-bind (start flags len) (page-get-lp page middle)
                 (declare (ignore flags))
                 (let* ((key-length (- len 8))
                        (order (compare-octet-vector-to-span key page (+ start 2) key-length))
                        (tid (+ start 2 key-length)))
                   (if (or (minusp order)
                           (and (zerop order)
                                (let ((other-block (page-u32 page tid)))
                                  (or (< block other-block)
                                      (and (= block other-block)
                                           (<= offset (page-u16 page (+ tid 4))))))))
                       (setf high middle)
                       (setf low (1+ middle))))))
      low)))

(defun btree-insert-plain-leaf (page key block offset)
  "Insert into an owned leaf with room for the new tuple and its line pointer.
Return NIL without changing PAGE when the general rebuild or split is needed."
  (when (and (not (btree-storage-key-p key))
             (<= +size-of-page-header+ (page-lower page) (page-upper page) +blcksz+)
             (= (page-u16 page +pd-special-off+) +blcksz+)
             (zerop (mod (- (page-lower page) +size-of-page-header+) +size-of-item-id+))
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

(defun btree-insert-branch-child (relfilenode block key)
  "Find the rightmost matching downlink and release the page before descent."
  (with-buf-read-page (page relfilenode block)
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
          (page-u32 page position)
          (let ((entries (btree-page-entries page t)))
            (unless entries (ereport "XX001" "empty B-tree internal page"))
            (cdr (nth (nth-value 1 (btree-equal-child-range entries key)) entries)))))))

(defun btree-try-plain-insert (relfilenode block page key tid-block tid-off)
  "Insert into an owned plain leaf and write it.
Return NIL when the general insertion path is needed."
  (when (btree-insert-plain-leaf page key tid-block tid-off)
    (buf-write relfilenode block page :main :recycle)
    (mark-dirty relfilenode)
    t))

(defun btree-insert-rec (relfilenode level block key tid-block tid-off)
  "Return (values split-p separator new-block)."
  (if (zerop level)
      (let ((page (buf-read relfilenode block)))
        (unless page
          (ereport "XX000" "index page ~a is missing" block))
        (when (btree-try-plain-insert relfilenode block page key tid-block tid-off)
          (return-from btree-insert-rec (values nil nil nil)))
        (let* ((entries (btree-page-entries page nil))
               (new-entry (list key tid-block tid-off))
               (all (sort (cons new-entry entries) #'leaf-entry-less-p))
               (built (btree-page-build all nil)))
          (if built
              (progn
                (buf-write relfilenode block built)
                (mark-dirty relfilenode)
                (values nil nil nil))
              (multiple-value-bind (old-entries new-entries)
                  (btree-split-entries all nil)
                (let ((old-page (btree-page-build old-entries nil))
                      (new-page (btree-page-build new-entries nil)))
                  (unless (and old-page new-page)
                    (ereport "54000" "index entry is too large"))
                  (buf-write relfilenode block old-page)
                  (let ((new-block (buf-nblocks relfilenode)))
                    (buf-write relfilenode new-block new-page)
                    (btree-record-split relfilenode)
                    (wal-mark-btree-split)
                    (mark-dirty relfilenode)
                    (values t (first (first new-entries)) new-block)))))))
      (let ((child (btree-insert-branch-child relfilenode block key)))
        (multiple-value-bind (split-p sep new-block)
            (btree-insert-rec relfilenode (1- level) child
                              key tid-block tid-off)
          (if (not split-p)
              (values nil nil nil)
              ;; The relation lock protects this parent through the split.
              (let* ((entries (btree-insert-branch-entries relfilenode block))
                     (chosen-index (nth-value 1 (btree-equal-child-range entries key)))
                     (all (append (subseq entries 0 (1+ chosen-index))
                                  (list (cons sep new-block))
                                  (subseq entries (1+ chosen-index))))
                     (built (btree-page-build all t)))
                (if built
                    (progn
                      (buf-write relfilenode block built)
                      (mark-dirty relfilenode)
                      (values nil nil nil))
                    (multiple-value-bind (old-entries new-entries)
                        (btree-split-entries all t)
                      (let ((old-page (btree-page-build old-entries t))
                            (new-page (btree-page-build new-entries t)))
                        (unless (and old-page new-page)
                          (ereport "54000" "index internal entry is too large"))
                        (buf-write relfilenode block old-page)
                        (let ((new-block (buf-nblocks relfilenode)))
                          (buf-write relfilenode new-block new-page)
                          (btree-record-split relfilenode)
                          (wal-mark-btree-split)
                          (mark-dirty relfilenode)
                          (values t (car (first new-entries)) new-block)))))))))))

(defun btree-insert-unlocked (relfilenode key tid-block tid-off &optional checked-leaf)
  "Insert under the caller's writer lock.
CHECKED-LEAF must come from an equality probe for KEY under the same uninterrupted writer lock."
  (with-wal-page-batch
    (unless (and checked-leaf
                 (let ((page (buf-read relfilenode checked-leaf)))
                   (and page (btree-try-plain-insert relfilenode checked-leaf page
                                                     key tid-block tid-off))))
      (multiple-value-bind (level root) (btree-read-meta relfilenode)
        (multiple-value-bind (split-p sep new-block)
            (btree-insert-rec relfilenode level root key tid-block tid-off)
          (when split-p
            (wal-mark-btree-split)
            (let ((old-root root))
              (setf root (buf-nblocks relfilenode))
              (let ((root-page (btree-page-build
                                (list (cons (empty-key) old-root)
                                      (cons sep new-block))
                                t)))
                (unless root-page
                  (ereport "54000" "index root is too large"))
                (buf-write relfilenode root root-page)
                (btree-write-meta relfilenode (1+ level) root)))))))
    ;; Track non-splitting inserts too, like PostgreSQL's scan-position checks
    ;; around concurrent leaf changes in nbtsearch.c.
    (btree-record-mutation relfilenode))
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
  "Validate every leaf entry and return :COPY when an encoded TID must be removed."
  (let ((delete-p nil))
    (do-live-page-items (page slot start size t)
      (let ((field (validate-btree-leaf-item page start size)))
        (when (logbitp 15 field)
          (map-btree-key-segments
           page (+ start 2) (- (+ start size) 6)
           (lambda (flag payload next raw)
             (when (= flag 1)
               (pglz-validate page raw :start payload :end next)))))
        (when (and (not delete-p)
                   (btree-vacuum-dead-tid-p dead (btree-vacuum-encoded-tid page start size)))
          (setf delete-p t))))
    (when delete-p :copy)))

(defun btree-vacuum-copy-leaf-survivors (page dead)
  "Pack validated encoded leaf entries into a new WAL-owned page."
  (let* ((recycled (wal-take-recycled-dirty-page))
         (replacement (if recycled (page-init recycled) (page-init))))
    (set-btree-page-type replacement +btree-page-leaf+)
    (flet ((copy-survivors (source destination)
             (let ((lower (page-lower destination))
                   (upper (page-upper destination))
                   (destination-slot 0))
               (declare (type fixnum lower upper destination-slot))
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

(defun btree-vacuum-rebuild-leaf (page dead)
  "Build a replacement only when a validated leaf contains an entry to remove."
  (when (btree-vacuum-leaf-action page dead)
    (btree-vacuum-copy-leaf-survivors page dead)))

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
                               &key exclusive after-page-function stop-requested-p)
  (let* ((handle (make-buf-page-handle))
         (scratch (make-page))
         (*smgr-read-window* (when (>= nblocks 4) (make-smgr-read-window scratch nblocks)))
         (writes 0))
    (dotimes (block nblocks writes)
      (when (and stop-requested-p (funcall stop-requested-p))
        (return-from btree-vacuum-scan-tids :stopped))
      (check-for-interrupts)
      (let ((result (if exclusive
                        (btree-vacuum-delete-page-tids relfilenode block dead handle scratch)
                        (with-btree-relation-lock (relfilenode :stop-requested-p stop-requested-p)
                          (btree-vacuum-delete-page-tids relfilenode block dead handle scratch)))))
        (cond ((eq result :stopped) (return-from btree-vacuum-scan-tids :stopped))
              (result (incf writes))))
      ;; Tests use this hook to force splits between page visits. The final pass
      ;; deliberately omits it while holding the split barrier.
      (when (and after-page-function (not exclusive))
        (funcall after-page-function relfilenode block)))))

(defun btree-vacuum-delete-from-store (relfilenode dead &key after-page-function stop-requested-p)
  "Remove index entries in DEAD, retrying before a write-locked final scan.
Commit accepted index edits before returning, including on cooperative stop.
A heap batch can reuse the same store for sequential index scans."
  (when dead
    (let ((retries 0))
      (flet ((scan-and-commit (exclusive)
               (let ((outcome (btree-vacuum-scan-tids
                               relfilenode dead (buf-nblocks relfilenode)
                               :exclusive exclusive :after-page-function after-page-function
                               :stop-requested-p stop-requested-p)))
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

(defun encode-single-index-component (value type)
  "Encode common standalone keys directly, returning NIL for the general path."
  (unless (eq value +null+)
    (multiple-value-bind (tag bits width) (fixed-index-key-component value type)
      (when tag
        (let ((key (make-array (1+ width) :element-type '(unsigned-byte 8))))
          (setf (aref key 0) tag)
          (loop for offset from 1 to width
                for shift from (* 8 (1- width)) downto 0 by 8
                do (setf (aref key offset) (ldb (byte 8 shift) bits)))
          (return-from encode-single-index-component key)))))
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
