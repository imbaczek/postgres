;;;; Native WAL page-image payloads and location-bound page checksums.
(in-package #:pg)

(defstruct wal-page-image
  ;; XIDS lists actual writer FullXIDs, excluding internal markers 0 and 1.
  ;; Provenance describes the whole image: :unknown, :row, or :maintenance.
  relfilenode (fork :main) block page (xids '()) (provenance :unknown))

(defun wal-page-fork-id (fork)
  (case fork
    (:main 0)
    (:visibility 1)
    (otherwise (error "unknown relation fork ~a" fork))))

(defun wal-page-fork-from-id (fork-id)
  (case fork-id
    (0 :main)
    (1 :visibility)
    (otherwise (error "unknown WAL relation fork id ~a" fork-id))))

(declaim (inline wal-compact-gap-fits-page-p))

(defun wal-compact-gap-fits-page-p (lower count)
  (and (plusp count)
       (<= +size-of-page-header+ lower (+ lower count) +blcksz+)))

(declaim (inline wal-restore-heap-image-gap-at))

(defun wal-restore-heap-image-gap-at (page destination payload start end lower count zero-gap-p)
  "Restore an encoded gap image at DESTINATION in a private page buffer or slab.
ZERO-GAP-P asserts that the destination range already contains only zeros."
  (declare (type (simple-array (unsigned-byte 8) (*)) page payload)
           (type fixnum destination start end lower count))
  (let ((upper (+ lower count)))
    (unless (and (<= 0 destination (+ destination +blcksz+) (length page))
                 (not (eq page payload))
                 (<= 0 start end (length payload))
                 (wal-compact-gap-fits-page-p lower count)
                 (= (- end start) (- +blcksz+ count)))
      (error "invalid WAL heap image gap"))
    (replace page payload :start1 destination :start2 start :end2 (+ start lower))
    (unless zero-gap-p
      (fill page 0 :start (+ destination lower) :end (+ destination upper)))
    (replace page payload :start1 (+ destination upper) :start2 (+ start lower) :end2 end)
    page))

(defun wal-restore-heap-image-gap (page payload start end lower count)
  "Restore an omitted gap into PAGE from a disjoint, bounded payload span."
  (declare (type (simple-array (unsigned-byte 8) (*)) page payload))
  (unless (= (length page) +blcksz+)
    (error "invalid WAL heap image gap"))
  (wal-restore-heap-image-gap-at page 0 payload start end lower count nil))

(defun wal-page-identity-crc-seed (table relfilenode block fork include-fork-p)
  "Apply the little-endian location prefix and return the uninverted CRC."
  (declare (type (simple-array (unsigned-byte 32) (256)) table))
  (let ((crc #xffffffff))
    (declare (type (unsigned-byte 32) crc))
    (flet ((word (value)
             (dotimes (index 4)
               (setf crc (logxor (ash crc -8)
                                 (aref table (logand #xff (logxor crc (ldb (byte 8 (* 8 index)) value)))))))))
      (word relfilenode)
      (when include-fork-p (word (wal-page-fork-id fork)))
      (word block))
    crc))

(defconstant +wal-encoded-gap-crc-minimum+ (- +blcksz+ 128))

(declaim (inline wal-crc32-advance-zeros wal-crc32-checksum-field))

(defun wal-crc32-advance-zeros (crc table count)
  (declare (type (unsigned-byte 32) crc)
           (type (simple-array (unsigned-byte 32) (256)) table)
           (type fixnum count))
  (dotimes (index count crc)
    (setf crc (logxor (ash crc -8) (aref table (logand crc #xff))))))

(defun wal-crc32-checksum-field (crc)
  (let ((checksum (logand crc #xffff)))
    (if (<= checksum 3) (+ checksum 4) checksum)))

(defun make-wal-gap-transitions (table first-gap step count)
  "Build CRC transitions for FIRST-GAP + INDEX * STEP omitted zero bytes.
A transition is linear in its raw CRC state, so four byte lookups and XORs
replace the recurrence over each omitted zero byte."
  (let ((basis (make-array 32 :element-type '(unsigned-byte 32)))
        (transforms (make-array count)))
    (dotimes (bit 32)
      (setf (aref basis bit)
            (wal-crc32-advance-zeros (ash 1 bit) table first-gap)))
    (dotimes (index (length transforms) transforms)
      (let ((transform (make-array 1024 :element-type '(unsigned-byte 32) :initial-element 0)))
        (dotimes (byte 4)
          (let ((base (* byte 256)))
            (dotimes (bit 8)
              (let ((state (aref basis (+ (* byte 8) bit)))
                    (limit (ash 1 bit)))
                (dotimes (value limit)
                  (setf (aref transform (+ base limit value))
                        (logxor state (aref transform (+ base value)))))))))
        (setf (svref transforms index) transform))
      (dotimes (bit 32)
        (setf (aref basis bit) (wal-crc32-advance-zeros (aref basis bit) table step))))))

(defparameter *wal-encoded-gap-crc*
  (let ((table (make-wal-crc32-table)))
    (cons table (make-wal-gap-transitions
                 table +wal-encoded-gap-crc-minimum+ 4
                 (1+ (floor (- +blcksz+ +size-of-page-header+
                               +wal-encoded-gap-crc-minimum+) 4)))))
  "The captured canonical CRC table and the zero-gap transforms derived from it.")

(defun wal-encoded-gap-crc-table ()
  "Return the active table if the precomputed zero transitions apply to it."
  (let ((table *wal-crc32-table*))
    (when (and (typep table '(simple-array (unsigned-byte 32) (256)))
               (wal-crc32c-table-matches-p table (car *wal-encoded-gap-crc*)))
      table)))

(declaim (inline wal-large-encoded-gap-p))

(defun wal-large-encoded-gap-p (gap)
  (and (<= +wal-encoded-gap-crc-minimum+ gap (- +blcksz+ +size-of-page-header+))
       (zerop (logand gap 3))))

(defun make-wal-split-gap-transitions ()
  (let ((table (car *wal-encoded-gap-crc*)))
    (cons (make-wal-gap-transitions table 0 4 64)
          (make-wal-gap-transitions table 0 256 (ceiling +wal-encoded-gap-crc-minimum+ 256)))))

(defparameter *wal-split-gap-transitions* (make-wal-split-gap-transitions)
  "Canonical CRC32C zero-byte transitions for medium WAL page gaps.")

(declaim (inline wal-split-encoded-gap-p))

(declaim (inline wal-medium-encoded-gap-p))

(defun wal-medium-encoded-gap-p (gap)
  "Recognize aligned compact gaps in the medium-size range."
  (and (<= 1024 gap (1- +wal-encoded-gap-crc-minimum+))
       (zerop (logand gap 3))))

(defun wal-split-encoded-gap-p (gap)
  (and *wal-split-gap-transitions* (wal-medium-encoded-gap-p gap)))

(declaim (inline wal-apply-gap-transition))
(defun wal-apply-gap-transition (transform crc)
  (declare (type (simple-array (unsigned-byte 32) (1024)) transform)
           (type (unsigned-byte 32) crc))
  (logxor (aref transform (ldb (byte 8 0) crc))
          (aref transform (+ 256 (ldb (byte 8 8) crc)))
          (aref transform (+ 512 (ldb (byte 8 16) crc)))
          (aref transform (+ 768 (ldb (byte 8 24) crc)))))

(defun wal-advance-split-gap (crc gap)
  "Compose the zero-byte transitions for 256*q + 4*r using two small tables."
  (declare (type (unsigned-byte 32) crc)
           (type fixnum gap)
           (optimize (speed 3)))
  (wal-apply-gap-transition
   (svref (cdr *wal-split-gap-transitions*) (ash gap -8))
   (wal-apply-gap-transition (svref (car *wal-split-gap-transitions*) (ldb (byte 6 2) gap)) crc)))

(defun wal-encoded-gap-checksum (payload start end lower gap relfilenode block table)
  "Checksum a compact main-fork image with its omitted bytes treated as zeros.
TABLE must match the canonical CRC32C table and GAP must be eligible for encoded validation."
  (declare (type (simple-array (unsigned-byte 8) (*)) payload)
           (type (simple-array (unsigned-byte 32) (256)) table)
           (type fixnum start end lower gap))
  (let* ((seed (wal-page-identity-crc-seed table relfilenode block :main nil))
         (checksum-start (+ start +pd-checksum-off+))
         (after-checksum (+ checksum-start 2))
         (suffix (+ start lower))
         (crc (logxor #xffffffff (%wal-crc32-octets payload start checksum-start table seed)))
         (prefix-seed (wal-crc32-advance-zeros crc table 2))
         ;; Wider headers retain more item identifiers. Use the same native
         ;; range checksum as the suffix once it amortizes dispatch.
         (prefix-crc (logxor #xffffffff
                             (if (>= (- suffix after-checksum) 32)
                                 (wal-crc32-typed-range payload after-checksum suffix table prefix-seed)
                                 (%wal-crc32-octets payload after-checksum suffix table prefix-seed))))
         (advanced
           (if (< gap +wal-encoded-gap-crc-minimum+)
               (wal-advance-split-gap prefix-crc gap)
               (wal-apply-gap-transition
                (svref (cdr *wal-encoded-gap-crc*)
                       (ash (- gap +wal-encoded-gap-crc-minimum+) -2))
                prefix-crc))))
    (wal-crc32-checksum-field
     (wal-crc32-typed-range payload suffix end table advanced))))

(defun wal-page-crc32 (page relfilenode block fork table start end)
  "Checksum the page at [START, END), treating its stored checksum as zero."
  (let* ((seed (wal-page-identity-crc-seed table relfilenode block fork (not (eq fork :main))))
         (crc (logxor #xffffffff (%wal-crc32-octets page start (+ start +pd-checksum-off+) table seed))))
    (declare (type (unsigned-byte 32) crc))
    (wal-crc32-typed-range page (+ start +pd-checksum-off+ 2) end table
                           (wal-crc32-advance-zeros crc table 2))))

(defun wal-page-checksum (page relfilenode block &optional (fork :main) (start 0) (end (length page)))
  "Return a location-bound nonzero CRC16 for PAGE, reserving legacy values."
  (let* ((table *wal-crc32-table*)
         (crc (if (and (typep page '(simple-array (unsigned-byte 8) (*)))
                       (>= (- end start) (+ +pd-checksum-off+ 2))
                       (typep table '(simple-array (unsigned-byte 32) (256))))
                  (wal-page-crc32 page relfilenode block fork table start end)
                  (let* ((main-p (eq fork :main))
                         (identity-size (if main-p 8 12))
                         (copy (make-array (+ identity-size (- end start))
                                           :element-type '(unsigned-byte 8)
                                           :initial-element 0)))
                    (page-set-u32 copy 0 relfilenode)
                    (unless main-p (page-set-u32 copy 4 (wal-page-fork-id fork)))
                    (page-set-u32 copy (- identity-size 4) block)
                    (replace copy page :start1 identity-size :start2 start :end2 end)
                    (page-set-u16 copy (+ identity-size +pd-checksum-off+) 0)
                    (wal-crc32 copy)))))
    (wal-crc32-checksum-field crc)))

(defun wal-stamp-page (page lsn relfilenode block &optional (fork :main) (start 0) (end (length page)))
  (page-set-u64 page (+ start +pd-lsn-off+) lsn)
  ;; The checksum calculation treats the old checksum bytes as zero.
  (page-set-u16 page (+ start +pd-checksum-off+)
                (wal-page-checksum page relfilenode block fork start end))
  page)

(defun wal-clear-page-stamp (page)
  "Normalize the dirty image before checksumming it, both on primary and in redo."
  (page-set-u64 page +pd-lsn-off+ 0)
  (page-set-u16 page +pd-checksum-off+ 0)
  page)

(defun wal-dirty-checksum (key page &optional (start 0))
  "Bind scratch bytes to the exact relation, fork and block."
  (let ((table *wal-crc32-table*))
    (when (and (typep page '(simple-array (unsigned-byte 8) (*)))
               (<= 0 start (+ start +blcksz+) (length page))
               (typep table '(simple-array (unsigned-byte 32) (256))))
      (return-from wal-dirty-checksum
        (wal-crc32-typed-range page start (+ start +blcksz+) table
                               (wal-page-identity-crc-seed table (first key) (third key) (second key) t)))))
  (let ((bytes (make-array (+ 12 +blcksz+) :element-type '(unsigned-byte 8))))
    (wal-set-u32 bytes 0 (first key))
    (wal-set-u32 bytes 4 (wal-page-fork-id (second key)))
    (wal-set-u32 bytes 8 (third key))
    (replace bytes page :start1 12 :start2 start :end2 (+ start +blcksz+))
    (wal-crc32 bytes)))

(defun wal-verify-page (page relfilenode block &optional (fork :main) (start 0) (end (length page)))
  (let ((lsn (page-u64 page (+ start +pd-lsn-off+)))
        (checksum (page-u16 page (+ start +pd-checksum-off+))))
    (if (zerop lsn)
        ;; Unstamped pages have no WAL LSN or checksum.
        ;; Persisted WAL pages always carry a nonzero LSN and must have a CRC.
        (zerop checksum)
        (= checksum (wal-page-checksum page relfilenode block fork start end)))))

(defun wal-page-image-encoded-size (image)
  (+ 12 +blcksz+ 4 (* 8 (length (wal-page-image-xids image)))))

(defun wal-page-payload-length (images)
  (+ 4 (loop for image in images sum (wal-page-image-encoded-size image))))

(defun wal-put-page-image-fields (payload offset relfilenode fork block xids provenance &optional (page-bytes +blcksz+) (fork-tag (wal-page-fork-id fork)))
  "Encode the identity and contributors around the page bytes and return the next offset.
PROVENANCE :INFER consumes the primary cache's private XID markers instead of writing them."
  (wal-set-u32 payload offset relfilenode)
  (wal-set-u32 payload (+ offset 4) fork-tag)
  (wal-set-u32 payload (+ offset 8) block)
  (let* ((infer-p (eq provenance :infer))
         (xid-count-offset (+ offset 12 page-bytes))
         (xid-offset (+ xid-count-offset 4))
         (count 0))
    (when infer-p (setf provenance :unknown))
    (dolist (xid xids)
      (if (and infer-p (< xid 3))
          (case xid
            (0 (setf provenance :maintenance))
            (1 (when (eq provenance :unknown)
                 (setf provenance :row))))
          (progn
            (when (= count #x3fffffff) (error "too many page contributors"))
            (wal-set-u64 payload xid-offset xid)
            (incf xid-offset 8)
            (incf count))))
    ;; The high two bits encode provenance; 01 is reserved.
    (wal-set-u32 payload xid-count-offset
                 (logior count (ecase provenance
                                 (:unknown 0) (:row #x80000000) (:maintenance #xc0000000))))
    xid-offset))

(defun wal-encode-page-images (images lsn &key borrowed-pages-p (prefix-length 0))
  "Encode IMAGES, stamping borrowed pages only in the output buffer."
  ;; The contributor count uses low 30 bits; high bits encode provenance:
  ;; 00 unknown, 10 row, 11 maintenance. 01 is reserved and rejected.
  (let ((payload (make-array (+ prefix-length (wal-page-payload-length images))
                             :element-type '(unsigned-byte 8)
                             :initial-element 0))
        (offset (+ prefix-length 4)))
    (wal-set-u32 payload prefix-length (length images))
    (dolist (image images)
      (unless borrowed-pages-p
        (wal-stamp-page (wal-page-image-page image) lsn
                        (wal-page-image-relfilenode image)
                        (wal-page-image-block image)
                        (wal-page-image-fork image)))
      (let ((start (+ offset 12)))
        (replace payload (wal-page-image-page image) :start1 start)
        (when borrowed-pages-p
          (wal-stamp-page payload lsn (wal-page-image-relfilenode image)
                          (wal-page-image-block image) (wal-page-image-fork image)
                          start (+ start +blcksz+))))
      (setf offset
            (wal-put-page-image-fields payload offset (wal-page-image-relfilenode image)
                                       (wal-page-image-fork image) (wal-page-image-block image)
                                       (wal-page-image-xids image) (wal-page-image-provenance image))))
    payload))

(defconstant +wal-page-image-gap-flag+ #x80000000
  "Flag in the on-wire fork word for a page image with an omitted zero gap.")

(defconstant +wal-max-page-images-per-record+ 512)

(defconstant +wal-anchor-record-address-limit+ 1024
  "Bound scan-local page record addresses. Larger batches use complete rescans.")

(defconstant +wal-page-image-lz4-flag+ #x40000000
  "Flag for an LZ4 block with an uncompressed page LSN and checksum.")

(defconstant +wal-lz4-page-prefix-size+ 10)

(defvar *wal-lz4-maintenance-mode* nil
  "NIL disables maintenance compression. :ALL or :SPILL enables LZ4.")
(defvar *wal-lz4-compressor-loaded-p* nil)

(defvar *wal-lz4-compressor-lock* (sb-thread:make-mutex :name "experimental WAL LZ4 loader"))

(sb-alien:define-alien-routine ("LZ4_compress_default" %wal-lz4-compress) sb-alien:int
  (source sb-alien:system-area-pointer) (destination sb-alien:system-area-pointer)
  (length sb-alien:int) (capacity sb-alien:int))

(defun wal-ensure-lz4-compressor ()
  "Load the optional encoder on request. WAL replay uses the Lisp decoder."
  (unless *wal-lz4-compressor-loaded-p*
    (sb-thread:with-mutex (*wal-lz4-compressor-lock*)
      (unless *wal-lz4-compressor-loaded-p*
        (handler-case-noninterrupt (sb-alien:load-shared-object "liblz4.so.1")
                                   (condition
                                    (ereport "58030" "could not load experimental WAL LZ4 encoder: ~a" condition)))
        (unless (sb-sys:find-foreign-symbol-address "LZ4_compress_default")
          (ereport "58030" "experimental WAL LZ4 encoder is missing LZ4_compress_default"))
        (setf *wal-lz4-compressor-loaded-p* t)))))

(defun wal-compress-lz4-page-tail (source source-start destination destination-start)
  "Fill a caller-provided span only when the compressed block fits the image budget."
  (sb-sys:with-pinned-objects (source destination)
    (%wal-lz4-compress
     (sb-sys:sap+ (sb-sys:vector-sap source) (+ source-start +wal-lz4-page-prefix-size+))
     (sb-sys:sap+ (sb-sys:vector-sap destination) destination-start)
     (- +blcksz+ +wal-lz4-page-prefix-size+)
     (- +blcksz+ 3 +wal-lz4-page-prefix-size+))))

(defun wal-restore-lz4-page-image (page payload start end)
  "Restore exactly one page from a length-prefixed LZ4 block and its verbatim prefix."
  (declare (type (simple-array (unsigned-byte 8) (*)) page payload)
           (type fixnum start end)
           (optimize (speed 3)))
  (let ((input (+ start 2 +wal-lz4-page-prefix-size+))
        (output +wal-lz4-page-prefix-size+))
    (declare (type fixnum input output))
    (unless (and (< input end) (<= end (length payload))
                 (= (- end input) (page-u16 payload start)))
      (error "invalid LZ4 WAL page image length"))
    (replace page payload :end1 +wal-lz4-page-prefix-size+ :start2 (+ start 2) :end2 input)
    (labels ((read-byte-at-cursor ()
               (when (>= input end) (error "truncated LZ4 WAL page image"))
               (prog1 (aref payload input) (incf input)))
             (sequence-length (base)
               (if (= base 15)
                   (loop for extension = (read-byte-at-cursor)
                         sum extension into total of-type fixnum
                         when (< extension 255) return (+ total 15))
                   base)))
      (loop
        (let* ((token (read-byte-at-cursor))
               (literals (sequence-length (ash token -4))))
          (unless (and (<= (+ input literals) end) (<= (+ output literals) +blcksz+))
            (error "invalid LZ4 WAL page literals"))
          (replace page payload :start1 output :end1 (+ output literals)
                                :start2 input :end2 (+ input literals))
          (incf output literals)
          (incf input literals)
          (when (= input end)
            (unless (and (>= literals 5) (= output +blcksz+))
              (error "short LZ4 WAL page image"))
            (return page))
          (let* ((low (read-byte-at-cursor))
                 (distance (logior low (ash (read-byte-at-cursor) 8)))
                 (length (+ 4 (sequence-length (logand token 15)))))
            (unless (and (<= 1 distance (- output +wal-lz4-page-prefix-size+))
                         (<= output (- +blcksz+ 12))
                         (<= (+ output length) (- +blcksz+ 5)))
              (error "invalid LZ4 WAL page match"))
            (let ((finish (+ output length)))
              (if (= distance 1)
                  (fill page (aref page (1- output)) :start output :end finish)
                  (let* ((origin (- output distance))
                         (copied (min distance length)))
                    (replace page page :start1 output :end1 (+ output copied)
                                       :start2 origin :end2 (+ origin copied))
                    ;; Bytes just copied are valid input for the rest of the match.
                    (loop while (< (+ output copied) finish)
                          for amount = (min copied (- finish output copied))
                          do (replace page page :start1 (+ output copied)
                                                :end1 (+ output copied amount)
                                                :start2 output :end2 (+ output amount))
                             (incf copied amount))))
              (setf output finish))))))))

(defun wal-read-page-image-record (payload lsn start mode &optional scratch page-key)
  "Validate a page record and optionally collect owned images or encoded spans.
With PAGE-KEY, decode only matching images while still validating the full record.
A compact main-fork image carries its zero gap before the remaining spans.
An LZ4 image preserves the stamped prefix outside the compressed block.
The second return value is reusable scratch whose contents are unspecified."
  (when (< (- (length payload) start) 4)
    (error "WAL page-image record is too short"))
  (let ((offset (+ start 4))
        (images nil)
        (encoded-crc-table
          (when (and (not (eq mode :decode)) (plusp lsn)
                     (typep payload '(simple-array (unsigned-byte 8) (*))))
            (wal-encoded-gap-crc-table)))
        (limit (length payload))
        (page-count (wal-u32 payload start)))
    (loop repeat page-count
          do (unless (<= (+ offset 12) limit)
               (error "WAL page-image record has a truncated identity"))
             (let* ((relfilenode (wal-u32 payload offset))
                    (fork-tag (wal-u32 payload (+ offset 4)))
                    (compact-p (logtest +wal-page-image-gap-flag+ fork-tag))
                    (lz4-p (logtest +wal-page-image-lz4-flag+ fork-tag))
                    (fork (wal-page-fork-from-id
                           (logandc2 fork-tag
                                     (logior +wal-page-image-gap-flag+ +wal-page-image-lz4-flag+))))
                    (block (wal-u32 payload (+ offset 8)))
                    (page-offset (+ offset 12))
                    (lower nil)
                    (gap 0))
               (when compact-p
                 (unless (and (eq fork :main) (<= (+ page-offset 4) limit))
                   (error "invalid compact WAL page image"))
                 (setf lower (page-u16 payload page-offset)
                       gap (page-u16 payload (+ page-offset 2)))
                 (incf page-offset 4))
               (when lz4-p
                 (when (> page-count +wal-max-page-images-per-record+)
                   (error "compressed WAL page image count exceeds limit"))
                 (unless (and (not compact-p)
                              (<= (+ page-offset 2) limit)
                              (< 0 (page-u16 payload page-offset)
                                 (- +blcksz+ 2 +wal-lz4-page-prefix-size+)))
                   (error "invalid compressed WAL page image")))
               (let* ((page-end (if lz4-p
                                    (+ page-offset 2 +wal-lz4-page-prefix-size+
                                       (page-u16 payload page-offset))
                                    (+ page-offset (- +blcksz+ gap))))
                      (xids-start (+ page-end 4)))
                 (unless (and (<= page-offset page-end) (<= xids-start limit))
                   (error "WAL page-image record has a truncated page or contributor count"))
                 (let* ((tagged-count (wal-u32 payload page-end))
                        (flags (ldb (byte 2 30) tagged-count))
                        (xids-end (+ xids-start (* (logand tagged-count #x3fffffff) 8)))
                        (page payload)
                        (page-start page-offset)
                        (verify-end page-end)
                        (encoded-crc-p
                          (and encoded-crc-table compact-p
                               (or (wal-large-encoded-gap-p gap)
                                   (wal-split-encoded-gap-p gap))
                               (or (null scratch)
                                   (and (typep scratch '(simple-array (unsigned-byte 8) (*)))
                                        (= (length scratch) +blcksz+)
                                        (not (eq scratch payload)))))))
                   (when (= flags 1)
                     (error "invalid page provenance flags"))
                   (unless (<= xids-end limit)
                     (error "WAL page-image record has truncated contributors"))
                   (when compact-p
                     (if encoded-crc-p
                         (unless (wal-compact-gap-fits-page-p lower gap)
                           (error "invalid WAL heap image gap"))
                         (setf scratch (or scratch (make-page))
                               page (wal-restore-heap-image-gap scratch payload page-offset page-end lower gap)
                               page-start 0
                               verify-end +blcksz+))
                     (unless (and (= lower (page-u16 page (+ page-start +pd-lower-off+)))
                                  (= (+ lower gap) (page-u16 page (+ page-start +pd-upper-off+))))
                       (error "compact WAL page image gap disagrees with page header")))
                   (when lz4-p
                     (setf scratch (or scratch (make-page))
                           page (wal-restore-lz4-page-image scratch payload page-offset page-end)
                           page-start 0
                           verify-end +blcksz+))
                   (unless (and (= (page-u64 page (+ page-start +pd-lsn-off+)) lsn)
                                (if encoded-crc-p
                                    (= (page-u16 payload (+ page-offset +pd-checksum-off+))
                                       (wal-encoded-gap-checksum payload page-offset page-end lower gap
                                                                 relfilenode block encoded-crc-table))
                                    (wal-verify-page page relfilenode block fork page-start verify-end)))
                     (error "WAL page image has an invalid LSN or checksum"))
                   (ecase mode
                     (:validate nil)
                     ((:locations :anchor-locations)
                      (let ((span (cond (compact-p (list relfilenode block fork page-offset lower gap))
                                        (lz4-p (list relfilenode block fork page-offset nil nil page-end))
                                        (t (list relfilenode block fork page-offset)))))
                        (push (if (eq mode :anchor-locations)
                                  (list span xids-start xids-end flags)
                                  span)
                              images)))
                     (:decode
                      (when (or (null page-key)
                                (and (= relfilenode (first page-key))
                                     (eq fork (second page-key))
                                     (= block (third page-key))))
                        (push (make-wal-page-image
                               :relfilenode relfilenode :fork fork :block block
                               :page (subseq page page-start verify-end)
                               :xids (loop for xid-offset from xids-start below xids-end by 8
                                           collect (wal-u64 payload xid-offset))
                               :provenance (ecase flags (0 :unknown) (2 :row) (3 :maintenance)))
                              images))))
                   (setf offset xids-end)))))
    (unless (= offset limit)
      (error "WAL page-image record has an invalid length"))
    (values (nreverse images) scratch)))

(defun wal-decode-page-images (payload lsn &optional (start 0) validate-only-p scratch)
  "Decode or validate a record from START. Return reusable decompression scratch separately."
  (wal-read-page-image-record payload lsn start (if validate-only-p :validate :decode) scratch))

(defun wal-page-gap-zero-p (page lower upper)
  "Check a resident gap in bulk before stamping the corresponding encoded bytes."
  #-linux
  (declare (ignore page lower upper))
  #-linux nil
  #+linux
  (let ((zeros (load-time-value (make-array +blcksz+ :element-type '(unsigned-byte 8)
                                                     :initial-element 0) t)))
    (sb-sys:with-pinned-objects (page zeros)
      (zerop (sb-alien:alien-funcall
              (sb-alien:extern-alien "memcmp"
                                     (function sb-alien:int sb-alien:system-area-pointer
                                               sb-alien:system-area-pointer sb-alien:size-t))
              (sb-sys:sap+ (sb-sys:vector-sap page) lower)
              (sb-sys:vector-sap zeros) (- upper lower))))))

(defconstant +wal-leaf-redo-header-size+ 30
  "Batch and record addresses, reconstructed page CRC32C and start of the shared suffix.")

(defun wal-leaf-redo-layout (bytes start cut)
  "Return the compact length and page bounds using only the fixed page header.
CUT is the first tuple byte of the retained full image. Plain inserts
extend the tuple area downwards and leave the old suffix unchanged."
  (unless (<= 0 start (+ start +size-of-page-header+) (length bytes))
    (error "truncated WAL leaf header"))
  (let* ((lower (page-u16 bytes (+ start +pd-lower-off+)))
         (upper (page-u16 bytes (+ start +pd-upper-off+)))
         (size (+ +wal-leaf-redo-header-size+ lower (- cut upper))))
    (when (and (= (aref bytes (+ start +pd-flags-off+)) +btree-page-leaf+)
               (btree-leaf-bounds-p lower upper (page-u16 bytes (+ start +pd-special-off+)))
               (< upper cut +blcksz+)
               (< size +blcksz+))
      (values size lower upper))))

(defun wal-encode-leaf-redo (payload offset page start batch-start anchor-start anchor-end cut suffix-crc)
  "Write a stamped leaf delta to caller storage and return the next offset.
The caller certifies an insert-only path to a completed full image in
retained WAL. Compare its suffix CRC without rereading the image. Return
NIL without writing when the page requires a full image instead."
  (declare (type (simple-array (unsigned-byte 8) (*)) payload page))
  (unless (and (not (eq payload page)) (<= 0 start (+ start +blcksz+) (length page)))
    (error "invalid WAL leaf source buffer"))
  (multiple-value-bind (size lower upper) (wal-leaf-redo-layout page start cut)
    (when (and size (<= 0 batch-start)
               (< batch-start anchor-start anchor-end (page-u64 page start))
               #+linux (wal-page-gap-zero-p page (+ start lower) (+ start upper))
               #-linux (loop for i from (+ start lower) below (+ start upper) always (zerop (aref page i)))
               (= suffix-crc (wal-crc32 page (+ start cut) (+ start +blcksz+))))
      (let ((body (+ offset +wal-leaf-redo-header-size+))
            (end (+ offset size)))
        (unless (<= 0 offset end (length payload))
          (error "short WAL leaf output buffer"))
        (wal-set-u64 payload offset batch-start)
        (wal-set-u64 payload (+ offset 8) anchor-start)
        (wal-set-u64 payload (+ offset 16) anchor-end)
        (wal-set-u32 payload (+ offset 24) (wal-crc32 page start (+ start +blcksz+)))
        (page-set-u16 payload (+ offset 28) cut)
        (replace payload page :start1 body :start2 start :end2 (+ start lower))
        (replace payload page :start1 (+ body lower) :start2 (+ start upper) :end2 (+ start cut))
        end))))

(defun wal-reconstruct-leaf-page (reader node block lsn payload start end destination)
  "Rebuild one stamped leaf from a bounded delta and an authorized full image.
READER must enforce batch completion, lineage and retention in its WAL
scope. Only return the private destination after verifying the full page."
  (declare (type (simple-array (unsigned-byte 8) (*)) payload destination))
  (let ((body (+ start +wal-leaf-redo-header-size+)))
    (unless (and (not (eq destination payload)) (= (length destination) +blcksz+)
                 (<= 0 start (+ body +size-of-page-header+) end (length payload)))
      (error "invalid WAL leaf redo buffers"))
    (let ((batch-start (wal-u64 payload start))
          (anchor-start (wal-u64 payload (+ start 8)))
          (anchor-end (wal-u64 payload (+ start 16)))
          (crc (wal-u32 payload (+ start 24)))
          (cut (page-u16 payload (+ start 28))))
      (multiple-value-bind (size lower upper) (wal-leaf-redo-layout payload body cut)
        (unless (and size (= size (- end start))
                     (< batch-start anchor-start anchor-end lsn)
                     (= lsn (page-u64 payload body)))
          (error "invalid WAL leaf redo header"))
        (let* ((image (funcall reader batch-start anchor-start anchor-end node :main block))
               (source (when image (wal-page-image-page image))))
          (unless (and source (not (eq source destination))
                       (= node (wal-page-image-relfilenode image))
                       (= block (wal-page-image-block image))
                       (eq :main (wal-page-image-fork image))
                       (= (length source) +blcksz+)
                       (= (aref source +pd-flags-off+) +btree-page-leaf+)
                       (btree-leaf-bounds-p (page-lower source) cut (page-u16 source +pd-special-off+))
                       (= (page-upper source) cut) (< (page-lower source) lower)
                       (= (page-u64 source +pd-lsn-off+) anchor-end)
                       (wal-verify-page source node block))
            (error "invalid WAL leaf predecessor"))
          (replace destination payload :start2 body :end1 lower)
          (fill destination 0 :start lower :end upper)
          (replace destination payload :start1 upper :start2 (+ body lower) :end2 end)
          (replace destination source :start1 cut :start2 cut)
          (unless (and (= crc (wal-crc32 destination)) (wal-verify-page destination node block))
            (error "WAL leaf reconstruction mismatch"))
          destination)))))

(defun wal-heap-tuple-bounds-p (page offset size)
  (and (>= size +size-of-heap-tuple-header+)
       (<= (page-upper page) offset (+ offset size) +blcksz+)))

(defconstant +wal-vacuum-leaf-delete+ 2
  "A vector of one-based leaf offsets. A heap action instead uses the high four bits for an operation.")

(defconstant +wal-vacuum-mark-dead+ 1)

(defconstant +wal-vacuum-mark-unused+ 2)

(defconstant +wal-vacuum-freeze-xmin+ 4)

(defconstant +wal-vacuum-clear-xmax+ 8)

(defconstant +wal-vacuum-result-crc-offset+ 20)

(defstruct wal-vacuum-edit
  "One heap or B-tree edit from staging to durable publication. The weak reference
qualifies a dirty version without pinning its backing page. END is set only
after apply, for edits needed again after the indexes have been cleaned."
  key reference address redo retain-for-reap-p end)

(declaim (inline wal-set-vacuum-action))

(defun wal-set-vacuum-action (actions index slot operation)
  "Store one operation and return the next free byte offset."
  (page-set-u16 actions index (logior slot (ash operation 12)))
  (+ index 2))

(defun wal-map-vacuum-actions (payload start end slots function &optional leaf-p)
  "Check the ordered edit list. A lineage scan without page access passes NIL."
  (declare (dynamic-extent function))
  (unless (and (<= 0 start end (length payload))
               (or (not leaf-p) (< start end))
               (evenp (- end start)) (<= (ash (- end start) -1) slots))
    (error "invalid vacuum WAL action bounds"))
  (loop with previous = 0
        for index from start below end by 2
        for action = (page-u16 payload index)
        for slot = (logand action #x0fff)
        for operation = (ash action -12)
        do (unless (and (< previous slot (1+ slots)) (if leaf-p (zerop operation)
                                                         (member operation '(#.+wal-vacuum-mark-dead+ #.+wal-vacuum-mark-unused+
                                                                             #.+wal-vacuum-freeze-xmin+ #.+wal-vacuum-clear-xmax+
                                                                             #.(logior +wal-vacuum-freeze-xmin+ +wal-vacuum-clear-xmax+)))))
             (error "unordered or invalid vacuum WAL action"))
           (setf previous slot)
           (when function (funcall function slot operation index))))

(defun wal-apply-vacuum-page-actions (source destination payload start end compact-p &optional compaction-page)
  "Reconstruct a prune or freeze edit from an authenticated heap predecessor.
DESTINATION is disposable scratch until the caller verifies the stamped result.
COMPACTION-PAGE may supply separate private storage for a compacting edit."
  (unless (and (typep source '(simple-array (unsigned-byte 8) (#.+blcksz+)))
               (typep destination '(simple-array (unsigned-byte 8) (#.+blcksz+)))
               (not (or (eq source destination) (eq payload destination)))
               (<= +size-of-page-header+ (page-lower source) (page-upper source) +blcksz+)
               (zerop (mod (- (page-lower source) +size-of-page-header+) +size-of-item-id+)))
    (error "invalid vacuum WAL page or action bounds"))
  (replace destination source)
  (wal-map-vacuum-actions
   payload start end (page-lp-count source)
   (lambda (slot operation index)
     (declare (ignore index))
     (multiple-value-bind (offset flags size) (page-get-lp source slot)
       (when (and (= flags +lp-normal+)
                  (not (wal-heap-tuple-bounds-p source offset size)))
         (error "invalid vacuum WAL tuple bounds"))
       (case operation
         (#.+wal-vacuum-mark-dead+ (unless (= flags +lp-normal+) (error "invalid vacuum WAL dead slot"))
          (page-mark-dead destination slot))
         (#.+wal-vacuum-mark-unused+ (unless (or (= flags +lp-normal+) (= flags +lp-dead+))
                                       (error "invalid vacuum WAL unused slot"))
          (page-mark-unused destination slot))
         (t
          (unless (= flags +lp-normal+)
            (error "invalid vacuum WAL normal slot"))
          (when (logtest +wal-vacuum-freeze-xmin+ operation)
            (page-set-u32 destination (+ offset +heap-tuple-xmin-off+) +frozen-xid+))
          (when (logtest +wal-vacuum-clear-xmax+ operation)
            (page-set-u32 destination (+ offset +heap-tuple-xmax-off+) +invalid-xid+)))))))
  (when compact-p
    (when (and compaction-page
               (or (not (typep compaction-page '(simple-array (unsigned-byte 8) (#.+blcksz+))))
                   (eq compaction-page source) (eq compaction-page destination)
                   (eq compaction-page payload)))
      (error "invalid vacuum WAL compaction workspace"))
    (let ((required (page-lower destination)))
      (do-live-page-items (destination slot offset size)
        (unless (wal-heap-tuple-bounds-p destination offset size)
          (error "invalid vacuum WAL compaction tuple bounds"))
        (incf required (maxalign size)))
      (unless (<= required +blcksz+)
        (error "vacuum WAL compaction exceeds page size")))
    (page-compact destination compaction-page))
  destination)

(defun wal-encode-vacuum-page-actions (source result scratch &optional action-buffer compaction-page)
  "Return the action buffer, compaction flag, and used length for an exact edit.
ACTION-BUFFER is private storage whose used prefix is overwritten on every call."
  (unless (and (not (or (eq scratch result) (eq scratch source) (eq compaction-page result)))
               (<= +size-of-page-header+ (page-lower source) (page-upper source) +blcksz+)
               (= (page-lower source) (page-lower result)))
    (return-from wal-encode-vacuum-page-actions nil))
  (let* ((slots (page-lp-count source))
         (actions (or action-buffer (make-array (* 2 slots) :element-type '(unsigned-byte 8))))
         (end 0)
         (compact-p (/= (page-upper source) (page-upper result))))
    (when (or (eq actions source) (eq actions result) (eq actions scratch)
              (< (length actions) (* 2 slots)))
      (return-from wal-encode-vacuum-page-actions nil))
    (loop for slot from 1 to slots
          do (multiple-value-bind (old-offset old-flags old-size) (page-get-lp source slot)
               (multiple-value-bind (new-offset new-flags new-size) (page-get-lp result slot)
                 (when (or (and (= old-flags +lp-normal+)
                                (not (wal-heap-tuple-bounds-p source old-offset old-size)))
                           (and (= new-flags +lp-normal+)
                                (not (wal-heap-tuple-bounds-p result new-offset new-size))))
                   (return-from wal-encode-vacuum-page-actions nil))
                 (let ((operation
                         (cond ((/= old-flags new-flags)
                                (cond ((and (= old-flags +lp-normal+) (= new-flags +lp-dead+)) +wal-vacuum-mark-dead+)
                                      ((and (or (= old-flags +lp-normal+) (= old-flags +lp-dead+))
                                            (= new-flags +lp-unused+)) +wal-vacuum-mark-unused+)
                                      (t (return-from wal-encode-vacuum-page-actions nil))))
                               ((= old-flags +lp-normal+)
                                (unless (= old-size new-size)
                                  (return-from wal-encode-vacuum-page-actions nil))
                                (logior
                                 (if (= (page-u32 source (+ old-offset +heap-tuple-xmin-off+))
                                        (page-u32 result (+ new-offset +heap-tuple-xmin-off+))) 0 +wal-vacuum-freeze-xmin+)
                                 (if (= (page-u32 source (+ old-offset +heap-tuple-xmax-off+))
                                        (page-u32 result (+ new-offset +heap-tuple-xmax-off+))) 0 +wal-vacuum-clear-xmax+)))
                               (t 0))))
                   (unless (zerop operation)
                     (setf end (wal-set-vacuum-action actions end slot operation)))))))
    (when (and (or (plusp end) compact-p)
               (let ((replayed (wal-apply-vacuum-page-actions source scratch actions 0 end compact-p compaction-page)))
                 (zerop (compare-octet-vector-to-span result replayed 0 (length replayed)))))
      (values actions compact-p end))))

(defconstant +wal-vacuum-redo-header-size+ 34
  "Bytes for predecessor record and batch addresses, page CRCs, and flags.")

(defun wal-make-vacuum-redo (batch-start anchor-start anchor-end source-crc mode actions action-bytes)
  "Frame an edit against a certified full image. Publication fills the
result checksum after it assigns the compact record's final LSN."
  (let ((payload (make-array (+ +wal-vacuum-redo-header-size+ action-bytes)
                             :element-type '(unsigned-byte 8))))
    (wal-set-u64 payload 0 anchor-start)
    (wal-set-u64 payload 8 anchor-end)
    (wal-set-u32 payload 16 source-crc)
    (page-set-u16 payload 24 (ecase mode ((nil) 0) ((t) 1) (:leaf +wal-vacuum-leaf-delete+)))
    (wal-set-u64 payload 26 batch-start)
    (replace payload actions :start1 +wal-vacuum-redo-header-size+ :end2 action-bytes)
    payload))

(defun wal-encode-vacuum-page-redo (source result scratch node block batch-start anchor-start anchor-end &optional lsn source-crc action-buffer compaction-page derived-action-bytes)
  "Encode a candidate main-fork redo payload, or return NIL for a full image.
The writer must authenticate the address as a retained committed predecessor.
Without LSN, publication must supply the result CRC after stamping the final image.
Supply SOURCE-CRC only when already matched against the borrowed predecessor.
DERIVED-ACTION-BYTES is the used prefix of ACTION-BUFFER when RESULT was
constructed from SOURCE by WAL-APPLY-VACUUM-PAGE-ACTIONS with compaction."
  (when (and (<= 0 batch-start) (< batch-start anchor-start anchor-end)
             (or (null lsn) (< anchor-end lsn))
             (= anchor-end (page-u64 source +pd-lsn-off+))
             (wal-verify-page source node block))
    (multiple-value-bind (actions compact-p action-bytes)
        (if (and derived-action-bytes (null lsn))
            (values action-buffer t derived-action-bytes)
            (wal-encode-vacuum-page-actions source result scratch action-buffer compaction-page))
      (when actions
        (let ((payload (wal-make-vacuum-redo batch-start anchor-start anchor-end
                                             (or source-crc (wal-crc32 source))
                                             compact-p actions action-bytes)))
          (when lsn
            (wal-stamp-page scratch lsn node block)
            (wal-set-u32 payload +wal-vacuum-result-crc-offset+ (wal-crc32 scratch)))
          payload)))))

(defun wal-vacuum-page-record-size (edits)
  "Plan the record before computing LSN-dependent page checksums."
  (+ 4 (loop for edit in edits sum (+ 12 (length (wal-vacuum-edit-redo edit))))))

(defun wal-encode-vacuum-page-record (entries)
  "Frame qualified edits for one compact maintenance record."
  (unless (<= 1 (length entries) +wal-max-page-images-per-record+)
    (error "invalid vacuum WAL page count"))
  (let ((payload (make-array (wal-vacuum-page-record-size entries)
                             :element-type '(unsigned-byte 8)))
        (offset 4))
    (wal-set-u32 payload 0 (length entries))
    (loop for edit in entries
          for (node nil block) = (wal-vacuum-edit-key edit)
          for redo = (wal-vacuum-edit-redo edit)
          for size = (length redo)
          do (unless (<= +wal-vacuum-redo-header-size+ size +blcksz+)
               (error "invalid vacuum WAL page payload size"))
             (wal-set-u32 payload offset node)
             (wal-set-u32 payload (+ offset 4) block)
             (wal-set-u32 payload (+ offset 8) size)
             (replace payload redo :start1 (+ offset 12))
             (incf offset (+ 12 size)))
    payload))
