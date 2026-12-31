;;;; Compact ordinary INSERTs. A page edit always names a full WAL image.
(in-package #:pg)

(defconstant +wal-insert-growth-limit+ (floor +blcksz+ 4)
  "Bound any one page's cumulative tuple and line pointer growth.")

(defstruct wal-insert-base
  node block lower upper pointer-crc tuple-crc
  ;; END never advances for a compact record. LATEST proves continuity
  ;; of the writer's private page, but redo never follows it.
  end latest terminal (reuses 0))

(defun wal-insert-index (table node block)
  (mod (+ (* 131 node) block) (length table)))

(defun wal-insert-page (write key)
  "Return a resident slotted page with exactly one row writer.
Exclude sparse heap claims, spills and all non-main forks. A zero stamp
can seed a new base but can never authorize a compact record."
  (let* ((ref (gethash key *wal-page-cache*))
         (page (and (eq (second key) :main) (wal-dirty-reference-p ref)
                    (integerp (wal-dirty-reference-redo-source ref))
                    (wal-dirty-reference-page ref))))
    (when (and page (wal-claim-writer-p key (wal-claim-write-xid write))
               (slotted-page-bounds-p (page-lower page) (page-upper page) (page-u16 page +pd-special-off+))
               (zerop (page-u64 page +pd-lsn-off+)) (zerop (page-u16 page +pd-checksum-off+)))
      (values page (wal-dirty-reference-insert-base-lsn ref)))))

(defun wal-new-insert-bases (keys end)
  "Fingerprint the unmodified ranges of the resident pages just logged in full.
The page stamp is outside both ranges. The sealed record's own CRC and
completion are checked separately when looking up a predecessor."
  (loop for key in keys
        for page = (wal-dirty-reference-page (gethash key *wal-page-cache*))
        for lower = (page-lower page)
        for upper = (page-upper page)
        collect (make-wal-insert-base
                 :node (first key) :block (third key) :end end :lower lower :upper upper
                 :pointer-crc (wal-crc32 page +size-of-page-header+ lower)
                 :tuple-crc (wal-crc32 page upper +blcksz+))))

(defun wal-publish-insert-bases (write bases terminal)
  "Advance the hints only after publishing this ordinary commit under the WAL lock."
  (let ((table (wal-claim-directory-inserts (wal-claim-write-directory write))))
    (dolist (base (cdr bases))
      (let ((index (wal-insert-index table (wal-insert-base-node base) (wal-insert-base-block base))))
        (unless (= (wal-insert-base-end base) (car bases))
          (incf (wal-insert-base-reuses base)))
        (setf (wal-insert-base-latest base) (car bases)
              (wal-insert-base-terminal base) terminal
              (aref table index) base)))))

(defun wal-insert-bytes (base page)
  "Return the edit size and start of the literal line pointers.
An ordered insert usually extends both sides of the gap. A B-tree
insertion within the old key range can reorder the entire pointer array.
In that case log all pointers and retain only the verified tuple suffix."
  (let* ((lower (page-lower page)) (upper (page-upper page))
                                   (old-lower (wal-insert-base-lower base)) (old-upper (wal-insert-base-upper base))
                                   (growth (+ (- lower old-lower) (- old-upper upper))))
    (when (and (< old-lower lower) (< upper old-upper)
               (<= growth +wal-insert-growth-limit+)
               (= (wal-insert-base-tuple-crc base) (wal-crc32 page old-upper +blcksz+))
               (wal-page-gap-zero-p page lower upper))
      (let* ((cut (cond ((= (wal-insert-base-pointer-crc base)
                            (wal-crc32 page +size-of-page-header+ old-lower))
                         old-lower)
                        ((= (aref page +pd-flags-off+) +btree-page-leaf+)
                         +size-of-page-header+)))
             (size (and cut (wal-insert-layout 0 cut lower upper old-upper))))
        (when (and size (< size +blcksz+))
          ;; For steady inserts we have repeated about REUSES * GROWTH / 2
          ;; bytes. Compare with the occupied bytes of the base. One rebase
          ;; refreshes all pages, so the caller sums across the record.
          (values size cut (- (* growth (wal-insert-base-reuses base))
                              (* 2 (+ old-lower (- +blcksz+ old-upper))))))))))

(defun wal-insert-source (write key page stamp)
  "Prove the last applied version and the independently retained full ancestor."
  (let* ((directory (wal-claim-write-directory write))
         (table (wal-claim-directory-inserts directory))
         (node (first key)) (block (third key))
         (base (aref table (wal-insert-index table node block))))
    (when (and base (= node (wal-insert-base-node base)) (= block (wal-insert-base-block base))
               (plusp stamp) (= stamp (wal-insert-base-latest base))
               (<= (wal-insert-base-terminal base) *wal-durable-lsn* (wal-claim-write-start write)))
      (multiple-value-bind (anchor crc)
          (wal-full-image-identity (wal-claim-directory-records directory) node block (wal-insert-base-end base))
        (when anchor
          (multiple-value-bind (size cut cost) (wal-insert-bytes base page)
            (when size (values base size anchor crc cut cost))))))))

(defun wal-encode-page-insert (bytes at key page base anchor crc cut)
  "Write both identities, the new header and only the spans that grew."
  (wal-encode-row-edit-header bytes at (first key) (third key)
                              (wal-claim-anchor-batch anchor) (wal-claim-anchor-start anchor)
                              (wal-claim-anchor-end anchor) crc (wal-dirty-checksum key page))
  (let* ((old-upper (wal-insert-base-upper base))
         (lower (page-lower page)) (upper (page-upper page)))
    (multiple-value-bind (end data tuples) (wal-insert-layout at cut lower upper old-upper)
      (wal-set-u16 bytes (+ at 40) cut)
      (wal-set-u16 bytes (+ at 42) old-upper)
      (replace bytes page :start1 (+ at +wal-insert-page-header+) :start2 +pd-flags-off+ :end2 +size-of-page-header+)
      (replace bytes page :start1 data :start2 cut :end2 lower)
      (replace bytes page :start1 tuples :start2 upper :end2 old-upper)
      end)))

(defun wal-insert-record-buffer (write count)
  "Borrow space for one small transaction under *WAL-LOCK*.
Reserve at most one full image per page, including its identity and
one contributor. Unlike a staged spool event, these bytes can be
overwritten as soon as WAL-APPEND-RECORD returns."
  (assert (<= 1 count +wal-transaction-images-per-record+))
  (let* ((directory (wal-claim-write-directory write))
         (buffer (wal-claim-directory-insert-buffer directory))
         (capacity (+ +wal-header-size+ 4 (* count (+ 12 +blcksz+ 4 8)))))
    (if (>= (length buffer) capacity)
        buffer
        (setf (wal-claim-directory-insert-buffer directory)
              (make-array capacity :element-type '(unsigned-byte 8))))))

(defun wal-plan-insert-record (write keys)
  "Encode one ordinary transaction chunk in borrowed storage.
Return its buffer, bases and used length, or NIL and :FULL when a
complete set of pages can seed future insertions. Mixed edits use the
existing paths. Do not retain any partially encoded record on fallback."
  (let ((at (+ +wal-header-size+ +wal-claim-record-header+))
        (count (length keys)) (bytes nil) (sources nil) (full-p nil) (cost 0))
    (dolist (key keys)
      (multiple-value-bind (page stamp) (wal-insert-page write key)
        (unless page (return-from wal-plan-insert-record nil))
        (unless full-p
          (multiple-value-bind (base amount anchor crc cut balance) (wal-insert-source write key page stamp)
            (if base
                (progn
                  (unless bytes (setf bytes (wal-insert-record-buffer write count)))
                  (let ((end (wal-encode-page-insert bytes at key page base anchor crc cut)))
                    (assert (= end (+ at amount)))
                    (setf at end))
                  (incf cost balance)
                  (push base sources))
                (setf full-p t))))))
    (if (or full-p (plusp cost))
        (values nil :full)
        (progn
          (wal-set-u32 bytes +wal-header-size+ count)
          (wal-set-u64 bytes (+ +wal-header-size+ 4) (wal-claim-write-xid write))
          (values bytes sources at)))))

(defun wal-insert-image-gap (page)
  "Check the unused bytes of an eligible slotted INSERT page before omitting them."
  (let* ((lower (page-lower page)) (upper (page-upper page)) (gap (- upper lower)))
    (if (and (> gap 4) (wal-page-gap-zero-p page lower upper)) gap 0)))

(defun wal-pack-insert-images (bytes event gaps)
  "Copy a stamped record into borrowed WAL storage, skipping verified zero gaps.
Keep the local event full-sized for recycling, preflight and anchor CRCs.
The maintenance encoder builds variable-sized spool events instead."
  (let ((from +wal-primary-page-spool-prefix-size+) (to +wal-header-size+))
    (wal-map-stamped-primary-page-spans
     event from
     (lambda (start end)
       (let ((gap (pop gaps)))
         (when (plusp gap)
           ;; Keep all intervening bytes, including contributors and the
           ;; node/fork/block identity immediately before the page.
           (replace bytes event :start1 to :start2 from :end2 start)
           (incf to (- start from))
           (assert (zerop (wal-u32 bytes (- to 8))))
           (wal-set-u32 bytes (- to 8) +wal-page-image-gap-flag+)
           (assert (= gap (- (page-u16 event (+ start +pd-upper-off+))
                             (page-u16 event (+ start +pd-lower-off+)))))
           (setf to (wal-copy-page-without-gap bytes to event start
                                               (page-u16 event (+ start +pd-lower-off+)) gap)
                 from end)))))
    (assert (null gaps))
    (replace bytes event :start1 to :start2 from)
    (+ to (- (length event) from))))

(defun wal-append-insert-pages (keys spool write record length)
  "Append one bounded INSERT record and stage its full stamped pages.
An edit needs a complete local event even though the WAL payload is
smaller. Use the same event for a full rebase to avoid a new spool
allocation at every gap size. Never put the borrowed buffer into SPOOL."
  (let* ((image-bytes (loop for key in keys sum (wal-primary-page-key-image-size key)))
         (prefix +wal-primary-page-spool-prefix-size+)
         (full-size (+ prefix 4 image-bytes))
         ;; Under the WAL lock staging can only change the stamp,
         ;; which precedes every verified gap.
         (gaps (when (and (not record) *wal-certified-page-gaps-p*)
                 (loop for key in keys
                       for page = (wal-dirty-reference-page (gethash key *wal-page-cache*))
                       collect (wal-insert-image-gap page))))
         (savings (loop for gap in gaps when (plusp gap) sum (- gap 4)))
         (size (or length (- full-size savings)))
         (start (wal-next-record-start size))
         (lsn (+ start size))
         (pool (wal-transaction-buffers-events (wal-transaction-buffers-under-lock)))
         (event (wal-encode-primary-page-images
                 keys image-bytes lsn prefix (wal-take-recycled-page-event pool full-size)))
         (wire (cond (record)
                     ((zerop savings) event)
                     (t (let ((bytes (wal-insert-record-buffer write (length keys))))
                          (unless (= size (wal-pack-insert-images bytes event gaps))
                            (error "WAL insert image length changed while packing"))
                          bytes))))
         (type (if record +wal-record-page-inserts+ +wal-record-pages+))
         ;; The raw spool cannot detect a change to the borrowed wire
         ;; buffer. Bind the entire encoding, including contributors, to
         ;; what the writer seals. Validate packed image geometry too.
         (planned-crc (unless (eq wire event)
                        (wal-put-record-header wire type 0 start size)
                        (wal-crc32 wire 0 size))))
    (multiple-value-bind (end crc)
        (wal-append-record type 0 wire +wal-header-size+ size t)
      (unless (= end lsn) (error "WAL insert page LSN changed while appending"))
      (when (plusp savings)
        (wal-read-page-image-record wire end +wal-header-size+ :validate nil nil size))
      (when (and planned-crc (/= planned-crc crc))
        (error "WAL insert record changed while appending"))
      (unless record (wal-note-claim-anchor write keys start end event))
      (wal-stage-primary-page-event spool event (when (eq wire event) start) end (when (eq wire event) crc) t nil))))

(defun wal-append-transaction-pages (keys spool write split-p)
  "Only small, single-writer transactions may publish one insert record.
Large transactions, splits, resets and mixed edits keep their existing paths."
  (multiple-value-bind (record bases length)
      (when (and keys write (not split-p) (wal-claim-write-xid write)
                 (<= (length keys) +wal-transaction-images-per-record+))
        (wal-plan-insert-record write keys))
    (cond (bases
           (wal-append-insert-pages keys spool write record length)
           (cons *wal-end-lsn* (if record bases (wal-new-insert-bases keys *wal-end-lsn*))))
          (t (wal-primary-append-pages keys spool :transaction-p t :claim-write write)
             nil))))
