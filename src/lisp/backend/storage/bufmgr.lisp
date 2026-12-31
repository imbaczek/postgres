;;;; bufmgr.lisp -- page access layer.
;;;;
;;;; Readers can borrow immutable resident WAL or clean storage pages.
;;;; Callers that edit pages obtain their own vectors through BUF-READ.

(in-package #:pg)

(defvar *backend* nil)

(defstruct relation-replacement
  ;; PAGES owns private dirty references until abort or commit cleanup; the
  ;; original remains visible to other backends until publication.
  relfilenode fork (nblocks 0)
  (pages (make-hash-table :test #'eql)))

(defun current-relation-replacement (relfilenode fork)
  (declare (notinline backend-relation-replacements))
  (let ((replacements (and *backend* (backend-relation-replacements *backend*))))
    (and replacements (gethash (list relfilenode fork) replacements))))

(defun call-with-replacement-page-lock (function)
  (if (eq (sb-thread:mutex-owner *wal-lock*) sb-thread:*current-thread*)
      (funcall function)
      (with-wal-page-state-lock (funcall function))))

(defun replacement-read-page (replacement block &optional scratch)
  "Return a private copy while the replacement still owns the dirty reference.
A spill can fill SCRATCH directly. A resident page must be copied under the
lock because the next write can retire it."
  (call-with-replacement-page-lock
   (lambda ()
     (let ((reference (gethash block (relation-replacement-pages replacement))))
       (when reference
         (let* ((key (wal-page-key (relation-replacement-relfilenode replacement)
                                   block (relation-replacement-fork replacement)))
                (page (wal-dirty-read-reference key reference nil scratch)))
           (if (eq page scratch) page (copy-private-page page scratch))))))))

(defun replacement-write-page (replacement block page &optional owned-p)
  (call-with-replacement-page-lock
   (lambda ()
     (sb-sys:without-interrupts
       (let* ((key (wal-page-key (relation-replacement-relfilenode replacement)
                                 block (relation-replacement-fork replacement)))
              (pages (relation-replacement-pages replacement))
              (reference
                (handler-case
                    (wal-dirty-new-reference key (wal-prepare-dirty-page page owned-p))
                  (wal-dirty-store-error (condition)
                    ;; The old reference is still owned and nothing has been published.
                    ;; Abort the private replacement without fencing shared WAL.
                    (ereport "58030" "~a" condition))))
              (old (gethash block pages)))
         (setf (gethash block pages) reference
               (relation-replacement-nblocks replacement)
               (max (1+ block) (relation-replacement-nblocks replacement)))
         (when old (wal-dirty-release-reference old))))))
  (values))

(defun discard-replacement-pages (replacement)
  (maphash (lambda (block reference)
             (declare (ignore block))
             (wal-dirty-release-reference reference))
           (relation-replacement-pages replacement))
  (clrhash (relation-replacement-pages replacement))
  (values))

(defun transaction-replace-relation (relfilenode)
  "Start an empty private relation while retaining the original pages for abort."
  (declare (notinline backend-relation-replacements (setf backend-relation-replacements)))
  (call-with-replacement-page-lock
   (lambda ()
     (let ((replacements
             (or (backend-relation-replacements *backend*)
                 (setf (backend-relation-replacements *backend*)
                       (make-hash-table :test #'equal)))))
       (dolist (fork '(:main :visibility))
         (let* ((key (list relfilenode fork))
                (previous (gethash key replacements))
                (replacement (make-relation-replacement :relfilenode relfilenode :fork fork)))
           (sb-sys:without-interrupts
             (when previous (discard-replacement-pages previous))
             (setf (gethash key replacements) replacement)))))))
  (when (fboundp 'heap-fsm-forget) (funcall 'heap-fsm-forget relfilenode))
  (values))

(defun backend-main-fork-replacement-nodes (backend)
  "Return main forks with private replacements owned by the committing backend."
  (declare (notinline backend-relation-replacements))
  (let ((replacements (and backend (backend-relation-replacements backend))))
    (when replacements
      (loop for (node fork) being the hash-keys of replacements
            when (eq fork :main) collect node))))

(defun transaction-has-relation-replacements-p (backend)
  "Check private reset work from the owning backend or under the WAL lock."
  (declare (notinline backend-relation-replacements))
  (let ((replacements (and backend (backend-relation-replacements backend))))
    (and replacements (plusp (hash-table-count replacements)))))

(defun publish-transaction-replacements-under-wal-lock (backend &optional direct-p)
  "Publish private pages and return owned fork-reset descriptors for commit.
The descriptors remain valid across the durable commit callback, which may
release the private replacements. Discarding cached pages costs work in the
staged cache, but does not scan the old physical relation."
  (declare (special *wal-control-metadata*))
  (declare (notinline backend-relation-replacements))
  (let ((replacements (and backend (backend-relation-replacements backend)))
        (resets nil)
        (scratch nil))
    (when replacements
      (when (and direct-p (getf *wal-control-metadata* :page-checksum-version))
        (error "qualified relation replacement requires WAL"))
      (let ((nodes nil))
        (maphash (lambda (key replacement)
                   (declare (ignore key))
                   (pushnew (relation-replacement-relfilenode replacement) nodes :test #'eql))
                 replacements)
        (wal-discard-relation-pages-under-lock nodes))
      (maphash
       (lambda (key replacement)
         (declare (ignore key))
         (let ((node (relation-replacement-relfilenode replacement))
               (fork (relation-replacement-fork replacement)))
           (push (list node fork) resets)
           (when direct-p (smgr-reset-fork node fork))
           (maphash
            (lambda (block reference)
              (let* ((key (wal-page-key node block fork))
                     (page (wal-dirty-read-reference key reference nil
                                                     (or scratch (setf scratch (make-page))))))
                (if direct-p
                    (smgr-write node block page fork)
                    (let ((*wal-row-page-write-p* nil))
                      ;; REPLACEMENT-WRITE-PAGE already cleared the LSN and checksum.
                      ;; Treat both private pages and scratch as caller workspaces.
                      ;; WAL copies resident bytes and spills directly from PAGE.
                      (wal-dirty-install-page key page t)))))
            (relation-replacement-pages replacement))
           (when direct-p (smgr-fsync node fork))))
       replacements))
    (nreverse resets)))

(defun discard-transaction-replacements (backend &optional relfilenode)
  "Release private references for BACKEND, or only those for RELFILENODE."
  (declare (notinline backend-relation-replacements (setf backend-relation-replacements)))
  (let ((replacements (backend-relation-replacements backend)))
    (when replacements
      (call-with-replacement-page-lock
       (lambda ()
         (maphash (lambda (key replacement)
                    (let ((node (relation-replacement-relfilenode replacement)))
                      (when (or (null relfilenode) (eql relfilenode node))
                        (sb-sys:without-interrupts
                          (discard-replacement-pages replacement)
                          (remhash key replacements))
                        (when (fboundp 'heap-fsm-forget)
                          (funcall 'heap-fsm-forget node)))))
                  replacements)
         ;; Keep the empty table attached if cleanup fails so reset retries.
         (wal-dirty-close-empty-store)
         (when (zerop (hash-table-count replacements))
           (setf (backend-relation-replacements backend) nil))))))
  (values))

(defun buf-verify-page (page relfilenode block fork)
  (when page
    (let ((version (page-u16 page +pd-pagesize-version-off+))
          (expected (logior +blcksz+ +pg-page-layout-version+)))
      (unless (= version expected)
        (ereport "XX001"
                 "unsupported page layout version ~a (expected ~a)"
                 version expected)))
    (unless (wal-verify-page page relfilenode block fork)
      (ereport "XX001" "page checksum mismatch in relation ~a block ~a"
               relfilenode block))
    page))

(defun buf-read (relfilenode block &optional (fork :main))
  (let* ((replacement (current-relation-replacement relfilenode fork))
         (page (if replacement (replacement-read-page replacement block)
                   (wal-buffer-read relfilenode block fork))))
    (buf-verify-page page relfilenode block fork)))

;; A handle owns a read-only page version until release, even if WAL retires
;; the dirty reference or storage changes incarnation.  The registry records
;; distinct borrowed vectors and reader counts independently of WAL ownership;
;; it does not keep a dirty reference or scratch store alive.  An owned read
;; can also occupy a handle, but needs no registry entry.
(defstruct buf-page-handle
  page
  borrow-registry
  clean-key
  clean-generation)

(defvar *buf-borrow-lock* (sb-thread:make-mutex :name "pg borrowed pages"))
(defvar *buf-borrowed-pages* (make-hash-table :test #'eq))
(defvar *buf-borrow-limit-pages* 512)

(defun buf-page-borrowed-p (page)
  "Check whether a retired dirty page still has a registered reader."
  (sb-thread:with-mutex (*buf-borrow-lock*)
    (not (null (gethash page *buf-borrowed-pages*)))))

(defun buf-borrow-page (handle page)
  (sb-sys:without-interrupts
    (sb-thread:with-mutex (*buf-borrow-lock*)
      (let ((readers (gethash page *buf-borrowed-pages*)))
        (when (or readers (< (hash-table-count *buf-borrowed-pages*)
                             *buf-borrow-limit-pages*))
          (note-storage-event :borrows)
          (setf (gethash page *buf-borrowed-pages*) (1+ (or readers 0))
                (buf-page-handle-page handle) page
                (buf-page-handle-borrow-registry handle) *buf-borrowed-pages*)
          page)))))

(defun buf-pin-shared-page (handle page)
  "Keep PAGE stable before releasing the WAL or storage lock.
If the borrow budget is full, install an owned copy in HANDLE instead."
  (or (buf-borrow-page handle page)
      (setf (buf-page-handle-page handle) (copy-private-page page))))

(defun buf-borrow-retainable-p (handle)
  "Keep only shared pins and leave half the borrow budget for ordinary reads.
An owned copy or spill read must not become a private page cache."
  (let ((registry (buf-page-handle-borrow-registry handle)))
    (and registry
         (sb-thread:with-mutex (*buf-borrow-lock*)
           (<= (* 2 (hash-table-count registry)) *buf-borrow-limit-pages*)))))

(defun buf-release-page (handle)
  "Release a read handle, including after a WAL incarnation change.
Release is idempotent.  The saved registry, not the current registry, owns
the accounting entry; interrupts and deadlines cannot strand that entry."
  (sb-sys:without-interrupts
    (sb-sys:with-deadline (:seconds nil :override t)
      (let ((registry (buf-page-handle-borrow-registry handle)))
        (when registry
          (sb-thread:with-mutex (*buf-borrow-lock*)
            (let* ((page (buf-page-handle-page handle))
                   (readers (gethash page registry)))
              (if (= readers 1)
                  (remhash page registry)
                  (setf (gethash page registry) (1- readers))))))))
    (setf (buf-page-handle-page handle) nil
          (buf-page-handle-borrow-registry handle) nil
          (buf-page-handle-clean-key handle) nil
          (buf-page-handle-clean-generation handle) nil))
  (values))

(defun buf-record-clean-source (handle node block fork generation)
  "Keep the cache's compact tag on scratch reads. Only callers preparing
a physical edit need to reconstruct the WAL lookup key."
  (setf (buf-page-handle-clean-key handle) (smgr-clean-tag node fork block)
        (buf-page-handle-clean-generation handle) generation))

(defun buf-return-clean-page-locked (handle node block fork page cached scratch)
  "Pin or copy before eviction can recycle the vector. A private scratch
page needs a generation witness if its caller later uses it for a write."
  (when (and page (eq page scratch))
    (buf-record-clean-source handle node block fork *smgr-page-generation*))
  (values (if cached (buf-pin-shared-page handle page) page) nil t))

(defun buf-clean-hit-locked (handle node block fork scratch)
  (multiple-value-bind (page cached)
      (smgr-lookup-clean-page-locked node block fork *wal-storage-incarnation*
                                     #'buf-verify-page scratch (and *backend-mutex-spins* *wal-clean-read-token*))
    (when page
      (buf-return-clean-page-locked handle node block fork page cached scratch))))

(defun buf-finish-clean-read-locked (handle node block fork page scratch)
  "Validate only a current result, including EOF. The registry protects
admission and the handoff to HANDLE as a single operation."
  (smgr-ensure-clean-domain-locked *wal-storage-incarnation*)
  (buf-verify-page (wal-check-read-page page node block) node block fork)
  (let ((cached (and page (not scratch)
                     (smgr-admit-clean-read-locked node block fork page *buf-borrow-lock* *buf-borrowed-pages*))))
    (buf-return-clean-page-locked handle node block fork page cached scratch)))

(defun buf-scan-window-hit-locked (node block scratch)
  "Recognize current read-ahead for this scan's own bulk-read buffer.
The caller already excluded private replacements, WAL and deferred pages."
  (let ((window *smgr-read-window*))
    (and window (eq scratch (smgr-read-window-scratch window))
         (smgr-main-window-hit-locked window node block))))

(defun buf-read-clean-page (handle node block fork &optional scratch allow-wal-release-p)
  "On a cold main-fork miss a frontend may drop WAL for the physical read.
Return its clean interval and incarnation for that case only. Other callers
keep their existing exclusion and read while owning just this file position."
  (with-smgr-lock
    (let ((page (buf-clean-hit-locked handle node block fork scratch)))
      (when page (return-from buf-read-clean-page (values page nil t))))
    ;; A writer's dirty pages preclude the lock-free clean interval.
    ;; Its other pages can still come from the same private read-ahead
    ;; after the normal WAL and registry checks, without a second file pin.
    (when (and scratch (eq fork :main) (not (smgr-deferred-relation-owner node fork))
               (buf-scan-window-hit-locked node block scratch))
      (return-from buf-read-clean-page
        (buf-finish-clean-read-locked handle node block fork
                                      (smgr-count-read (smgr-copy-window-page *smgr-read-window* block))
                                      scratch)))
    (when (and allow-wal-release-p (eq fork :main) (wal-clean-token-under-lock)
               (not (smgr-deferred-relation-owner node fork)))
      (return-from buf-read-clean-page
        (values nil nil nil *wal-clean-read-token* *wal-storage-incarnation*))))
  (with-smgr-fork (file node fork)
    (let ((hit (with-smgr-lock (buf-clean-hit-locked handle node block fork scratch))))
      (when hit (return-from buf-read-clean-page (values hit nil t))))
    (let ((page (smgr-read-clean-home file block *wal-storage-incarnation*
                                      *buf-borrow-lock* *buf-borrowed-pages* scratch)))
      (with-smgr-lock (buf-finish-clean-read-locked handle node block fork page scratch)))))

(defun buf-read-optimistic-miss (handle node block scratch token incarnation)
  "Never reacquire WAL with a fork pin. A changed interval, file identity
or version discards the raw bytes and forces a normal WAL lookup. Checking
only the dirty map misses a publication that already reached home storage."
  (multiple-value-bind (page file version)
      (with-smgr-fork (owner node :main)
        (values (smgr-read-clean-home owner block incarnation *buf-borrow-lock* *buf-borrowed-pages* scratch)
                owner (smgr-fork-version owner)))
    (with-wal-page-state-lock
      ;; A matching clean interval rules out private, active and queued pages.
      (when (and (eq token (wal-clean-token-under-lock))
                 (eq incarnation *wal-storage-incarnation*))
        (with-smgr-lock
          (when (and (smgr-fork-current-under-lock-p file version)
                     (not (smgr-deferred-relation-owner node :main)))
            (buf-finish-clean-read-locked handle node block :main page scratch)))))))

(defstruct (buf-spill-read-cache
            (:constructor make-buf-spill-read-cache
                (&key spill-only-p (page (unless spill-only-p (make-page))) reference)))
  "Keep one validated spilled page until the next acquire with this cache.
SPILL-ONLY-P defers page allocation until a spill read and lets clean reads
use the usual storage cache admission policy."
  page
  reference
  (spill-only-p nil :read-only t))

(defun buf-shared-clean-hit (node block fork)
  "Read immutable clean entries without nesting WAL, storage and borrow locks.
The directory references only resident clean pages. Check the same clean WAL
interval on both sides of lookup so a concurrent write forces a normal read."
  (let ((token *wal-clean-read-token*)
        (directory (sb-thread:barrier (:read) *smgr-shared-reads*)))
    (when (and directory token (eq fork :main) (eq (car token) *wal-page-cache*)
               (not *wal-page-batch*) (not (recovery-in-progress-p))
               (not (smgr-deferred-relation-owner node fork)))
      (let* ((key (smgr-clean-tag node fork block))
             (entry (and (integerp key)
                         (sb-thread:barrier (:read)
                           (svref directory (smgr-shared-slot directory key))))))
        (when (and entry (eql key (car entry))
                   (smgr-clean-domain-matches-p *wal-storage-incarnation*)
                   (eq directory *smgr-shared-reads*)
                   (eq token *wal-clean-read-token*)
                   (not *wal-pending-page-publication*)
                   (not *wal-pending-page-publication-tail*))
          (wal-check-healthy)
          (note-storage-event :clean-hits)
          (charge-statement-resource statement-resource-usage-clean-cache-hits)
          (wal-check-read-page (cdr entry) node block))))))

(defun buf-scratch-interval-current-p (token incarnation)
  "Pair the final token read with revocation before dirty installation,
map handoff or storage replacement. A successful check is the read point."
  (and (eq (car token) *wal-page-cache*)
       (eq incarnation *wal-storage-incarnation*)
       (smgr-clean-domain-matches-p incarnation)
       (not *wal-pending-page-publication*) (not *wal-pending-page-publication-tail*)
       (not (recovery-in-progress-p))
       (progn (sb-thread:barrier (:read)) (eq token *wal-clean-read-token*))))

(defun buf-read-clean-scratch (handle node block scratch token)
  "Read caller-owned scratch without a WAL round trip in a clean interval.
A hit on private read-ahead is current at the registry check. A miss needs
a fresh check after I/O while the fork still excludes reset and home writes."
  (let ((incarnation *wal-storage-incarnation*))
    (multiple-value-bind (generation buffered)
        (with-smgr-lock
          (unless (and (not (smgr-deferred-relation-owner node :main))
                       (buf-scratch-interval-current-p token incarnation))
            (return-from buf-read-clean-scratch nil))
          (wal-check-healthy)
          (let ((hit (buf-clean-hit-locked handle node block :main scratch)))
            (when hit (return-from buf-read-clean-scratch (values hit t))))
          (values *smgr-page-generation* (buf-scan-window-hit-locked node block scratch)))
      (let ((page (if buffered
                      (smgr-count-read (smgr-copy-window-page *smgr-read-window* block))
                      (with-smgr-fork (file node :main)
                        (let ((raw (smgr-read-home-page file block scratch)))
                          (unless (and (not (smgr-deferred-relation-owner node :main))
                                       (buf-scratch-interval-current-p token incarnation))
                            (return-from buf-read-clean-scratch nil))
                          (wal-check-healthy)
                          raw)))))
        (buf-verify-page (wal-check-read-page page node block) node block :main)
        (when page
          ;; A generation taken before the read is conservative if another
          ;; fork changed or we had to wait for this one.
          (buf-record-clean-source handle node block :main generation))
        (values page t)))))

(defun buf-acquire-read-page (handle relfilenode block &optional (fork :main) scratch)
  "Fill an empty, already owned HANDLE and return the page for read-only use.
Install cleanup before acquiring HANDLE and release it on every exit, including
when acquisition or validation fails.  A private replacement shadows the whole
fork.  Otherwise WAL visibility precedes the clean storage cache.  Resident
dirty pages can be borrowed under the WAL lock; scratch and compatibility
entries use owned reads.  When the borrow budget is full, return an owned
copy instead. SCRATCH may receive a private replacement, spilled page or clean cache miss.
It can be a private page or a BUF-SPILL-READ-CACHE that owns one.
A spill-only cache leaves clean misses to ordinary cache admission.
Release HANDLE before reusing SCRATCH. Acquisition holds no lock across use."
  (assert (null (buf-page-handle-page handle)))
  (let* ((cache (and scratch (buf-spill-read-cache-p scratch) scratch))
         (spill-only-p (and cache (buf-spill-read-cache-spill-only-p cache)))
         (scratch (if cache (buf-spill-read-cache-page cache) scratch))
         (clean-scratch (unless spill-only-p scratch))
         (cached-reference (when cache
                             (shiftf (buf-spill-read-cache-reference cache) nil)))
         (spill-reference nil)
         (replacement (current-relation-replacement relfilenode fork))
         (shared (and *backend-mutex-spins* *wal-ready* (not replacement)
                      (buf-shared-clean-hit relfilenode block fork))))
    (flet ((read-current (allow-wal-release-p)
             (with-wal-page-state-lock
               (let* ((key (wal-page-key relfilenode block fork))
                      (reference (wal-visible-page-reference-under-lock key)))
                 (declare (dynamic-extent key))
                 (cond
                   ((and (wal-dirty-reference-p reference)
                         (wal-dirty-reference-page reference))
                    (buf-pin-shared-page handle (wal-dirty-read-reference key reference)))
                   ((wal-dirty-reference-p reference)
                    (setf spill-reference reference)
                    (when (and spill-only-p (null scratch))
                      (setf scratch (make-page)
                            (buf-spill-read-cache-page cache) scratch))
                    (if (and (eq reference cached-reference)
                             (equal key (wal-dirty-reference-key reference)))
                        scratch
                        (wal-dirty-read-reference key reference nil
                                                  (and (typep scratch '(simple-array (unsigned-byte 8) (*)))
                                                       (= (length scratch) +blcksz+)
                                                       scratch))))
                   (reference (values reference t))
                   (t (buf-read-clean-page handle relfilenode block fork clean-scratch allow-wal-release-p)))))))
      (multiple-value-bind (page copy-p validated-p token incarnation)
          (cond
            (shared (values shared nil t))
            (replacement (replacement-read-page
                          replacement block
                          (and (typep scratch '(simple-array (unsigned-byte 8) (*)))
                               (= (length scratch) +blcksz+) scratch)))
            ((not *wal-ready*) (buf-read-clean-page handle relfilenode block fork clean-scratch))
            (t
             (let ((interval (and clean-scratch *backend* (eq fork :main) (not *wal-page-batch*)
                                  (sb-thread:barrier (:read) *wal-clean-read-token*))))
               (if interval
                   (multiple-value-bind (page current)
                       (buf-read-clean-scratch handle relfilenode block clean-scratch interval)
                     (if current
                         (values page nil t)
                         (progn
                           (setf cached-reference nil)
                           (read-current nil))))
                   (read-current *backend*)))))
        (when token
          (multiple-value-setq (page copy-p validated-p)
            (buf-read-optimistic-miss handle relfilenode block clean-scratch token incarnation))
          (unless validated-p
            (when clean-scratch (setf cached-reference nil))
            (multiple-value-setq (page copy-p validated-p) (read-current nil))))
        (setf page (if copy-p (copy-private-page page) page)
              (buf-page-handle-page handle) page)
        (prog1 (if validated-p page (buf-verify-page page relfilenode block fork))
          (when (and cache spill-reference (eq page scratch))
            (setf (buf-spill-read-cache-reference cache) spill-reference)))))))

(defun buf-clean-source-current-p (handle page relfilenode block fork)
  "Check a scratch read held by HANDLE under the heap page content and WAL locks.
The caller's relation maintenance lock excludes dropping or replacing its file."
  (when (and *wal-ready* handle (eq page (buf-page-handle-page handle)))
    (let ((key (wal-page-key relfilenode block fork)))
      (declare (dynamic-extent key))
      (and (equal (buf-page-handle-clean-key handle) (smgr-clean-tag relfilenode fork block))
           (not (current-relation-replacement relfilenode fork))
           (not (wal-visible-page-reference-under-lock key))
           (with-smgr-lock
             (and (eql *smgr-page-generation* (buf-page-handle-clean-generation handle))
                  (smgr-clean-domain-matches-p *wal-storage-incarnation*)))))))

(defun make-sequential-scan-page (nblocks)
  "Reuse private scratch above the bulk scan threshold.
Cache hits still borrow existing pages. Clean misses use scratch so a
large scan cannot displace pages retained for random access."
  (when (> nblocks (smgr-bulk-page-limit))
    (make-page)))

(defun make-sequential-scan-window (nblocks &optional (start 0))
  "Only large scans have private scratch. Allocate read-ahead on the
second adjacent disk read so a LIMIT or a warm scan pays no slab cost."
  (let ((page (make-sequential-scan-page (- nblocks start))))
    (when page (make-smgr-read-window page nblocks t))))

(defun buf-acquire-scan-page (handle node block window)
  "Keep a resumable scan's window in its iterator across frontend calls."
  (let ((*smgr-read-window* window))
    (buf-acquire-read-page handle node block :main (when window (smgr-read-window-scratch window)))))

(defmacro with-buf-page-handle ((lease &optional handle) &body body)
  "Protect a supplied empty handle or a temporary one before its first borrow."
  `(let ((,lease (or ,handle
                     (locally (declare (inline make-buf-page-handle))
                       (make-buf-page-handle)))))
     ,@(unless handle `((declare (dynamic-extent ,lease))))
     ;; Reject a busy handle before installing cleanup for this borrow.
     ,@(when handle `((assert (null (buf-page-handle-page ,lease)))))
     (unwind-protect
          (progn ,@body)
       (sb-sys:without-interrupts (buf-release-page ,lease)))))

(defmacro with-buf-read-page ((page relfilenode block &optional (fork :main) scratch handle) &body body)
  "Bind PAGE to a read-only vector for the dynamic extent of BODY.
SCRATCH can receive a private replacement, spilled page or clean cache miss. Keep it private
until BODY exits.
Supply an empty, caller-owned HANDLE for exclusive use across acquisitions."
  (let ((lease (gensym "PAGE-HANDLE-")))
    `(with-buf-page-handle (,lease ,handle)
       (let ((,page (buf-acquire-read-page ,lease ,relfilenode ,block ,fork ,scratch)))
         ,@body))))

(defun buf-read-private-page (node block fork scratch)
  "Return an owned page that survives release of the buffer handle.
SCRATCH is NIL or a private page whose old contents are expendable.
Unlike BUF-READ, this can reuse that page for a clean miss as well as a
copy. Never hand a borrowed cache page to a cursor or a writer."
  (with-buf-read-page (page node block fork scratch)
    (when page (if (eq scratch page) page (copy-private-page page scratch)))))

(defun call-with-buf-read-page-cache (relfilenode function &optional scratch)
  "Call FUNCTION with a reader retaining one borrowed page of RELFILENODE.
The caller establishes that retaining a page across reads satisfies its
visibility and locking requirements. Readers and pages stay within FUNCTION.
SCRATCH is private to this reader for that entire extent."
  (with-buf-page-handle (handle)
    (let ((cached-block nil))
      (flet ((read-page (block)
               (unless (eql block cached-block)
                 (setf cached-block nil)
                 (buf-release-page handle)
                 (when (buf-acquire-read-page handle relfilenode block :main scratch)
                   (setf cached-block block)))
               (buf-page-handle-page handle)))
        (declare (dynamic-extent #'read-page))
        (funcall function #'read-page)))))

(defun buf-write (relfilenode block page &optional (fork :main) owned-p reusable-p (certified-zero-gap 0) heap-claim)
  "Stage PAGE. OWNED-P gives up the private vector at the call boundary.
REUSABLE-P lets WAL normalize a private workspace and retain only a copy.
OWNED-P of :RECYCLE also allows WAL to recycle the vector after retirement.
:INSERT-LEAF and :INSERT-HEAP also retain the prior stamp for WAL.
Publication checks the unmodified byte ranges before using it. A slot
reuse or compaction can require a full image even on an insert path.
CERTIFIED-ZERO-GAP is the number of bytes the builder guarantees are zero
between the line pointers and tuples of this exact page version. HEAP-CLAIM describes
the only changes made to a stamped heap page by this writer."
  (let ((replacement (current-relation-replacement relfilenode fork)))
    (if replacement (replacement-write-page replacement block page (and owned-p (not reusable-p)))
        (wal-buffer-write relfilenode block page fork owned-p reusable-p certified-zero-gap heap-claim))))

(defun buf-extend (relfilenode page &optional (fork :main) owned-p)
  "Append PAGE. OWNED-P gives up the private vector at the call boundary."
  (let ((replacement (current-relation-replacement relfilenode fork)))
    (if replacement
        (let ((block (relation-replacement-nblocks replacement)))
          (replacement-write-page replacement block page owned-p)
          block)
        (wal-buffer-extend relfilenode page fork owned-p))))

(defun buf-nblocks (relfilenode &optional (fork :main))
  (let ((replacement (current-relation-replacement relfilenode fork)))
    (if replacement (relation-replacement-nblocks replacement)
        (wal-buffer-nblocks relfilenode fork))))

(declaim (inline buf-index-cache-eligible-p))

(defun buf-index-cache-eligible-p (node)
  "Reject private or unsettled index views before testing a session cache.
Eligibility alone never proves freshness. Readers still check the clean
interval and storage identity, and page readers must also hold a lease."
  (and *wal-ready* (not *wal-poisoned*) (not *wal-page-batch*)
       (not *wal-pending-page-publication*) (not *wal-pending-page-publication-tail*)
       (not (recovery-in-progress-p))
       (not (smgr-deferred-relation-owner node :main))
       (not (current-relation-replacement node :main))))

(defun buf-cached-index-meta (relfilenode decode &optional root-handle)
  "Return the level and root from a resident clean metapage, or NIL on a miss.
DECODE reads only scalar header fields under the WAL and storage locks.
When ROOT-HANDLE is supplied, also pin the resident root unless shadowed by
WAL. The caller must protect the empty handle with BUF-RELEASE-PAGE."
  (when root-handle (assert (null (buf-page-handle-page root-handle))))
  (when (and *wal-ready* (not (current-relation-replacement relfilenode :main)))
    (with-wal-page-state-lock
      (let ((key (wal-page-key relfilenode 0)))
        (declare (dynamic-extent key))
        (unless (wal-visible-page-reference-under-lock key)
          (with-smgr-lock
            (multiple-value-bind (level root slot)
                (smgr-cached-index-meta-locked key *wal-storage-incarnation* decode)
              (when (and root-handle slot)
                (let ((root-key (wal-page-key relfilenode root)))
                  (declare (dynamic-extent root-key))
                  (unless (wal-visible-page-reference-under-lock root-key)
                    (buf-pin-shared-page root-handle (smgr-clean-hit-locked slot relfilenode root)))))
              (when level (values level root)))))))))

(defun buf-has-at-least-nblocks-p (relfilenode minimum &optional (fork :main))
  "Test a minimum extent in the same relation and replacement scope as BUF-NBLOCKS."
  (let ((replacement (current-relation-replacement relfilenode fork)))
    (if replacement
        (>= (relation-replacement-nblocks replacement) minimum)
        (wal-buffer-has-at-least-nblocks-p relfilenode minimum fork))))

(defun buf-fsync (relfilenode &optional (fork :main))
  (smgr-fsync relfilenode fork))
