;;;; smgr.lisp -- relation file storage: one file per relfilenode.

(in-package #:pg)

(defvar *relation-streams* (make-hash-table :test #'equal))
(defvar *smgr-lock* (sb-thread:make-mutex :name "pg smgr lock"))

(defvar *smgr-page-generation* 0
  "Generation for clean scratch reads, guarded by *SMGR-LOCK*.")

;; Clean pages are immutable after validation.  The key names a fork and
;; block within the current storage domain; a change of incarnation, PGDATA,
;; or stream table clears the lookup table.  A retired vector may still be
;; held by a reader, but cannot be found by a later lookup.
;;
;; *SMGR-LOCK* serializes lookup, fill, and physical mutation.  Where needed,
;; acquire the WAL page-state lock before it, and the borrow lock after it.
;; Eviction skips borrowed vectors; if no slot is available, a validated read
;; is returned without admission.  SMGR-READ remains a physical read.
(defvar *smgr-clean-pages* (make-hash-table :test #'equal))
(defvar *smgr-clean-limit-pages* 14336
  "Allow 112 MiB of clean pages, allocated on demand.
Leave room for transient copies during garbage collection as the cache fills.")
(defvar *smgr-clean-slots* #())
(defvar *smgr-clean-next-slot* 0)
(defvar *smgr-clean-incarnation* nil)
(defvar *smgr-clean-pgdata* nil)
(defvar *smgr-clean-streams* nil)

(defconstant +smgr-deferred-page-bytes+ (* 256 1024))
(defconstant +smgr-deferred-page-count+ 4096)

(defconstant +smgr-deferred-record-budget+ (* 64 1024 1024))

(defconstant +smgr-deferred-image-count+ 16384)

(defstruct smgr-deferred-page-owner
  node streams pgdata incarnation stream blocks
  (images (make-hash-table :test 'eql))
  (prefix-bytes 0) (record-budget-used 0))

(defvar *smgr-deferred-page-owner* nil
  "The single heap vacuum's durable, unapplied page images, under SMGR-LOCK.")
(defvar *smgr-deferred-write-owner* nil
  "Owner permitted to defer eligible home writes from the current durable spool.")

(defun smgr-current-deferred-owner ()
  (let ((owner *smgr-deferred-page-owner*))
    (when (and owner
               (eq *relation-streams* (smgr-deferred-page-owner-streams owner))
               (equal *pgdata* (smgr-deferred-page-owner-pgdata owner)))
      owner)))

(defun smgr-deferred-relation-owner (relfilenode fork)
  (when (eq fork :main)
    (let ((owner (smgr-current-deferred-owner)))
      (when (and owner (eql relfilenode (smgr-deferred-page-owner-node owner)))
        owner))))

(defun smgr-restore-deferred-page (image page)
  (declare (ftype function wal-restore-primary-page-span))
  (if (consp image)
      (wal-restore-primary-page-span page (car image) (cdr image))
      (progn (replace page image)
             (fill page 0 :start (length image)))))

(defun smgr-deferred-read-page-locked (owner block incarnation scratch)
  "Return a private copy of the deferred image after matching storage identity."
  (when (and owner (eq incarnation (smgr-deferred-page-owner-incarnation owner)))
    (let ((image (gethash block (smgr-deferred-page-owner-images owner))))
      (when image
        (values (smgr-restore-deferred-page image (or scratch (make-page))) image)))))

(defun relation-file-relative-path (relfilenode fork)
  "Return the physical fork path relative to the data directory."
  (format nil "base/~a~a" relfilenode
          (case fork
            (:main "")
            (:visibility ".vm")
            (otherwise (error "unknown relation fork ~a" fork)))))

(defun relation-file-path (relfilenode &optional (fork :main))
  (pgdata-resolve-path (relation-file-relative-path relfilenode fork) *pgdata*))

(defun smgr-relation-file-size (relfilenode fork)
  "Return on-disk bytes for a relation fork, or zero if it is absent."
  (handler-case
      (sb-posix:stat-size (sb-posix:stat (namestring (relation-file-path relfilenode fork))))
    (sb-posix:syscall-error (condition)
      (if (= (sb-posix:syscall-errno condition) sb-posix:enoent)
          0
          (error condition)))))

(defvar *smgr-redo-p* nil)
(defvar *smgr-redo-existing-main-forks* nil)

(defun smgr-open-locked (relfilenode &optional (fork :main) create)
  ;; Defer interrupts across opening and cache registration so the cached
  ;; stream has an owner before a queued interrupt can be delivered.
  (let ((key (list relfilenode fork)))
    (or (gethash key *relation-streams*)
        (sb-sys:without-interrupts
          (setf (gethash key *relation-streams*)
                (open-relation-file (relation-file-path relfilenode fork) :create create))))))

(defun smgr-write-open-locked (relfilenode fork)
  ;; Redo may need to restore a fork first created (or subsequently dropped)
  ;; in the replay range. A main fork referenced at primary startup already
  ;; had to exist before that catalog was published.
  (smgr-open-locked relfilenode fork
                    (or (eq fork :visibility)
                        (and *smgr-redo-p*
                             (not (and *smgr-redo-existing-main-forks*
                                       (gethash relfilenode *smgr-redo-existing-main-forks*)))))))

(defun smgr-create (relfilenode &key redo)
  "Durably create an empty main fork before publishing its catalog identity.
REDO permits an existing file and never truncates it, matching smgrcreate redo."
  (let ((path (relation-file-path relfilenode)))
    (sb-thread:with-mutex (*smgr-lock*)
      (when (and (not redo) (probe-file path))
        (error "relation storage already exists: ~a" path))
      (incf *smgr-page-generation*)
      (fsync-stream (smgr-open-locked relfilenode :main t)))
    (fsync-directory (merge-pathnames "base/" *pgdata*)))
  (values))

(defun smgr-nblocks (relfilenode &optional (fork :main))
  (sb-thread:with-mutex (*smgr-lock*)
    (let ((stream (gethash (list relfilenode fork) *relation-streams*)))
      (cond (stream (relation-nblocks stream))
            ((and (eq fork :visibility)
                  (not (probe-file (relation-file-path relfilenode fork)))) 0)
            (t (relation-nblocks (smgr-open-locked relfilenode fork)))))))

(defstruct (smgr-read-window
            (:constructor make-smgr-read-window (scratch block-limit &optional sequential-only-p)))
  scratch
  block-limit
  sequential-only-p
  bytes
  stream
  generation
  previous-block
  (start 0)
  (end 0))

(defvar *smgr-read-window* nil
  "Optional scan-owned window for the matching scratch page.")

(defun smgr-read-window-page (window stream block)
  "Copy a whole physical page from WINDOW under *SMGR-LOCK*.
The caller still resolves private and WAL-visible pages and validates the copy.
Sequential-only windows wait for adjacent clean reads before allocating read-ahead space."
  (declare (ftype function call-with-backend-io-wait))
  (let* ((scratch (smgr-read-window-scratch window))
         (current (and (eq stream (smgr-read-window-stream window))
                       (eql *smgr-page-generation* (smgr-read-window-generation window))))
         (sequential (and current (eql (1- block) (smgr-read-window-previous-block window)))))
    (unless (and current
                 (<= (smgr-read-window-start window) block)
                 (< block (smgr-read-window-end window)))
      (setf (smgr-read-window-end window) 0
            (smgr-read-window-previous-block window) nil
            (smgr-read-window-stream window) stream
            (smgr-read-window-generation window) *smgr-page-generation*)
      (let ((remaining (- (smgr-read-window-block-limit window) block)))
        (when (or (= remaining 1)
                  (and (smgr-read-window-sequential-only-p window) (not sequential)))
          (let ((page (call-with-backend-io-wait :data-file-read
                                                 (lambda () (read-page stream block scratch)))))
            (when page (setf (smgr-read-window-previous-block window) block))
            (return-from smgr-read-window-page page)))
        (let* ((bytes (or (smgr-read-window-bytes window)
                          (setf (smgr-read-window-bytes window)
                                (make-array (* 8 +blcksz+) :element-type '(unsigned-byte 8)))))
               (size (min (length bytes) (* remaining +blcksz+)))
               (bytes-read (call-with-backend-io-wait :data-file-read
                                                      (lambda () (port-read-relation-span stream block bytes size)))))
          (setf (smgr-read-window-start window) block
                (smgr-read-window-end window) (+ block (floor bytes-read +blcksz+))))))
    (when (< block (smgr-read-window-end window))
      (setf (smgr-read-window-previous-block window) block)
      (let ((offset (* (- block (smgr-read-window-start window)) +blcksz+)))
        (replace scratch (smgr-read-window-bytes window)
                 :start2 offset :end2 (+ offset +blcksz+))))))

(defun smgr-read-page (stream block &optional scratch)
  (declare (ftype function call-with-backend-io-wait))
  (let ((window *smgr-read-window*))
    (if (and window (eq scratch (smgr-read-window-scratch window))
             (< block (smgr-read-window-block-limit window)))
        (smgr-read-window-page window stream block)
        (call-with-backend-io-wait :data-file-read (lambda () (read-page stream block scratch))))))

#+linux
(defstruct (smgr-visibility-probe
            (:constructor %make-smgr-visibility-probe (relfilenode pgdata path)))
  relfilenode pgdata path)

(defvar *smgr-visibility-probe* nil
  "Prepared native path for one relation's visibility fork during a bulk operation.")

(defvar *session-visibility-probe* nil
  "One native visibility pathname per frontend. :COLD starts empty and NIL disables reuse.")

#+linux
(defun smgr-visibility-probe-current-p (probe relfilenode)
  (and (smgr-visibility-probe-p probe) (null *physical-image-context*)
       (eql relfilenode (smgr-visibility-probe-relfilenode probe))
       (eq *pgdata* (smgr-visibility-probe-pgdata probe))))

(defun make-smgr-visibility-probe (relfilenode)
  "Reuse the path across statements while checking fork existence on every miss.
Descriptor-backed images always resolve paths within their live context."
  #+linux
  (when (and *pgdata* (not *physical-image-context*))
    (if (smgr-visibility-probe-current-p *session-visibility-probe* relfilenode)
        *session-visibility-probe*
        (let ((probe (%make-smgr-visibility-probe
                      relfilenode *pgdata* (sb-ext:native-namestring (relation-file-path relfilenode :visibility)))))
          (when *session-visibility-probe* (setf *session-visibility-probe* probe))
          probe)))
  #-linux
  (declare (ignore relfilenode))
  #-linux
  nil)

(defun smgr-visibility-fork-absent-p (relfilenode)
  "Use the prepared native path for ENOENT only. Other results need PROBE-FILE."
  (or #+linux
      (let ((probe *smgr-visibility-probe*))
        (when (smgr-visibility-probe-current-p probe relfilenode)
          (multiple-value-bind (present errno)
              (sb-unix:unix-access (smgr-visibility-probe-path probe) sb-posix:f-ok)
            (and (not present) (eql errno sb-posix:enoent)))))
      (not (probe-file (relation-file-path relfilenode :visibility)))))

(defun smgr-read-stream-locked (relfilenode fork)
  (or (gethash (list relfilenode fork) *relation-streams*)
      (unless (and (eq fork :visibility)
                   (smgr-visibility-fork-absent-p relfilenode))
        (smgr-open-locked relfilenode fork))))

(defun smgr-read-locked (stream relfilenode block &optional scratch)
  (declare (ftype function wal-check-read-page))
  (let ((page (when stream (smgr-read-page stream block scratch))))
    (multiple-value-prog1 (wal-check-read-page page relfilenode block)
      (when page
        (charge-statement-resource statement-resource-usage-relation-reads)))))

(defun smgr-read (relfilenode block &optional (fork :main))
  "Read the physical home page. WAL readers resolve deferred images separately."
  (sb-thread:with-mutex (*smgr-lock*)
    (smgr-read-locked (smgr-read-stream-locked relfilenode fork) relfilenode block)))

(defun smgr-clean-tag (node fork block)
  "Keep main-fork page identities in one fixnum when both fields fit.
WAL-PAGE-KEY-HASH alone cannot identify a page because it permits collisions.
Retain NODE above a reversible mix of BLOCK and NODE for bucket dispersion.
Other forks and wider identifiers use full keys, disjoint from integers."
  (declare (optimize (speed 3)))
  (if (and (eq fork :main)
           (typep node '(unsigned-byte 30)) (typep block '(unsigned-byte 32)))
      (logior (ash node 32) (logxor block (ldb (byte 32 0) (* node #x1e3779b9))))
      (list node fork block)))

(defvar *smgr-shared-reads* nil
  "Direct index into the clean cache. Only SMGR writers change a slot.
Published entries must remain immutable even after their removal, since
a reader can still be using the vector without a registered borrow.")

(declaim (inline smgr-shared-slot))

(defvar *smgr-clean-repeat-hits* #*
  "One bit per resident slot, reset at admission and accessed under *SMGR-LOCK*.")

(defun smgr-ready-to-publish-p (slot)
  "Require a second locked hit when the clean cache is full.
The first hit at capacity records the bit and returns NIL.
A published page cannot donate its vector to its replacement. Filter out
infrequent hits under eviction pressure while sharing hot pages promptly."
  (or (< (hash-table-count *smgr-clean-pages*) (length *smgr-clean-slots*))
      (= 1 (sbit *smgr-clean-repeat-hits* slot))
      (progn (setf (sbit *smgr-clean-repeat-hits* slot) 1) nil)))

(defun smgr-make-shared-directory ()
  "Round the resident page budget up to a power of two for masked lookup.
A smaller fixed directory aliases entire runs of heap and index blocks,
forcing repeat readers through the WAL and storage locks."
  (make-array (ash 1 (integer-length (1- (length *smgr-clean-slots*))))
              :initial-element nil))

(defun smgr-shared-slot (directory key)
  ;; SMGR-CLEAN-TAG already mixes the relation into the low block bits.
  (logand key (1- (length (the simple-vector directory)))))

(defun smgr-published-entry-p (entry)
  (and *smgr-shared-reads* (integerp (car entry))
       (eq entry (svref *smgr-shared-reads* (smgr-shared-slot *smgr-shared-reads* (car entry))))))

(defun smgr-publish-clean-hit (slot key)
  "Expose only validated repeat reads. Leave collisions to the locked path
so an entry stays marked immutable for its whole remaining cache lifetime."
  (when (and (integerp key) (smgr-ready-to-publish-p slot))
    (unless *smgr-shared-reads*
      (let ((directory (smgr-make-shared-directory)))
        (sb-thread:barrier (:write))
        (setf *smgr-shared-reads* directory)))
    (let ((index (smgr-shared-slot *smgr-shared-reads* key)))
      (unless (svref *smgr-shared-reads* index)
        (let ((entry (svref *smgr-clean-slots* slot)))
          (sb-thread:barrier (:write))
          (setf (svref *smgr-shared-reads* index) entry))))))

(defun smgr-take-clean-page-locked (relfilenode block fork incarnation)
  "Detach an unborrowed clean vector for an owned read. Holding the storage
lock across the borrow check and removal excludes both readers and eviction."
  (declare (ftype function smgr-ensure-clean-domain-locked smgr-remove-clean-page-locked
                  smgr-clean-hit-locked buf-page-borrowed-p))
  (when (plusp (hash-table-count *smgr-clean-pages*))
    (smgr-ensure-clean-domain-locked incarnation)
    (let* ((key (smgr-clean-tag relfilenode fork block))
           (slot (gethash key *smgr-clean-pages*)))
      (declare (dynamic-extent key))
      (when (and slot (not (smgr-published-entry-p (svref *smgr-clean-slots* slot)))
                 (not (buf-page-borrowed-p (cdr (aref *smgr-clean-slots* slot)))))
        (let ((page (smgr-clean-hit-locked slot relfilenode block)))
          (smgr-remove-clean-page-locked key slot)
          page)))))

(defun smgr-read-wal-visible (relfilenode block fork incarnation &optional scratch)
  "Read home storage after the WAL lookup, resolving any durable deferred overwrite first.
SCRATCH, if supplied, is private storage. An unborrowed clean vector can
replace it. A short read returns NIL and leaves SCRATCH unspecified."
  (declare (ftype function wal-check-read-page))
  (sb-thread:with-mutex (*smgr-lock*)
    (let ((deferred (smgr-deferred-read-page-locked
                     (smgr-deferred-relation-owner relfilenode fork) block incarnation scratch)))
      (if deferred
          (wal-check-read-page deferred relfilenode block)
          (or (smgr-take-clean-page-locked relfilenode block fork incarnation)
              (smgr-read-locked (smgr-read-stream-locked relfilenode fork) relfilenode block scratch))))))

(defun smgr-clear-clean-pages-locked (capacity)
  (let ((slots (make-array capacity :initial-element nil))
        (hits (make-array capacity :element-type 'bit :initial-element 0)))
    (sb-sys:without-interrupts
      (clrhash *smgr-clean-pages*)
      (setf *smgr-shared-reads* nil
            *smgr-clean-slots* slots
            *smgr-clean-repeat-hits* hits
            *smgr-clean-next-slot* 0))))

;; A live code reload may redefine page identity or validation. Drop
;; derived entries without closing streams or changing borrowed vectors.
(eval-when (:load-toplevel :execute)
  (sb-thread:with-mutex (*smgr-lock*)
    (sb-sys:without-interrupts
      (incf *smgr-page-generation*)
      (smgr-clear-clean-pages-locked 0))))

(defun smgr-remove-clean-page-locked (key &optional (slot (gethash key *smgr-clean-pages*)))
  (when slot
    (sb-sys:without-interrupts
      (when (smgr-published-entry-p (svref *smgr-clean-slots* slot))
        (setf (svref *smgr-shared-reads* (smgr-shared-slot *smgr-shared-reads* key)) nil))
      (remhash key *smgr-clean-pages*)
      (setf (aref *smgr-clean-slots* slot) nil))))

(defun smgr-clean-free-slot-locked (capacity)
  (loop for offset below capacity
        for slot = (mod (+ *smgr-clean-next-slot* offset) capacity)
        unless (aref *smgr-clean-slots* slot) return slot))

(defun smgr-clean-victim-locked (borrow-lock borrowed-pages)
  "Give a marked, published page one extra sweep. Only a locked hit
at capacity can set the bit again. Lock-free reads leave it alone.
Unlike a private victim, it cannot donate its vector to the next read.
Remember the first unpinned candidate so one lap suffices even when
every eligible entry gets a second chance."
  (let ((capacity (length *smgr-clean-slots*)))
    (if (< (hash-table-count *smgr-clean-pages*) capacity)
        (smgr-clean-free-slot-locked capacity)
        (sb-thread:with-mutex (borrow-lock)
          (loop with fallback = nil
                for offset below capacity
                for slot = (mod (+ *smgr-clean-next-slot* offset) capacity)
                for entry = (aref *smgr-clean-slots* slot)
                unless (gethash (cdr entry) borrowed-pages)
                  do (if (and (= 1 (sbit *smgr-clean-repeat-hits* slot))
                              (smgr-published-entry-p entry))
                         (progn (setf (sbit *smgr-clean-repeat-hits* slot) 0)
                                (unless fallback (setf fallback slot)))
                         (return slot))
                finally (return fallback))))))

(defvar *smgr-clean-read-spare* nil
  "Private buffer retained after a short clean read, protected by *SMGR-LOCK*.")

(defun smgr-ensure-clean-domain-locked (incarnation)
  (unless (and (= *smgr-clean-limit-pages* (length *smgr-clean-slots*))
               (eq incarnation *smgr-clean-incarnation*)
               (equal *pgdata* *smgr-clean-pgdata*)
               (eq *relation-streams* *smgr-clean-streams*))
    (sb-sys:without-interrupts
      (incf *smgr-page-generation*)
      (smgr-clear-clean-pages-locked *smgr-clean-limit-pages*)
      (setf *smgr-clean-incarnation* incarnation
            *smgr-clean-pgdata* *pgdata*
            *smgr-clean-streams* *relation-streams*))))

(defun smgr-store-clean-page-locked (key slot page)
  (let ((entry (cons key page)))
    (sb-sys:without-interrupts
      (setf (gethash key *smgr-clean-pages*) slot
            (aref *smgr-clean-slots* slot) entry
            (sbit *smgr-clean-repeat-hits* slot) 0
            *smgr-clean-next-slot* (mod (1+ slot) *smgr-clean-limit-pages*)))))

(defun smgr-bulk-page-limit ()
  "Limit bulk admission to 4 MiB or the clean cache capacity, whichever is smaller.
Use this bound for a single scan or publication."
  (min *smgr-clean-limit-pages* 512))

(defun smgr-written-page-limit ()
  "Allow B-tree leaf writes to fill up to 32 MiB of the clean cache across commits.
The scan threshold still bounds each publication. Admission never evicts demand pages."
  (min *smgr-clean-limit-pages* 4096))

(defun smgr-clean-room-p (pages incarnation)
  "Check the publication size and the remaining room for written pages.
SMGR-ADMIT-WRITTEN-CLEAN-PAGE rechecks occupancy during each transfer
because demand reads can fill slots after this check."
  (let ((limit (smgr-written-page-limit)))
    (when (<= pages (smgr-bulk-page-limit))
      (sb-thread:with-mutex (*smgr-lock*)
        (smgr-ensure-clean-domain-locked incarnation)
        (<= (+ pages (hash-table-count *smgr-clean-pages*)) limit)))))

(defun smgr-admit-written-clean-page (page-key page image start incarnation)
  "Fill an exclusively owned PAGE from its persisted image and admit it without eviction."
  (sb-thread:with-mutex (*smgr-lock*)
    (smgr-ensure-clean-domain-locked incarnation)
    ;; Append-heavy heaps would crowd out leaves reused across transactions.
    ;; The flags byte is only an admission hint, never a layout check.
    (let ((key (smgr-clean-tag (first page-key) (second page-key) (third page-key))))
      (when (and (< (hash-table-count *smgr-clean-pages*)
                    (if (= (aref image (+ start +pd-flags-off+)) +btree-page-leaf+)
                        (smgr-written-page-limit)
                        (smgr-bulk-page-limit)))
                 (not (gethash key *smgr-clean-pages*)))
        (let ((slot (smgr-clean-free-slot-locked *smgr-clean-limit-pages*)))
          (replace page image :start2 start :end2 (+ start +blcksz+))
          (smgr-store-clean-page-locked key slot page)
          t)))))

(defun smgr-clean-hit-locked (slot relfilenode block)
  "Check and account for a clean page while the slot is protected from eviction."
  (declare (ftype function wal-check-read-page))
  (let ((page (wal-check-read-page (cdr (aref *smgr-clean-slots* slot))
                                   relfilenode block)))
    (charge-statement-resource statement-resource-usage-clean-cache-hits)
    page))

(defun smgr-cached-index-meta-locked (key incarnation decode)
  "Decode block zero only within the clean cache lock. A resident nonzero
root proves the file has at least two blocks without a separate size query.
As with other clean cache lookups, this assumes file shortening goes through
SMGR so the affected cached pages are invalidated. The third value is the
root slot, usable only under this lock after checking WAL visibility."
  (smgr-ensure-clean-domain-locked incarnation)
  (let* ((node (first key))
         (slot (gethash (smgr-clean-tag node (second key) (third key)) *smgr-clean-pages*)))
    (when (and slot (not (smgr-deferred-relation-owner node :main)))
      (multiple-value-bind (level root) (funcall decode (cdr (aref *smgr-clean-slots* slot)))
        (when (and root (plusp root))
          (let ((root-key (smgr-clean-tag node :main root)))
            (declare (dynamic-extent root-key))
            (let ((root-slot (gethash root-key *smgr-clean-pages*)))
              (when root-slot
                (smgr-clean-hit-locked slot node 0)
                (values level root root-slot)))))))))

(defun smgr-read-clean-page-locked (relfilenode block fork incarnation
                                    verify borrow-lock borrowed-pages &optional scratch publish)
  "Return a validated page and whether it is cached. Caller holds *SMGR-LOCK*.
On a miss, a supplied SCRATCH page belongs to the caller and is never cached.
The third value is the page key only when the validated read used SCRATCH."
  (declare (ftype function wal-check-read-page))
  (smgr-ensure-clean-domain-locked incarnation)
  (flet ((page-key () (list relfilenode fork block)))
    (declare (inline page-key))
    (multiple-value-bind (deferred image)
        (smgr-deferred-read-page-locked (smgr-deferred-relation-owner relfilenode fork)
                                        block incarnation scratch)
      (when deferred
        (return-from smgr-read-clean-page-locked
          ;; As for a clean cache hit, the immutable record already passed its
          ;; location checksum, record CRC and page layout checks before admission.
          (let ((page (if (consp image)
                          (wal-check-read-page deferred relfilenode block)
                          (funcall verify deferred relfilenode block fork))))
            (values page nil (and (eq page scratch) page (page-key)))))))
    ;; Scratch handles still need a full page key for WAL lookup.
    (let* ((key (smgr-clean-tag relfilenode fork block))
           (slot (gethash key *smgr-clean-pages*)))
      (when slot
        (return-from smgr-read-clean-page-locked
          (let ((page (smgr-clean-hit-locked slot relfilenode block)))
            (when publish (smgr-publish-clean-hit slot key))
            (values page t))))
      (let* ((stream (smgr-read-stream-locked relfilenode fork))
             (victim (when (and stream (not scratch))
                       (smgr-clean-victim-locked borrow-lock borrowed-pages)))
             (old (when victim (aref *smgr-clean-slots* victim)))
             (spare (when (and stream (not scratch) (not old))
                      (or *smgr-clean-read-spare*
                          (setf *smgr-clean-read-spare* (make-page)))))
             (buffer (or scratch (and old (not (smgr-published-entry-p old)) (cdr old)) spare)))
        ;; Only unpublished victims without borrows can supply a buffer.
        ;; A shared reader may still hold a published vector after removal.
        (when old
          (smgr-remove-clean-page-locked (car old) victim))
        (let ((page (funcall verify (smgr-read-locked stream relfilenode block buffer)
                             relfilenode block fork)))
          (when (and page spare)
            ;; The validated page can escape through the cache or to the caller.
            (setf *smgr-clean-read-spare* nil))
          (when (and page victim)
            (smgr-store-clean-page-locked key victim page)
            (return-from smgr-read-clean-page-locked (values page t)))
          (values page nil (and (eq page scratch) page (page-key))))))))

(defun smgr-invalidate-clean-relation-locked (relfilenode &optional fork)
  (maphash (lambda (key slot)
             (multiple-value-bind (node kind)
                 (if (integerp key)
                     (values (ash key -32) :main)
                     (values (first key) (second key)))
               (when (and (eql relfilenode node) (or (null fork) (eq fork kind)))
                 (smgr-remove-clean-page-locked key slot))))
           *smgr-clean-pages*))

(declaim (ftype function wal-check-persisted-page))

(declaim (ftype function wal-page-gap-zero-p))

(defun smgr-begin-deferred-pages (relfilenode incarnation)
  "Reserve one bounded owner for existing heap blocks while its relation lock is held."
  #+linux
  (sb-thread:with-mutex (*smgr-lock*)
    (unless *smgr-deferred-page-owner*
      (let ((stream (smgr-open-locked relfilenode :main)))
        (when stream
          (setf *smgr-deferred-page-owner*
                (make-smgr-deferred-page-owner
                 :node relfilenode :streams *relation-streams* :pgdata *pgdata*
                 :incarnation incarnation :stream stream :blocks (relation-nblocks stream)))))))
  #-linux
  (declare (ignore relfilenode incarnation))
  #-linux nil)

(defun smgr-deferred-prefix-header-p (page start)
  "Check the header requirements for a deferred prefix in a bounded page image."
  (and (<= +size-of-page-header+ (page-u16 page (+ start +pd-lower-off+)) 128)
       (= (page-u16 page (+ start +pd-upper-off+)) +blcksz+)
       (= (page-u16 page (+ start +pd-special-off+)) +blcksz+)))

(defun smgr-deferred-prefix-size (page)
  "Recognize a heap page with reserved dead slots and an exact zero tail."
  (when (and (typep page '(simple-array (unsigned-byte 8) (*)))
             (= (length page) +blcksz+)
             (smgr-deferred-prefix-header-p page 0))
    (let ((lower (page-lower page))
          (dead-p nil))
      (do-page-items (page offnum offset flags length)
        (case flags
          (#.+lp-dead+ (setf dead-p t))
          (#.+lp-unused+)
          (otherwise (return-from smgr-deferred-prefix-size nil))))
      (when (and dead-p (wal-page-gap-zero-p page lower +blcksz+))
        lower))))

(defun smgr-pruned-gap-span-p (event span node blocks)
  "Only retain mixed heap pages that still have dead slots awaiting index cleanup."
  (destructuring-bind (relation block fork start &optional lower gap compressed-end) span
    (and (= node relation) (eq fork :main) (< block blocks) gap (not compressed-end)
         (< (+ lower gap) +blcksz+)
         (= (page-u16 event (+ start +pd-pagesize-version-off+)) (logior +blcksz+ +pg-page-layout-version+))
         (loop for index from (+ start +size-of-page-header+) below (+ start lower)
               by +size-of-item-id+
                 thereis (= +lp-dead+ (nth-value 1 (decode-page-line-pointer (page-u32 event index))))))))

(defun smgr-defer-resident-record (event spans)
  "Transfer immutable, validated WAL images into the existing deferred owner.
Charge the entire backing vector until the scan ends, even after individual retirements."
  (let* ((owner *smgr-deferred-write-owner*)
         (node (smgr-deferred-page-owner-node owner))
         (blocks (smgr-deferred-page-owner-blocks owner))
         (images (smgr-deferred-page-owner-images owner)))
    (when (and spans (<= (+ (smgr-deferred-page-owner-record-budget-used owner) (length event))
                         +smgr-deferred-record-budget+)
               (loop for span in spans always (smgr-pruned-gap-span-p event span node blocks)))
      (sb-thread:with-mutex (*smgr-lock*)
        (when (and (eq owner (smgr-deferred-relation-owner node :main))
                   (<= (+ (hash-table-count images) (length spans)) +smgr-deferred-image-count+)
                   (notany (lambda (span) (gethash (second span) images)) spans))
          (sb-sys:without-interrupts
            (incf (smgr-deferred-page-owner-record-budget-used owner) (length event))
            (incf *smgr-page-generation*)
            (dolist (span spans)
              (let ((block (second span)))
                (when (plusp (hash-table-count *smgr-clean-pages*))
                  (smgr-remove-clean-page-locked (smgr-clean-tag node :main block)))
                (setf (gethash block images) (cons event span)))))
          t)))))

(defun smgr-retire-deferred-page (owner block)
  (when owner
    (let* ((images (smgr-deferred-page-owner-images owner))
           (image (gethash block images)))
      (when image
        (sb-sys:without-interrupts
          (remhash block images)
          (unless (consp image) (decf (smgr-deferred-page-owner-prefix-bytes owner) (length image))))))))

(defun smgr-try-defer-page-write-locked (owner stream block page)
  "Replace the clean image with a bounded prefix from an already-durable maintenance record."
  (when (and owner (eq owner *smgr-deferred-write-owner*)
             (eq stream (smgr-deferred-page-owner-stream owner))
             (< block (smgr-deferred-page-owner-blocks owner)))
    (let* ((images (smgr-deferred-page-owner-images owner))
           (previous (gethash block images))
           (size (smgr-deferred-prefix-size page)))
      (when (and size (not (consp previous)) (or previous (< (hash-table-count images) +smgr-deferred-page-count+)))
        (let ((bytes (+ (- (smgr-deferred-page-owner-prefix-bytes owner) (length previous)) size))
              (node (smgr-deferred-page-owner-node owner)))
          (when (<= bytes +smgr-deferred-page-bytes+)
            (wal-check-persisted-page stream node block page :main 0 +blcksz+
                                      (smgr-deferred-page-owner-blocks owner))
            (let ((prefix (subseq page 0 size)))
              (sb-sys:without-interrupts
                (smgr-remove-clean-page-locked (smgr-clean-tag node :main block))
                (incf *smgr-page-generation*)
                (setf (gethash block images) prefix
                      (smgr-deferred-page-owner-prefix-bytes owner) bytes)))
            t))))))

(defun smgr-write-page-locked (stream relfilenode block page fork)
  (declare (ftype function call-with-backend-io-wait))
  (let ((owner (smgr-deferred-relation-owner relfilenode fork)))
    (when (smgr-try-defer-page-write-locked owner stream block page)
      (return-from smgr-write-page-locked (values)))
    (wal-check-persisted-page stream relfilenode block page fork)
    ;; Invalidate before writing: even a failed partial write must not leave a
    ;; stale page available for a subsequent cache lookup.
    (when (plusp (hash-table-count *smgr-clean-pages*))
      (smgr-remove-clean-page-locked (smgr-clean-tag relfilenode fork block)))
    (incf *smgr-page-generation*)
    (multiple-value-prog1
        (call-with-backend-io-wait :data-file-write (lambda () (write-page stream block page)))
      (smgr-retire-deferred-page owner block)
      (charge-statement-resource statement-resource-usage-relation-writes))))

(defun smgr-write (relfilenode block page &optional (fork :main))
  (sb-thread:with-mutex (*smgr-lock*)
    (smgr-write-page-locked (smgr-write-open-locked relfilenode fork) relfilenode block page fork))
  (values))

(defun smgr-write-page-run (relfilenode first-block fork bytes count &optional offsets)
  "Persist a contiguous run after checking each page at its final address.
OFFSETS selects page images from a shared source vector for positional writes."
  (declare (ftype function call-with-backend-io-wait)
           (special *wal-control-metadata*))
  (let ((end (* count +blcksz+)))
    (assert (and (typep count '(integer 1 *))
                 (if offsets
                     (and *port-positional-relation-io-p*
                          (typep first-block '(unsigned-byte 32))
                          (<= count +port-relation-write-vector-limit+)
                          (= count (length offsets))
                          (typep bytes '(simple-array (unsigned-byte 8) (*))))
                     (<= end (length bytes)))))
    (dolist (offset offsets)
      (assert (and (typep offset '(integer 0 *))
                   (<= (+ offset +blcksz+) (length bytes)))))
    (sb-thread:with-mutex (*smgr-lock*)
      (let ((stream (smgr-write-open-locked relfilenode fork)))
        (when (getf *wal-control-metadata* :page-checksum-version)
          (let ((nblocks (relation-nblocks stream)))
            (loop for index below count
                  for tail = offsets then (rest tail)
                  for offset = (if tail (first tail) (* index +blcksz+))
                  for block = (+ first-block index)
                  do (wal-check-persisted-page stream relfilenode block bytes fork offset (+ offset +blcksz+)
                                               (+ nblocks index)))))
        (when (plusp (hash-table-count *smgr-clean-pages*))
          (dotimes (index count)
            (smgr-remove-clean-page-locked (smgr-clean-tag relfilenode fork (+ first-block index)))))
        (incf *smgr-page-generation*)
        (call-with-backend-io-wait
         :data-file-write
         (lambda ()
           (if offsets
               (port-write-relation-vector stream first-block bytes offsets)
               (port-write-relation-span stream first-block bytes end))))
        (let ((owner (smgr-deferred-relation-owner relfilenode fork)))
          (when owner
            (dotimes (index count)
              (smgr-retire-deferred-page owner (+ first-block index)))))
        (charge-statement-resource statement-resource-usage-relation-writes count))))
  (values))

(defun smgr-extend (relfilenode page &optional (fork :main))
  "Append PAGE and return its block number."
  (sb-thread:with-mutex (*smgr-lock*)
    (let* ((stream (smgr-write-open-locked relfilenode fork))
           (block (relation-nblocks stream)))
      (smgr-write-page-locked stream relfilenode block page fork)
      block)))

(defun smgr-materialize-deferred-pages-locked (owner)
  "Write pending home images, retaining each image until its write succeeds."
  (when (and owner (plusp (hash-table-count (smgr-deferred-page-owner-images owner))))
    (let ((page (make-page))
          (node (smgr-deferred-page-owner-node owner))
          (stream (smgr-deferred-page-owner-stream owner))
          (*smgr-deferred-write-owner* nil))
      ;; A successful write retires only the current MAPHASH entry.
      (maphash (lambda (block image)
                 (smgr-restore-deferred-page image page)
                 (smgr-write-page-locked stream node block page :main))
               (smgr-deferred-page-owner-images owner)))))

(defun smgr-detach-deferred-pages-locked (owner)
  (when owner
    (smgr-materialize-deferred-pages-locked owner)
    (setf *smgr-deferred-page-owner* nil)))

(defun smgr-finish-deferred-pages (owner)
  "Materialize and detach the current reservation, or leave a replacement owner alone."
  (sb-thread:with-mutex (*smgr-lock*)
    (when (eq owner *smgr-deferred-page-owner*)
      (assert (eq owner (smgr-current-deferred-owner)))
      (smgr-detach-deferred-pages-locked owner))))

(defun smgr-settle-deferred-pages ()
  "Detach the reservation before changing the current storage incarnation."
  (sb-thread:with-mutex (*smgr-lock*)
    (smgr-detach-deferred-pages-locked (smgr-current-deferred-owner))))

(defun smgr-reset-fork (relfilenode fork)
  "Reset one fork without reading or rewriting its old pages.
The caller must make the reset WAL durable before calling this for WAL-backed
storage, and is responsible for the eventual fsync. Reopen the cached stream
under the smgr lock so buffered state cannot survive the truncation."
  (sb-thread:with-mutex (*smgr-lock*)
    (smgr-detach-deferred-pages-locked (smgr-deferred-relation-owner relfilenode fork))
    (let* ((key (list relfilenode fork))
           (stream (smgr-write-open-locked relfilenode fork)))
      (incf *smgr-page-generation*)
      (smgr-invalidate-clean-relation-locked relfilenode fork)
      (finish-output stream)
      (sb-posix:ftruncate (sb-sys:fd-stream-fd stream) 0)
      ;; Reopen after truncation to discard both buffered input and output state.
      (close stream)
      (remhash key *relation-streams*)
      (smgr-open-locked relfilenode fork)))
  (when (and (eq fork :main) (fboundp 'heap-fsm-forget))
    (funcall 'heap-fsm-forget relfilenode))
  (values))

(defun smgr-fsync (relfilenode &optional (fork :main))
  (sb-thread:with-mutex (*smgr-lock*)
    (smgr-materialize-deferred-pages-locked (smgr-deferred-relation-owner relfilenode fork))
    (let ((stream (gethash (list relfilenode fork) *relation-streams*)))
      (when stream
        (fsync-stream stream)))))

(defun smgr-fsync-all ()
  (sb-thread:with-mutex (*smgr-lock*)
    (smgr-materialize-deferred-pages-locked (smgr-current-deferred-owner))
    (maphash (lambda (key stream)
               (declare (ignore key))
               (fsync-stream stream))
             *relation-streams*))
  (values))

(defun smgr-forget (relfilenode &key delete)
  "Close every cached fork for RELFILENODE, optionally deleting each file."
  (sb-thread:with-mutex (*smgr-lock*)
    (smgr-detach-deferred-pages-locked (smgr-deferred-relation-owner relfilenode :main))
    (incf *smgr-page-generation*)
    (smgr-invalidate-clean-relation-locked relfilenode)
    (let ((keys '()))
      (maphash (lambda (key stream)
                 (declare (ignore stream))
                 (when (eql (first key) relfilenode)
                   (push key keys)))
               *relation-streams*)
      (dolist (key keys)
        (let ((stream (gethash key *relation-streams*)))
          (when stream (ignore-errors (close stream)))
          (remhash key *relation-streams*))))
    (when delete
      (dolist (path (list (relation-file-path relfilenode :main)
                          (relation-file-path relfilenode :visibility)))
        (when (probe-file path)
          (delete-file path))))
    (values))
  ;; Heap FSM state is volatile and owned by heapam, which loads after smgr.
  ;; Discard it after releasing *SMGR-LOCK* to preserve lock ordering.
  (when (fboundp 'heap-fsm-forget)
    (funcall (symbol-function 'heap-fsm-forget) relfilenode))
  (when (and delete (fboundp 'btree-forget))
    (funcall (symbol-function 'btree-forget) relfilenode))
  (values))

(defvar *wal-poisoned*)

(defun smgr-close-all ()
  ;; Finish the close traversal and clear the cache before delivering queued
  ;; interrupts.  Individual close errors remain ignored during the traversal.
  (sb-thread:with-mutex (*smgr-lock*)
    (sb-sys:without-interrupts
      (let ((owner (smgr-current-deferred-owner)))
        (when owner
          (if (and (boundp '*wal-poisoned*) *wal-poisoned*)
              ;; The durable successor may have written partially. Startup
              ;; will replay it after fail-stop, so do not restore the older page.
              (setf *smgr-deferred-page-owner* nil)
              (smgr-detach-deferred-pages-locked owner))))
      (incf *smgr-page-generation*)
      (smgr-clear-clean-pages-locked 0)
      (setf *smgr-clean-incarnation* nil
            *smgr-clean-pgdata* nil
            *smgr-clean-streams* nil)
      (maphash (lambda (k v)
                 (declare (ignore k))
                 (ignore-errors (close v)))
               *relation-streams*)
      (clrhash *relation-streams*))))
