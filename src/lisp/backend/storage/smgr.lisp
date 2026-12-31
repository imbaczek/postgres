;;;; smgr.lisp -- relation file storage: one file per relfilenode.

(in-package #:pg)

(defvar *smgr-page-generation* 0
  "Generation for clean scratch reads, guarded by *SMGR-LOCK*.")

;; The original single-lock cache contract is below. The fork mutex now
;; serializes physical I/O. Only lookup, eviction and admission still use
;; *SMGR-LOCK*. See SMGR-READ-CLEAN-HOME for the private transfer between them.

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

(defun smgr-mark-fork-changed (file &optional first (count 1))
  "Advance both witnesses under the registry before a physical edit.
A scratch handle can outlive a closed file, so it uses the store-wide
generation. A pending read checks the identity and version of its fork."
  (when *pinned-page-locks*
    (destructuring-bind (node fork) (smgr-fork-key file)
      (invalidate-page-locks-locked node fork first count)))
  (incf *smgr-page-generation*)
  (incf (smgr-fork-version file)))

(defun smgr-open-fork (file &optional create)
  "Return the stream under its fork mutex. Defer interrupts until the
newly opened descriptor has an owner, including on first use after reset."
  (or (smgr-fork-stream file)
      (destructuring-bind (node kind) (smgr-fork-key file)
        (sb-sys:without-interrupts
          (setf (smgr-fork-stream file)
                (open-relation-file (relation-file-path node kind) :create create))))))

(defun smgr-open-write-fork (file)
  ;; Redo may need to restore a fork first created (or subsequently dropped)
  ;; in the replay range. A main fork referenced at primary startup already
  ;; had to exist before that catalog was published.
  (destructuring-bind (node kind) (smgr-fork-key file)
    (smgr-open-fork file
                    (or (eq kind :visibility)
                        (and *smgr-redo-p*
                             (not (and *smgr-redo-existing-main-forks*
                                       (gethash node *smgr-redo-existing-main-forks*))))))))

(defun smgr-create (relfilenode &key redo)
  "Durably create an empty main fork before publishing its catalog identity.
REDO permits an existing file and never truncates it, matching smgrcreate redo."
  (let ((path (relation-file-path relfilenode)))
    (with-smgr-fork (file relfilenode :main)
      (when (and (not redo) (probe-file path))
        (error "relation storage already exists: ~a" path))
      (with-smgr-lock (smgr-mark-fork-changed file))
      (fsync-stream (smgr-open-fork file t)))
    (fsync-directory (merge-pathnames "base/" *pgdata*)))
  (values))

(defstruct (smgr-read-window
            (:constructor make-smgr-read-window (scratch block-limit &optional sequential-only-p)))
  scratch
  block-limit
  sequential-only-p
  bytes
  file
  generation
  previous-block
  (start 0)
  (end 0))

(defvar *smgr-read-window* nil
  "Optional scan-owned window for the matching scratch page.")

(defvar *smgr-claim-window* nil
  "Read-ahead offered by a TID-only scan to an owned read. Other
scan windows permit only transfers to their matching scratch page.")

(defun smgr-window-covers-p (window block)
  (and (<= (smgr-read-window-start window) block)
       (< block (smgr-read-window-end window))))

(defun smgr-main-window-hit-locked (window node block)
  "A scan can reuse private read-ahead without repinning a stream. The
registry checks the current file identity and every physical mutation
advances the generation before writing."
  (when window
    (let ((file (smgr-read-window-file window)))
      (when (and file (eql *smgr-page-generation* (smgr-read-window-generation window))
                 (smgr-window-covers-p window block))
        (let ((key (smgr-fork-key file)))
          (and (eql node (first key)) (eq :main (second key))
               (smgr-fork-registered-p file)))))))

(defun smgr-copy-window-page (window block &optional destination)
  "Copy a checked page into scan scratch. A writer supplying a private
destination must not change the scan's scratch or sequential position."
  (unless destination (setf (smgr-read-window-previous-block window) block))
  (let ((offset (* (- block (smgr-read-window-start window)) +blcksz+)))
    (replace (or destination (smgr-read-window-scratch window)) (smgr-read-window-bytes window)
             :start2 offset :end2 (+ offset +blcksz+))))

(defun smgr-read-window-page (window file block)
  "Copy a whole physical page from WINDOW under the fork mutex.
The caller still resolves private and WAL-visible pages and validates the copy.
Sequential-only windows wait for adjacent clean reads before allocating read-ahead space."
  (let* ((stream (smgr-fork-stream file))
         (generation (with-smgr-lock *smgr-page-generation*))
         (scratch (smgr-read-window-scratch window))
         (current (and (eq file (smgr-read-window-file window))
                       (eql generation (smgr-read-window-generation window))))
         (sequential (and current (eql (1- block) (smgr-read-window-previous-block window)))))
    (unless (and current (smgr-window-covers-p window block))
      (setf (smgr-read-window-end window) 0
            (smgr-read-window-previous-block window) nil
            (smgr-read-window-file window) file
            (smgr-read-window-generation window) generation)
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
      (smgr-copy-window-page window block))))

(defun smgr-read-page (file block &optional scratch)
  (let ((window *smgr-read-window*))
    (if (and window (eq scratch (smgr-read-window-scratch window))
             (< block (smgr-read-window-block-limit window)))
        (smgr-read-window-page window file block)
        (call-with-backend-io-wait :data-file-read (lambda () (read-page (smgr-fork-stream file) block scratch))))))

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

(defun smgr-open-read-fork (file)
  (or (smgr-fork-stream file)
      (destructuring-bind (node kind) (smgr-fork-key file)
        (unless (and (eq kind :visibility) (smgr-visibility-fork-absent-p node))
          (smgr-open-fork file)))))

(defun smgr-nblocks (relfilenode &optional (fork :main))
  (with-smgr-fork (file relfilenode fork)
    (let ((stream (smgr-open-read-fork file)))
      (if stream (relation-nblocks stream) 0))))

(defun smgr-count-read (page)
  "Count complete pages delivered from storage, including a buffered span."
  (when page
    (note-storage-event :reads)
    (charge-statement-resource statement-resource-usage-relation-reads))
  page)

(defun smgr-read-home-page (file block &optional scratch)
  "Read bytes under the fork mutex. A speculative reader must check the
source is still current before reporting any page validation error."
  (when (smgr-open-read-fork file)
    (smgr-count-read (smgr-read-page file block scratch))))

(defun wal-check-read-page (page relfilenode block)
  "Reject an unstamped page read from disk when durable checksum mode is enabled.
Return PAGE for the remaining read checks."
  (when (and page (getf *wal-control-metadata* :page-checksum-version)
             (zerop (page-u64 page +pd-lsn-off+)))
    (ereport "XX001" "unstamped page in qualified relation ~a block ~a"
             relfilenode block))
  page)

(defun wal-check-persisted-page
    (stream relfilenode block page fork &optional (start 0) (end (length page)) nblocks)
  "In checksum mode, require a complete stamped page with a valid location checksum.
Permit overwrite or append without leaving a storage gap."
  (when (getf *wal-control-metadata* :page-checksum-version)
    (unless (and (typep block '(unsigned-byte 32))
                 (<= block (or nblocks (relation-nblocks stream)))
                 (= (- end start) +blcksz+)
                 (plusp (page-u64 page (+ start +pd-lsn-off+)))
                 (wal-verify-page page relfilenode block fork start end))
      (error "qualified relation write requires a complete, stamped page without a storage gap"))))

(defun smgr-read (relfilenode block &optional (fork :main))
  "Read the physical home page. WAL readers resolve deferred images separately."
  (with-smgr-fork (file relfilenode fork)
    (wal-check-read-page (smgr-read-home-page file block) relfilenode block)))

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
                  smgr-clean-hit-locked))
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
  ;; A TID-only scan may have just read this page. Its private slab is
  ;; current at the same registry check as a clean scan hit. A deferred
  ;; overwrite could be newer than that slab even on a WAL cache miss.
  (when (and *smgr-claim-window* (eq fork :main)
             (with-smgr-lock
               (and (not (smgr-deferred-relation-owner relfilenode fork))
                    (smgr-clean-domain-matches-p incarnation)
                    (smgr-main-window-hit-locked *smgr-claim-window* relfilenode block))))
    (let ((page (smgr-copy-window-page *smgr-claim-window* block (or scratch (make-page)))))
      (return-from smgr-read-wal-visible (wal-check-read-page (smgr-count-read page) relfilenode block))))
  (with-smgr-fork (file relfilenode fork)
    (or (with-smgr-lock
          (let ((deferred (smgr-deferred-read-page-locked
                           (smgr-deferred-relation-owner relfilenode fork) block incarnation scratch)))
            (if deferred
                (wal-check-read-page deferred relfilenode block)
                (smgr-take-clean-page-locked relfilenode block fork incarnation))))
        (wal-check-read-page (smgr-read-home-page file block scratch) relfilenode block))))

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

(defun smgr-clean-domain-matches-p (incarnation)
  (and (= *smgr-clean-limit-pages* (length *smgr-clean-slots*))
       (eq incarnation *smgr-clean-incarnation*)
       (equal *pgdata* *smgr-clean-pgdata*)
       (eq *relation-streams* *smgr-clean-streams*)))

(defun smgr-ensure-clean-domain-locked (incarnation)
  (unless (smgr-clean-domain-matches-p incarnation)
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
      (with-smgr-lock
        (smgr-ensure-clean-domain-locked incarnation)
        (<= (+ pages (hash-table-count *smgr-clean-pages*)) limit)))))

(defun smgr-admit-written-clean-page (page-key page image start incarnation file version)
  "Fill an exclusively owned PAGE from its persisted image and admit it without eviction."
  (with-smgr-lock
    (unless (smgr-fork-current-under-lock-p file version)
      (return-from smgr-admit-written-clean-page nil))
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
  (let ((page (wal-check-read-page (cdr (aref *smgr-clean-slots* slot))
                                   relfilenode block)))
    (note-storage-event :clean-hits)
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

(defun smgr-lookup-clean-page-locked (node block fork incarnation verify scratch publish)
  "Check deferred images before the cache. A true second value requires
a borrow or an owned copy before releasing the registry."
  (smgr-ensure-clean-domain-locked incarnation)
  (multiple-value-bind (page image)
      (smgr-deferred-read-page-locked (smgr-deferred-relation-owner node fork)
                                      block incarnation scratch)
    (when page
      ;; An immutable record passed its checksum and layout checks on admission.
      (return-from smgr-lookup-clean-page-locked
        (if (consp image)
            (wal-check-read-page page node block)
            (funcall verify page node block fork)))))
  (let* ((key (smgr-clean-tag node fork block))
         (slot (gethash key *smgr-clean-pages*)))
    (when slot
      (let ((page (smgr-clean-hit-locked slot node block)))
        (when publish (smgr-publish-clean-hit slot key))
        (values page t)))))

(defun smgr-take-read-buffer (incarnation borrow-lock borrowed-pages)
  "Detach an unborrowed victim or the short-read spare before doing I/O.
A published vector may still have lock-free readers after eviction."
  (with-smgr-lock
    ;; A speculative reader can still have the previous incarnation.
    (unless (smgr-clean-domain-matches-p incarnation) (return-from smgr-take-read-buffer nil))
    (let* ((full (= (hash-table-count *smgr-clean-pages*) *smgr-clean-limit-pages*))
           (slot (when full (smgr-clean-victim-locked borrow-lock borrowed-pages)))
           (old (when slot (aref *smgr-clean-slots* slot)))
           (reuse (and old (not (smgr-published-entry-p old)) (cdr old))))
      (when old (smgr-remove-clean-page-locked (car old) slot))
      (or reuse (shiftf *smgr-clean-read-spare* nil)))))

(defun smgr-read-clean-home (file block incarnation borrow-lock borrowed-pages scratch)
  "Read private bytes under the fork mutex. Do not evict anything for an
absent visibility fork. Only an unexposed short read can donate its buffer."
  (when (smgr-open-read-fork file)
    (let* ((buffer (or scratch (smgr-take-read-buffer incarnation borrow-lock borrowed-pages)
                       (make-page)))
           (page (smgr-read-home-page file block buffer)))
      (unless (or page scratch)
        (with-smgr-lock (setf *smgr-clean-read-spare* buffer)))
      page)))

(defun smgr-admit-clean-read-locked (node block fork page borrow-lock borrowed-pages)
  "Claim a slot only after validation. A concurrent read can fill a free
slot or install the same key while the registry is released for I/O."
  (let ((key (smgr-clean-tag node fork block)))
    (unless (gethash key *smgr-clean-pages*)
      (let ((slot (smgr-clean-victim-locked borrow-lock borrowed-pages)))
        (when slot
          (let ((old (aref *smgr-clean-slots* slot)))
            (when old (smgr-remove-clean-page-locked (car old) slot)))
          (smgr-store-clean-page-locked key slot page)
          t)))))

(defun smgr-invalidate-clean-relation-locked (relfilenode &optional fork)
  (maphash (lambda (key slot)
             (multiple-value-bind (node kind)
                 (if (integerp key)
                     (values (ash key -32) :main)
                     (values (first key) (second key)))
               (when (and (eql relfilenode node) (or (null fork) (eq fork kind)))
                 (smgr-remove-clean-page-locked key slot))))
           *smgr-clean-pages*))

(defun smgr-begin-deferred-pages (relfilenode incarnation)
  "Reserve one bounded owner for existing heap blocks while its relation lock is held."
  #+linux
  (with-smgr-fork (file relfilenode :main)
    (let* ((stream (smgr-open-fork file))
           (blocks (relation-nblocks stream)))
      (with-smgr-lock
        (unless *smgr-deferred-page-owner*
          (setf *smgr-deferred-page-owner*
                (make-smgr-deferred-page-owner
                 :node relfilenode :streams *relation-streams* :pgdata *pgdata*
                 :incarnation incarnation :stream stream :blocks blocks))))))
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
      (with-smgr-fork (file node :main)
        (with-smgr-lock
          (when (and (eq owner (smgr-deferred-relation-owner node :main))
                     (<= (+ (hash-table-count images) (length spans)) +smgr-deferred-image-count+)
                     (notany (lambda (span) (gethash (second span) images)) spans))
            (sb-sys:without-interrupts
              (incf (smgr-deferred-page-owner-record-budget-used owner) (length event))
              (dolist (span spans)
                (let ((block (second span)))
                  (smgr-mark-fork-changed file block)
                  (when (plusp (hash-table-count *smgr-clean-pages*))
                    (smgr-remove-clean-page-locked (smgr-clean-tag node :main block)))
                  (setf (gethash block images) (cons event span)))))
            t))))))

(defun smgr-retire-deferred-page (owner block)
  (when owner
    (let* ((images (smgr-deferred-page-owner-images owner))
           (image (gethash block images)))
      (when image
        (sb-sys:without-interrupts
          (remhash block images)
          (unless (consp image) (decf (smgr-deferred-page-owner-prefix-bytes owner) (length image))))))))

(defun smgr-try-defer-page-write-locked (owner file block page)
  "Replace the clean image with a bounded prefix from an already-durable maintenance record."
  (when (and owner (eq owner *smgr-deferred-write-owner*)
             (eq (smgr-fork-stream file) (smgr-deferred-page-owner-stream owner))
             (< block (smgr-deferred-page-owner-blocks owner)))
    (let* ((images (smgr-deferred-page-owner-images owner))
           (previous (gethash block images))
           (size (smgr-deferred-prefix-size page)))
      (when (and size (not (consp previous)) (or previous (< (hash-table-count images) +smgr-deferred-page-count+)))
        (let ((bytes (+ (- (smgr-deferred-page-owner-prefix-bytes owner) (length previous)) size))
              (node (smgr-deferred-page-owner-node owner)))
          (when (<= bytes +smgr-deferred-page-bytes+)
            (wal-check-persisted-page (smgr-fork-stream file) node block page :main 0 +blcksz+
                                      (smgr-deferred-page-owner-blocks owner))
            (let ((prefix (subseq page 0 size)))
              (sb-sys:without-interrupts
                (smgr-remove-clean-page-locked (smgr-clean-tag node :main block))
                (smgr-mark-fork-changed file block)
                (setf (gethash block images) prefix
                      (smgr-deferred-page-owner-prefix-bytes owner) bytes)))
            t))))))

(defun smgr-start-write (file first count)
  "Invalidate before I/O, including a partial write that signals an error."
  (with-smgr-lock
    (smgr-mark-fork-changed file first count)
    (when (plusp (hash-table-count *smgr-clean-pages*))
      (destructuring-bind (node kind) (smgr-fork-key file)
        (dotimes (index count)
          (smgr-remove-clean-page-locked (smgr-clean-tag node kind (+ first index))))))))

(defun smgr-finish-write (file first count)
  "Retire deferred images only after success. The caller can use the fork
and version to admit a written page after releasing its I/O mutex."
  (when *smgr-deferred-page-owner*
    (destructuring-bind (node kind) (smgr-fork-key file)
      (with-smgr-lock
        (let ((owner (smgr-deferred-relation-owner node kind)))
          (when owner
            (dotimes (index count)
              (smgr-retire-deferred-page owner (+ first index))))))))
  (note-storage-event :writes count)
  (charge-statement-resource statement-resource-usage-relation-writes count)
  (values nil file (smgr-fork-version file)))

(defun smgr-write-page-locked (file block page)
  (destructuring-bind (node kind) (smgr-fork-key file)
    (let ((stream (smgr-open-write-fork file)))
      (when (and *smgr-deferred-write-owner*
                 (with-smgr-lock
                   (smgr-try-defer-page-write-locked (smgr-deferred-relation-owner node kind)
                                                     file block page)))
        (return-from smgr-write-page-locked (values)))
      (wal-check-persisted-page stream node block page kind)
      (smgr-start-write file block 1)
      (call-with-backend-io-wait :data-file-write (lambda () (write-page stream block page)))
      (smgr-finish-write file block 1))))

(defun smgr-write (relfilenode block page &optional (fork :main))
  (with-smgr-fork (file relfilenode fork)
    (smgr-write-page-locked file block page)))

(defun smgr-write-page-run (relfilenode first-block fork bytes count &optional offsets)
  "Persist a contiguous run after checking each page at its final address.
OFFSETS selects page images from a shared source vector for positional writes."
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
    (with-smgr-fork (file relfilenode fork)
      (let ((stream (smgr-open-write-fork file)))
        (when (getf *wal-control-metadata* :page-checksum-version)
          (let ((nblocks (relation-nblocks stream)))
            (loop for index below count
                  for tail = offsets then (rest tail)
                  for offset = (if tail (first tail) (* index +blcksz+))
                  for block = (+ first-block index)
                  do (wal-check-persisted-page stream relfilenode block bytes fork offset (+ offset +blcksz+)
                                               (+ nblocks index)))))
        (smgr-start-write file first-block count)
        (call-with-backend-io-wait
         :data-file-write
         (lambda ()
           (if offsets
               (port-write-relation-vector stream first-block bytes offsets)
               (port-write-relation-span stream first-block bytes end))))
        (smgr-finish-write file first-block count)))))

(defun smgr-extend (relfilenode page &optional (fork :main))
  "Append PAGE and return its block number. Hold the fork mutex across the
size check and write so concurrent extensions choose distinct blocks."
  (with-smgr-fork (file relfilenode fork)
    (let* ((stream (smgr-open-write-fork file))
           (block (relation-nblocks stream)))
      (smgr-write-page-locked file block page)
      block)))

(defun smgr-materialize-deferred-pages-locked (file owner)
  "Own the fork through the whole traversal, retaining failed images for retry."
  (when (and owner (plusp (hash-table-count (smgr-deferred-page-owner-images owner))))
    (let ((page (make-page))
          (*smgr-deferred-write-owner* nil))
      (assert (eq (smgr-fork-stream file) (smgr-deferred-page-owner-stream owner)))
      ;; A successful write retires only the current MAPHASH entry.
      (maphash (lambda (block image)
                 (smgr-restore-deferred-page image page)
                 (smgr-write-page-locked file block page))
               (smgr-deferred-page-owner-images owner)))))

(defun smgr-detach-deferred-pages-locked (file owner)
  (when owner
    (smgr-materialize-deferred-pages-locked file owner)
    (with-smgr-lock (setf *smgr-deferred-page-owner* nil))))

(defun smgr-finish-deferred-pages (owner)
  "Materialize and detach the current reservation, or leave a replacement owner alone."
  (when owner
    (with-smgr-fork (file (smgr-deferred-page-owner-node owner) :main)
      (when (with-smgr-lock (eq owner (smgr-current-deferred-owner)))
        (smgr-detach-deferred-pages-locked file owner)))))

(defun smgr-settle-deferred-pages ()
  "Detach the reservation before changing the current storage incarnation."
  (smgr-finish-deferred-pages (with-smgr-lock (smgr-current-deferred-owner))))

(defun smgr-reset-fork (relfilenode fork)
  "Truncate under one fork mutex. For WAL-backed storage the
caller must first make the reset durable and arrange the eventual fsync."
  (with-smgr-fork (file relfilenode fork)
    (smgr-detach-deferred-pages-locked file (with-smgr-lock (smgr-deferred-relation-owner relfilenode fork)))
    (let* ((open-p (smgr-fork-stream file))
           (stream (smgr-open-write-fork file)))
      (with-smgr-lock
        (smgr-mark-fork-changed file)
        (smgr-invalidate-clean-relation-locked relfilenode fork))
      (finish-output stream)
      (sb-sys:without-interrupts
        (sb-posix:ftruncate (sb-sys:fd-stream-fd stream) 0)
        ;; A fresh :overwrite stream is at offset zero and has no buffered
        ;; input. Discard buffered state on any previously used stream.
        (when open-p
          (close (shiftf (smgr-fork-stream file) nil))
          (smgr-open-fork file)))))
  (when (eq fork :main) (heap-fsm-forget relfilenode))
  (values))

(defun smgr-fsync (relfilenode &optional (fork :main))
  (with-smgr-fork (file relfilenode fork)
    (smgr-materialize-deferred-pages-locked file (with-smgr-lock (smgr-deferred-relation-owner relfilenode fork)))
    (when (smgr-fork-stream file)
      (fsync-stream (smgr-fork-stream file)))))

(defun smgr-drain-deferred-pages (closing)
  "A drained store owns every fork. A poisoned close must leave a possibly
partial successor for WAL replay instead of restoring an older image."
  (let ((owner (with-smgr-lock (smgr-current-deferred-owner))))
    (when owner
      (let ((file (gethash (list (smgr-deferred-page-owner-node owner) :main) *relation-streams*)))
        (cond ((not closing) (smgr-materialize-deferred-pages-locked file owner))
              (*wal-poisoned*
               (with-smgr-lock (setf *smgr-deferred-page-owner* nil)))
              (t (smgr-detach-deferred-pages-locked file owner)))))))

(defun smgr-close-fork (file)
  (when (smgr-fork-stream file)
    (ignore-errors (close (shiftf (smgr-fork-stream file) nil)))))

(defun smgr-fsync-all ()
  (call-with-drained-smgr
   (lambda ()
     (smgr-drain-deferred-pages nil)
     (maphash (lambda (key file)
                (declare (ignore key))
                (fsync-stream (smgr-fork-stream file)))
              *relation-streams*)))
  (values))

(defun smgr-forget (relfilenode &key delete)
  "Hold both forks through unlink. Queued openers keep their pins and
can reuse the mutex only after the old stream has been retired."
  (sb-thread:with-mutex (*smgr-lifecycle-lock*)
    (with-smgr-fork (main relfilenode :main)
      (with-smgr-fork (vm relfilenode :visibility)
        (smgr-detach-deferred-pages-locked main (with-smgr-lock (smgr-deferred-relation-owner relfilenode :main)))
        (with-smgr-lock
          (smgr-mark-fork-changed main)
          (smgr-mark-fork-changed vm)
          (smgr-invalidate-clean-relation-locked relfilenode))
        (sb-sys:without-interrupts
          (smgr-close-fork main)
          (smgr-close-fork vm)
          (when delete
            (dolist (fork '(:main :visibility))
              (let ((path (relation-file-path relfilenode fork)))
                (when (probe-file path)
                  (delete-file path)))))))))
  ;; Release both forks before taking the free-space or index locks.
  (heap-fsm-forget relfilenode)
  (when delete (btree-forget relfilenode))
  (values))

(defun smgr-close-all ()
  "Finish the close traversal and clear the cache before delivering queued interrupts."
  (call-with-drained-smgr
   (lambda ()
     (sb-sys:without-interrupts
       (smgr-drain-deferred-pages t)
       (maphash (lambda (key file)
                  (declare (ignore key))
                  (smgr-close-fork file))
                *relation-streams*)
       (with-smgr-lock
         (invalidate-page-locks-locked)
         (incf *smgr-page-generation*)
         (smgr-clear-clean-pages-locked 0)
         (setf *smgr-clean-incarnation* nil
               *smgr-clean-pgdata* nil
               *smgr-clean-streams* nil)
         (clrhash *relation-streams*))))))
