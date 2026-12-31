;;;; Private page storage, spilling, recycling and reference ownership.

(in-package #:pg)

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

(declaim (inline wal-page-key))

(defun wal-page-key (relfilenode block &optional (fork :main))
  (list relfilenode fork block))

(defun wal-page-key-hash (key)
  "Mix the relation into the low bits SBCL uses for the bucket index.
The low 29 bits of the golden ratio multiplier keep the product of a
32-bit node and the multiplier in a positive 64-bit SBCL fixnum."
  (declare (optimize (speed 3)))
  (let ((node (first key)) (block (third key)))
    (if (and (typep node '(unsigned-byte 32)) (typep block '(unsigned-byte 32)))
        (logand most-positive-fixnum
                (logxor (* node #x1e3779b9) block (if (eq (second key) :main) 0 #x1000193)))
        (sxhash key))))

(defun make-wal-page-map (size)
  "Use the page fields directly to avoid recursive EQUAL hashing on each probe.
EQUAL still distinguishes colliding keys."
  (make-hash-table :test #'equal :size size :hash-function #'wal-page-key-hash))

(declaim (inline copy-private-page))

(defun copy-private-page (page &optional scratch)
  "Copy a whole page at the buffer or WAL ownership boundary. Count new
vectors separately from copies into caller-owned storage."
  (if scratch
      (progn (note-storage-event :page-reuse) (replace scratch page))
      (progn (note-storage-event :page-copies) (copy-seq page))))

(defun wal-prepare-dirty-page (page owned-p)
  "Clear persisted metadata on the vector WAL will own.
OWNED-P transfers the caller's private PAGE. Otherwise copy PAGE first."
  (wal-clear-page-stamp (if owned-p page (copy-private-page page))))

(defun wal-copy-dirty-page (page)
  (wal-prepare-dirty-page page nil))

(define-condition wal-dirty-store-error (error)
  ((cause :initarg :cause :reader wal-dirty-store-error-cause))
  (:report (lambda (condition stream)
             (format stream "dirty page scratch failure: ~a"
                     (wal-dirty-store-error-cause condition)))))

(defun wal-dirty-ensure-spool (store)
  "Adopt scratch before publishing it in STORE or opening its file."
  (unless (wal-dirty-store-spool store)
    (sb-sys:without-interrupts
      (setf (wal-dirty-store-spool store) (make-wal-owned-spool))))
  (let ((spool (wal-dirty-store-spool store)))
    (when (or (logical-spool-closed-p spool) (logical-spool-failed-p spool))
      (error "dirty page scratch is not writable"))
    (call-with-wal-spool-owner spool (lambda () (logical-spool-ensure-file spool)))
    spool))

(defconstant +wal-dirty-visibility-reserve-pages+ 4
  "Maximum resident slots reserved for visibility pages within the dirty page limit.")

(defvar *wal-dirty-page-recycle-pool* nil
  "Bounded vector of retired page copies reusable by the current maintenance scan.")

(declaim (ftype function buf-page-borrowed-p))

(defstruct wal-transaction-buffers
  "Scratch for the primary WAL lock. Retain at most 8 MiB each of retired
page vectors and record payloads. A page must be retired and unborrowed.
Taking it transfers exclusive ownership. A record is eligible only after
its transaction spool closes. MAPS holds one pair of small empty page and
contributor tables after the corresponding transaction has retired."
  (lock *wal-lock*)
  (pages (make-array +wal-transaction-buffer-pages+ :fill-pointer 0 :initial-element nil))
  (events (cons 0 nil))
  (maps (cons nil nil))
  control-template
  anchor-directory)

(defvar *wal-transaction-buffers* (make-wal-transaction-buffers))

(defun wal-transaction-buffers-under-lock ()
  "An isolated reader with a private WAL lock cannot access the primary pools."
  (when (eq *wal-lock* (wal-transaction-buffers-lock *wal-transaction-buffers*))
    *wal-transaction-buffers*))

(defun wal-take-recycled-dirty-page (&optional (pool *wal-dirty-page-recycle-pool*))
  "Take exclusive ownership of a retired staging page, if available."
  (when (and pool (plusp (fill-pointer pool)))
    (prog1 (vector-pop pool)
      (setf (aref pool (fill-pointer pool)) nil))))

(defun wal-init-private-page ()
  "Initialize a new page, reusing a retired staging buffer when available.
The caller owns the cleared page until it hands it to BUF-WRITE."
  (let ((page (wal-take-recycled-dirty-page)))
    (if page (page-init page) (page-init))))

(defun wal-copy-reusable-dirty-page (page &optional fallback-pool)
  "Copy a caller workspace, reusing a retired staging buffer when available."
  (let ((buffer (or (wal-take-recycled-dirty-page)
                    (wal-take-recycled-dirty-page fallback-pool))))
    (copy-private-page page buffer)))

(defun wal-recycle-retired-dirty-page (page &optional exclusive-p)
  "Keep a retired page when the pool has room and no reader can hold it.
EXCLUSIVE-P requires a private vector, either an unpublished page or
a staging buffer whose bytes have already reached spill storage."
  (let ((pool *wal-dirty-page-recycle-pool*))
    (when (and pool (< (fill-pointer pool) (array-total-size pool))
               (or exclusive-p (not (buf-page-borrowed-p page))))
      (vector-push page pool)))
  (values))

(defstruct wal-insert-spill-buffer
  relfilenode
  reference
  page)

(defvar *wal-insert-spill-buffer* nil
  "Private last spilled heap page for an INSERT SELECT target.")

(defun wal-transfer-dirty-slot (spool slot bytes operation &optional (start 0))
  "Transfer one dirty page in its owner's accounting domain.
Slot reuse incurs no growth charge. Use positional I/O throughout this spool
so a page can go directly into a WAL payload without resetting a stream cursor."
  (call-with-wal-spool-owner
   spool
   (lambda ()
     (let ((write-p (ecase operation
                      (:read nil)
                      (:rewrite t)
                      (:extend (query-temp-account-space (logical-spool-path spool) +blcksz+) t))))
       (unless (= +blcksz+ (port-transfer-file-bytes (sb-sys:fd-stream-fd (logical-spool-stream spool))
                                                     bytes +blcksz+ (* slot +blcksz+) write-p start))
         (error "truncated dirty page scratch"))))))

(defun wal-dirty-close-empty-store ()
  "Release scratch after the last shared, private or pending reference disappears.
Scratch can span publications. Keep the store until its spool cleanup resolves,
so a closed spool is retried before a new store can be used."
  (sb-sys:without-interrupts
    (when (and *wal-dirty-store*
               (zerop (wal-dirty-store-resident *wal-dirty-store*))
               (zerop (wal-dirty-store-disk-refs *wal-dirty-store*)))
      (handler-case
          (let ((spool (wal-dirty-store-spool *wal-dirty-store*)))
            (when spool
              (wal-close-owned-spool spool))
            (setf *wal-dirty-store* nil))
        (error (condition) (error 'wal-dirty-store-error :cause condition)))))
  (values))

(defun wal-dirty-new-reference (key page &optional recycling-mode (certified-zero-gap 0) redo-source)
  "Own PAGE in memory or an immutable scratch slot before publishing it.
T copies the workspace for a resident reference. :RECYCLE transfers a page
directly and permits recycling. NIL transfers it without recycling."
  (unless (= (length page) +blcksz+)
    (error 'wal-dirty-store-error :cause "invalid dirty page size"))
  (sb-sys:without-interrupts
    (when (and *wal-dirty-store*
               (wal-dirty-store-spool *wal-dirty-store*)
               (logical-spool-closed-p (wal-dirty-store-spool *wal-dirty-store*)))
      (wal-dirty-close-empty-store))
    (let ((store (or *wal-dirty-store* (setf *wal-dirty-store* (make-wal-dirty-store)))))
      ;; Keep room for visibility pages while old and replacement versions
      ;; coexist in a page batch. Small budgets reserve proportionally less.
      (if (< (wal-dirty-store-resident store)
             (- *wal-dirty-resident-limit-pages*
                (if (eq (second key) :visibility)
                    0
                    (min +wal-dirty-visibility-reserve-pages+
                         (floor *wal-dirty-resident-limit-pages* 8)))))
          (let ((resident (if (and recycling-mode (not (eq recycling-mode :recycle)))
                              (wal-copy-reusable-dirty-page page)
                              page)))
            (incf (wal-dirty-store-resident store))
            (make-wal-dirty-reference :store store :key key :backing resident :redo-source redo-source
                                      :checksum (when (wal-heap-claim-p redo-source) (wal-dirty-checksum key resident))
                                      :certified-zero-gap certified-zero-gap
                                      :recyclable-p (not (null recycling-mode))))
          (handler-case
              (let* ((spool (wal-dirty-ensure-spool store))
                     (free (wal-dirty-store-free-slots store))
                     (slot (if free (pop (wal-dirty-store-free-slots store))
                               (prog1 (wal-dirty-store-next-slot store)
                                 (incf (wal-dirty-store-next-slot store)))))
                     (checksum (wal-dirty-checksum key page)))
                (wal-transfer-dirty-slot spool slot page (if free :rewrite :extend))
                (incf (wal-dirty-store-disk-refs store))
                (let ((reference (make-wal-dirty-reference :store store :key key :backing slot :checksum checksum
                                                           :redo-source redo-source
                                                           :certified-zero-gap certified-zero-gap))
                      (buffer *wal-insert-spill-buffer*))
                  (when (eq recycling-mode :recycle)
                    (if (and buffer (eq (second key) :main)
                             (eql (first key) (wal-insert-spill-buffer-relfilenode buffer)))
                        (progn
                          (when (wal-insert-spill-buffer-page buffer)
                            (wal-recycle-retired-dirty-page (wal-insert-spill-buffer-page buffer) t))
                          (setf (wal-insert-spill-buffer-reference buffer) reference
                                (wal-insert-spill-buffer-page buffer) page))
                        (wal-recycle-retired-dirty-page page t)))
                  reference))
            (error (condition) (error 'wal-dirty-store-error :cause condition)))))))

(defun wal-dirty-fill-spilled-page (key reference destination start)
  "Read and validate the spill slot directly into a private destination span."
  (handler-case
      (let ((spool (wal-dirty-store-spool (wal-dirty-reference-store reference))))
        (wal-transfer-dirty-slot spool (wal-dirty-reference-slot reference) destination :read start)
        (unless (= (wal-dirty-checksum key destination start) (wal-dirty-reference-checksum reference))
          (error "dirty page scratch checksum mismatch"))
        destination)
    (error (condition) (error 'wal-dirty-store-error :cause condition))))

(defun wal-dirty-read-reference (key reference &optional reuse-retired-page-p scratch)
  "Read a validated transient page without retaining another resident copy.
SCRATCH is an optional private page for spilled bytes. Without it,
REUSE-RETIRED-PAGE-P lets an owned read take a buffer from the pool."
  (if (not (wal-dirty-reference-p reference))
      reference
      (progn
        (unless (equal key (wal-dirty-reference-key reference))
          (error 'wal-dirty-store-error :cause "scratch page key mismatch"))
        (or (wal-dirty-reference-page reference)
            (wal-dirty-fill-spilled-page
             key reference (or scratch (and reuse-retired-page-p (wal-take-recycled-dirty-page))
                               (make-page))
             0)))))

(defun wal-dirty-release-reference (reference)
  "Release REFERENCE. Shared reusable copies retire under the WAL lock."
  (when (wal-dirty-reference-p reference)
    (let ((store (wal-dirty-reference-store reference))
          (page (wal-dirty-reference-page reference)))
      (if page
          (progn
            (decf (wal-dirty-store-resident store))
            (when (wal-dirty-reference-recyclable-p reference)
              (wal-recycle-retired-dirty-page page)))
          (progn
            (decf (wal-dirty-store-disk-refs store))
            (push (wal-dirty-reference-slot reference) (wal-dirty-store-free-slots store))))))
  (values))
