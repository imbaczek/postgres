;;;; Sparse WAL records for heap tuple deletion and update links.
(in-package #:pg)

;; As in heap_xlog_delete, redo changes specific header fields. Our redo
;; must also be able to replace a lost or torn home page. Reconstruct the
;; page from a retained, completed WAL image and verify the whole result.
(defconstant +wal-claim-record-header+ 12) ; page count, writer FullXID
(defconstant +wal-claim-page-header+ 42) ; node, block, three LSNs, two CRCs, count
(defconstant +wal-insert-page-header+ 44
  "Node, block, three LSNs, two CRCs and the starts of literal pointers and retained tuples.")

(defconstant +wal-insert-page-prefix+ (+ +wal-insert-page-header+ (- +size-of-page-header+ +pd-flags-off+))
  "Fixed fields plus the new page header, omitting the normalized stamp.")
(defconstant +wal-claim-slot-size+ 12) ; slot, cid, ctid
(defconstant +wal-claim-slot-limit+ 32)

(defstruct wal-heap-claim
  ;; The bounded slot payload is filled from the edited page before we
  ;; give up ownership. It never keeps the page or an executor list alive.
  (end 0 :type (unsigned-byte 64) :read-only t)
  (crc 0 :type (unsigned-byte 32) :read-only t)
  (edits nil :read-only t))

(defun wal-unclaimed-heap-tuple-p (page offset xid)
  "Does a validated tuple header permit the narrow claim edit?"
  (and (zerop (page-u32 page (+ offset +heap-tuple-xmax-off+)))
       (/= (ldb (byte 32 0) xid) (page-u32 page (+ offset +heap-tuple-xmin-off+)))
       (not (logtest +heap-combo-cid+ (page-u16 page (+ offset +heap-tuple-infomask-off+))))))

(defun wal-prepare-heap-claim (page items xid)
  "Recognize a single ordered edit of previously unclaimed tuples.
Own inserts can require a combo CID and an infomask edit. Leave those,
unstamped dirty pages and repeated or unordered edits to full images."
  (let ((end (page-u64 page +pd-lsn-off+)))
    (when (and (plusp end) items (<= (length items) +wal-claim-slot-limit+)
               (loop with previous = 0
                     for (slot . offset) in items
                     always (and (< previous slot)
                                 (wal-unclaimed-heap-tuple-p page offset xid)
                                 (setf previous slot))))
      (make-wal-heap-claim :end end :crc (wal-crc32 page)
                           :edits (make-array (* +wal-claim-slot-size+ (length items))
                                              :element-type '(unsigned-byte 8))))))

(defun wal-claim-encoded-size (claim)
  (+ +wal-claim-page-header+ (length (wal-heap-claim-edits claim))))

(defun wal-finish-heap-claim (claim page items)
  "Copy the final CIDs and successor TIDs while PAGE is still private."
  (let ((bytes (wal-heap-claim-edits claim)))
    (loop for (slot . offset) in items for at from 0 by +wal-claim-slot-size+
          do (wal-set-u16 bytes at slot)
             (replace bytes page :start1 (+ at 2) :start2 (+ offset +heap-tuple-cid-off+)
                                 :end2 (+ offset +heap-tuple-natts-off+))))
  claim)

(defun wal-encode-row-edit-header (bytes at node block batch start end source-crc result-crc)
  "Bind an ordinary page edit to one exact full record and both page identities."
  (wal-set-u32 bytes at node)
  (wal-set-u32 bytes (+ at 4) block)
  (wal-set-u64 bytes (+ at 8) batch)
  (wal-set-u64 bytes (+ at 16) start)
  (wal-set-u64 bytes (+ at 24) end)
  (wal-set-u32 bytes (+ at 32) source-crc)
  (wal-set-u32 bytes (+ at 36) result-crc))

(defun wal-encode-heap-claim (bytes at node block batch start claim result-crc)
  "Encode the sparse edits and the location-bound checksum of the dirty page."
  (wal-encode-row-edit-header bytes at node block batch start
                              (wal-heap-claim-end claim) (wal-heap-claim-crc claim) result-crc)
  (let ((edits (wal-heap-claim-edits claim)))
    (wal-set-u16 bytes (+ at 40) (truncate (length edits) +wal-claim-slot-size+))
    (replace bytes edits :start1 (+ at +wal-claim-page-header+))
    (+ at +wal-claim-page-header+ (length edits))))

(defun wal-claim-base-page (reader node block bytes at)
  (let* ((end (wal-u64 bytes (+ at 24)))
         (image (funcall reader (wal-u64 bytes (+ at 8)) (wal-u64 bytes (+ at 16)) end node :main block))
         (page (and image (wal-page-image-page image))))
    (unless (and page (= (wal-page-image-relfilenode image) node)
                 (eq (wal-page-image-fork image) :main) (= (wal-page-image-block image) block)
                 (typep page '(simple-array (unsigned-byte 8) (#.+blcksz+)))
                 (= (page-u64 page +pd-lsn-off+) end)
                 (= (wal-u32 bytes (+ at 32)) (wal-crc32 page))
                 (wal-verify-page page node block)
                 (<= +size-of-page-header+ (page-lower page) (page-upper page) +blcksz+)
                 (zerop (mod (- (page-lower page) +size-of-page-header+) +size-of-item-id+)))
      (error "invalid predecessor for WAL row edit"))
    (copy-seq page)))

(defun wal-redo-heap-claim-slot (page slot bytes at xid)
  (unless (<= slot (page-lp-count page)) (error "missing WAL heap claim slot"))
  (multiple-value-bind (offset flags size) (page-get-lp page slot)
    (unless (and (= flags +lp-normal+) (wal-heap-tuple-bounds-p page offset size)
                 (<= +size-of-heap-tuple-header+ (aref page (+ offset +heap-tuple-hoff-off+)) size)
                 (wal-unclaimed-heap-tuple-p page offset xid))
      (error "invalid tuple in WAL heap claim"))
    (page-set-u32 page (+ offset +heap-tuple-xmax-off+) (ldb (byte 32 0) xid))
    (replace page bytes :start1 (+ offset +heap-tuple-cid-off+) :start2 (+ at 2)
                        :end2 (+ at +wal-claim-slot-size+))))

(defun wal-read-claim-slots (bytes at page xid)
  "Check ordered DELETE or UPDATE edits, applying them to a private PAGE if supplied."
  (let* ((count (wal-u16 bytes (+ at 40)))
         (first (+ at +wal-claim-page-header+))
         (end (+ first (* count +wal-claim-slot-size+)))
         (previous 0))
    (unless (and (<= 1 count +wal-claim-slot-limit+) (<= end (length bytes)))
      (error "invalid WAL heap claim page"))
    (loop for pos from first below end by +wal-claim-slot-size+
          for slot = (wal-u16 bytes pos)
          do (unless (and (< previous slot) (plusp (wal-u16 bytes (+ pos 10))))
               (error "invalid WAL heap claim slot or successor"))
             (setf previous slot)
             (when page (wal-redo-heap-claim-slot page slot bytes pos xid)))
    end))

(defun wal-insert-layout (at cut lower upper old-upper)
  "Return the end, pointer start and tuple start of a cumulative row edit.
The omitted region in the page is always [LOWER, UPPER). Both codecs
use these offsets after checking the field widths of the fixed prefix."
  (let* ((data (+ at +wal-insert-page-prefix+))
         (tuples (+ data (- lower cut))))
    (values (+ tuples (- old-upper upper)) data tuples)))

(defun wal-read-page-insert (bytes at page)
  "Check a cumulative insert and rebuild it directly from the full image.
A leaf may replace all pointers while keeping its tuple suffix. Never depend on
an intermediate edit or read from the home page during recovery."
  (let* ((header (- (+ at +wal-insert-page-header+) +pd-flags-off+))
         (cut (wal-u16 bytes (+ at 40)))
         (old-upper (wal-u16 bytes (+ at 42)))
         (lower (page-u16 bytes (+ header +pd-lower-off+)))
         (upper (page-u16 bytes (+ header +pd-upper-off+))))
    (multiple-value-bind (end data tuples) (wal-insert-layout at cut lower upper old-upper)
      (unless (and (slotted-page-bounds-p cut old-upper +blcksz+)
                   (slotted-page-bounds-p lower upper (page-u16 bytes (+ header +pd-special-off+)))
                   (< cut lower) (< upper old-upper) (<= end (length bytes))
                   (< (- end at) +blcksz+))
        (error "invalid WAL insert page geometry"))
      (when page
        (unless (and (< (page-lower page) lower) (= old-upper (page-upper page))
                     (or (= cut (page-lower page))
                         (and (= cut +size-of-page-header+)
                              (= (aref bytes (+ header +pd-flags-off+)) +btree-page-leaf+)))
                     (= +blcksz+ (page-u16 page +pd-special-off+)))
          (error "WAL insert disagrees with predecessor bounds"))
        (replace page bytes :start1 +pd-flags-off+ :start2 (+ header +pd-flags-off+) :end2 data)
        (replace page bytes :start1 cut :start2 data :end2 tuples)
        (fill page 0 :start lower :end upper)
        (replace page bytes :start1 upper :start2 tuples :end2 end))
      end)))

(defun wal-row-edit-record-p (record)
  (let ((type (wal-record-type record)))
    (or (eql type +wal-record-heap-claims+) (eql type +wal-record-page-inserts+))))

(defun wal-read-row-edits (record &optional reader)
  "Validate a whole record and return its entries and writer FullXID.
A redo reader supplies authorized predecessor images. :LOCATIONS returns
changed page identities and result checksums. Logical readers may start
after the full image, so NIL checks the complete wire format only."
  (let* ((bytes (wal-record-payload record))
         (limit (length bytes))
         (at +wal-claim-record-header+)
         (inserts (= (wal-record-type record) +wal-record-page-inserts+))
         (minimum (if inserts +wal-insert-page-prefix+ +wal-claim-page-header+))
         (entries nil) (last-node 0) (last-block 0))
    (unless (and (wal-row-edit-record-p record) (eql (wal-record-xid record) 0) (>= limit at)
                 (<= 1 (wal-u32 bytes 0) +wal-max-page-images-per-record+)
                 (wal-normal-transaction-xid-p (wal-u64 bytes 4)))
      (error "invalid WAL row edit header"))
    (let ((xid (wal-u64 bytes 4)))
      (dotimes (index (wal-u32 bytes 0))
        (unless (<= (+ at minimum) limit)
          (error "truncated WAL row edit"))
        (let ((node (wal-u32 bytes at)) (block (wal-u32 bytes (+ at 4))))
          (unless (and (plusp node) (or (> node last-node) (and (= node last-node) (> block last-block)))
                       (< (wal-u64 bytes (+ at 8)) (wal-u64 bytes (+ at 16))
                          (wal-u64 bytes (+ at 24)) (wal-record-start record)))
            (error "invalid WAL row edit page"))
          (let* ((page (when (and reader (not (eq reader :locations)))
                         (wal-claim-base-page reader node block bytes at)))
                 (end (if inserts (wal-read-page-insert bytes at page)
                          (wal-read-claim-slots bytes at page xid))))
            (cond (page
                   (unless (= (wal-u32 bytes (+ at 36))
                              (wal-dirty-checksum (list node :main block) (wal-clear-page-stamp page)))
                     (error "WAL row edit reconstruction mismatch"))
                   (wal-stamp-page page (wal-record-end record) node block)
                   (push (make-wal-page-image :relfilenode node :block block :page page
                                              :xids (list xid) :provenance :row)
                         entries))
                  ((eq reader :locations) (push (list node block :main (wal-u32 bytes (+ at 36))) entries)))
            (setf last-node node last-block block at end))))
      (unless (= at limit) (error "trailing bytes in WAL row edit"))
      (values (nreverse entries) xid))))

(defun wal-page-contributor-record-p (record)
  (or (= (wal-record-type record) +wal-record-pages+) (wal-row-edit-record-p record)))

(defun wal-compact-page-record-p (record)
  (or (= (wal-record-type record) +wal-record-vacuum-pages+) (wal-row-edit-record-p record)))

(defun wal-page-record-p (record)
  "Include maintenance changes even when they have no contributing XID."
  (or (= (wal-record-type record) +wal-record-pages+) (wal-compact-page-record-p record)))

(defun wal-map-page-contributor-xids (record function)
  "Report each writer after checking the whole record, without copying pages."
  (if (wal-row-edit-record-p record)
      (funcall function (nth-value 1 (wal-read-row-edits record)))
      (let ((payload (wal-record-payload record)))
        (loop for (nil begin end) in (wal-read-page-image-record payload (wal-record-end record) 0 :anchor-locations)
              do (loop for offset from begin below end by 8
                       do (funcall function (wal-u64 payload offset)))))))
