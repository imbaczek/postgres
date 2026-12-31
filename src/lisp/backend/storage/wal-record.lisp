;;;; Native WAL record framing, byte fields, and CRC32C.
(in-package #:pg)

(defconstant +wal-segment-size+ (* 16 1024 1024))

(defconstant +wal-header-size+ 32)

(defconstant +wal-record-pages+ 1)

(defconstant +wal-record-commit+ 2)

(defconstant +wal-record-catalog+ 3)

(defconstant +wal-record-checkpoint+ 4)

(defconstant +wal-record-clog-reset+ 5)

(defconstant +wal-record-batch-start+ 6)

(defconstant +wal-record-catalog-chunk+ 7)

(defconstant +wal-record-catalog-commit+ 8)

(defconstant +wal-record-maintenance+ 9)

(defconstant +wal-record-logical-changes+ 10)

(defconstant +wal-record-logical-catalog-event+ 11)

(defconstant +wal-record-xid-reservation+ 12)

(defconstant +wal-record-running-xacts+ 14)

(defconstant +wal-record-parameter-change+ 16
  "Native empty-batch terminal carrying a resource tuple.")

(defconstant +wal-record-full-page-writes-change+ 17)

(defconstant +wal-record-logical-decoding-status-change+ 18)

(defconstant +wal-record-catalog-transaction-commit+ 19
  "Commit one XID with a chunked catalog image and its deferred file deletions.")

(defconstant +wal-record-vacuum-pages+ 20
  "Compact main-fork vacuum edits that require a qualified predecessor.")

(defconstant +wal-record-relation-reset+ 15)

(defconstant +wal-record-end-of-recovery+ 13)

(defconstant +wal-record-abort+ 21)

(defconstant +wal-record-restore-point+ 22)

(defconstant +wal-record-heap-claims+ 23
  "Sparse DELETE and UPDATE headers relative to completed full page images.")

(defconstant +wal-record-page-inserts+ 24
  "Heap and B-tree insertions relative to completed full page images.")

(defconstant +wal-version+ 9)

(declaim (ftype function wal-end-of-recovery-record-info))

(defstruct wal-record
  version type xid start end payload crc)

(defun wal-u16 (bytes offset)
  (page-u16 bytes offset))

(defun wal-u32 (bytes offset)
  (page-u32 bytes offset))

(defun wal-u64 (bytes offset)
  "WAL and page words share the same little-endian layout, even at unaligned offsets."
  (page-u64 bytes offset))

(defun wal-i64 (bytes offset)
  (let ((raw (wal-u64 bytes offset)))
    (if (logbitp 63 raw) (- raw #x10000000000000000) raw)))

(defun wal-set-u16 (bytes offset value)
  (page-set-u16 bytes offset value))

(defun wal-set-u32 (bytes offset value)
  (page-set-u32 bytes offset value))

(defun wal-set-u64 (bytes offset value)
  (page-set-u64 bytes offset value))

(defun wal-set-i64 (bytes offset value)
  (unless (typep value '(signed-byte 64)) (error "unrepresentable signed WAL integer"))
  (wal-set-u64 bytes offset (ldb (byte 64 0) value))
  value)

(defun make-wal-crc32-table ()
  (let ((table (make-array 256 :element-type '(unsigned-byte 32))))
    (dotimes (i 256 table)
      (let ((crc i))
        (loop repeat 8
              do (setf crc (if (oddp crc)
                               (logxor (ash crc -1) #x82F63B78)
                               (ash crc -1))))
        (setf (aref table i) (logand crc #xFFFFFFFF))))))

(defun wal-crc32c-table-matches-p (table reference)
  "Compare packed CRC tables in bulk on Linux, preserving EQUALP for other arrays."
  (declare (type (simple-array (unsigned-byte 32) (256)) table))
  #+linux
  (when (typep reference '(simple-array (unsigned-byte 32) (256)))
    (return-from wal-crc32c-table-matches-p
      (sb-sys:with-pinned-objects (table reference)
        (zerop (sb-alien:alien-funcall
                (sb-alien:extern-alien "memcmp"
                                       (function sb-alien:int sb-alien:system-area-pointer
                                                 sb-alien:system-area-pointer sb-alien:size-t))
                (sb-sys:vector-sap table) (sb-sys:vector-sap reference)
                (* 4 (length table)))))))
  (equalp table reference))

(defparameter *wal-crc32-table* (make-wal-crc32-table)
  "Native storage CRC32C table; reinitialized on reload when the format changes.")

#+(or x86-64 arm64)
(defparameter *wal-crc32c-reference-table* (make-wal-crc32-table))

#+x86-64
(defun wal-crc32c-canonical-table-p (table)
  "Recognize the canonical Castagnoli recurrence, including after table mutation."
  (wal-crc32c-table-matches-p table *wal-crc32c-reference-table*))

(defun wal-crc32-typed-range (bytes start end table &optional (seed #xffffffff))
  "Return final CRC32C for a validated slice and raw SEED.
Canonical tables permit CPU-qualified native kernels; custom tables retain
their scalar recurrence. Inputs are read only."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type (simple-array (unsigned-byte 32) (256)) table)
           (type fixnum start end)
           (type (unsigned-byte 32) seed))
  #+x86-64
  (when (and *native-crc32c-sse42-available-p*
             (wal-crc32c-canonical-table-p table))
    (return-from wal-crc32-typed-range
      (let ((size (- end start)))
        (cond ((and *native-crc32c-vpclmul-available-p* (>= size 256))
               (%wal-crc32c-vpclmul-octets bytes start end seed))
              ((and *native-crc32c-pclmul-available-p* (>= size 64))
               (%wal-crc32c-pclmul-octets bytes start end table *native-crc32c-constants* seed))
              (t (%wal-crc32c-sse42-octets bytes start end nil nil seed))))))
  #+arm64
  (when (and *native-arm-crc32-available-p*
             (equalp table *wal-crc32c-reference-table*))
    (return-from wal-crc32-typed-range
      (%wal-crc32c-arm-octets bytes start end nil nil seed)))
  (%wal-crc32-octets bytes start end table seed))

(defun wal-crc32 (bytes &optional (start 0) (end (length bytes)) (seed #xffffffff))
  "Return final CRC32C (Castagnoli) of BYTES from START inclusive to END exclusive.
The final XOR is #xffffffff. SEED is the raw initial state before that XOR.
Validated octet slices use available native instructions with a canonical table;
other inputs and modified tables use the scalar recurrence. BYTES is read only."
  (declare (type (unsigned-byte 32) seed))
  (let ((table (and (boundp '*wal-crc32-table*) *wal-crc32-table*)))
    (if (and (typep bytes '(simple-array (unsigned-byte 8) (*)))
             (typep table '(simple-array (unsigned-byte 32) (256)))
             (typep start 'fixnum) (typep end 'fixnum)
             (<= 0 start end (length bytes)))
        (wal-crc32-typed-range bytes start end table seed)
        (let ((crc seed))
          (loop for i from start below end
                for slot = (logand (logxor crc (aref bytes i)) #xFF)
                do (setf crc (logxor (ash crc -8) (aref *wal-crc32-table* slot))))
          (logxor crc #xFFFFFFFF)))))

(defun wal-put-record-header (bytes type xid start length)
  "Write a WAL header with its checksum field cleared for CRC calculation."
  (setf (aref bytes 0) (char-code #\P)
        (aref bytes 1) (char-code #\G)
        (aref bytes 2) (char-code #\W)
        (aref bytes 3) (char-code #\L))
  (wal-set-u16 bytes 4 +wal-version+)
  (wal-set-u16 bytes 6 type)
  (wal-set-u32 bytes 8 length)
  (wal-set-u64 bytes 12 start)
  (wal-set-u64 bytes 20 xid)
  (wal-set-u32 bytes 28 0))

(defun wal-seal-record (record type xid start length)
  "Fill the reserved header and checksum only the used prefix of RECORD."
  (wal-put-record-header record type xid start length)
  (wal-set-u32 record 28 (wal-crc32 record 0 length))
  record)

(defun wal-encode-record (type xid start payload &optional (payload-start 0) (payload-end (length payload)))
  (let* ((length (+ +wal-header-size+ (- payload-end payload-start)))
         (record (make-array length :element-type '(unsigned-byte 8))))
    (replace record payload :start1 +wal-header-size+ :start2 payload-start :end2 payload-end)
    (wal-seal-record record type xid start length)))

(defun wal-encode-record-header (type xid start length payload payload-start &optional (payload-end (length payload)) prefix)
  "Checksum the header, optional payload prefix and borrowed slice in wire order."
  (let ((header (make-array (+ +wal-header-size+ (length prefix)) :element-type '(unsigned-byte 8))))
    (wal-put-record-header header type xid start length)
    (when prefix (replace header prefix :start1 +wal-header-size+))
    (wal-set-u32 header 28
                 (wal-crc32 payload payload-start payload-end
                            (logxor #xffffffff (wal-crc32 header))))
    header))

(defun wal-valid-type-p (type)
  (member type
          (load-time-value
           (list +wal-record-pages+ +wal-record-commit+ +wal-record-catalog+
                 +wal-record-checkpoint+ +wal-record-clog-reset+ +wal-record-batch-start+
                 +wal-record-catalog-chunk+ +wal-record-catalog-commit+ +wal-record-maintenance+
                 +wal-record-logical-changes+ +wal-record-logical-catalog-event+
                 +wal-record-xid-reservation+ +wal-record-end-of-recovery+ +wal-record-running-xacts+
                 +wal-record-relation-reset+ +wal-record-parameter-change+
                 +wal-record-full-page-writes-change+ +wal-record-logical-decoding-status-change+
                 +wal-record-catalog-transaction-commit+ +wal-record-vacuum-pages+
                 +wal-record-abort+ +wal-record-restore-point+ +wal-record-heap-claims+
                 +wal-record-page-inserts+)
           t)))

(defun wal-record-header-valid-p (bytes version expected-lsn)
  "Check native WAL header fields shared by complete and streaming readers.
The caller supplies a complete header. Record length and checksum checks are
specific to the reader's input boundary."
  (and (= (aref bytes 0) (char-code #\P))
       (= (aref bytes 1) (char-code #\G))
       (= (aref bytes 2) (char-code #\W))
       (= (aref bytes 3) (char-code #\L))
       (= version +wal-version+)
       (= (wal-u64 bytes 12) expected-lsn)
       (wal-valid-type-p (wal-u16 bytes 6))))

(defun wal-record-crc32 (bytes)
  "Return the final CRC of a WAL record with its checksum field treated as zero.
For a simple octet record of at least 32 bytes and a typed table, process bytes
0 through 27, invert that result back to raw state, apply four zero bytes, then
process bytes 32 onward.  This read-only path allocates no heap storage.
Other vectors or tables use the copy, zero and public CRC fallback, preserving
its behavior and allocation.  The record format uses CRC32C (Castagnoli)."
  (let ((table (and (boundp '*wal-crc32-table*) *wal-crc32-table*)))
    (when (and (typep bytes '(simple-array (unsigned-byte 8) (*)))
               (>= (length bytes) +wal-header-size+)
               (typep table '(simple-array (unsigned-byte 32) (256))))
      (let ((crc (logxor #xffffffff (%wal-crc32-octets bytes 0 28 table))))
        (declare (type (unsigned-byte 32) crc))
        (loop repeat 4
              do (setf crc (logxor (ash crc -8) (aref table (logand crc #xff)))))
        (return-from wal-record-crc32
          (wal-crc32-typed-range bytes +wal-header-size+ (length bytes) table crc)))))
  (let ((copy (copy-seq bytes)))
    (wal-set-u32 copy 28 0)
    (wal-crc32 copy)))

(defconstant +wal-catalog-chunk-header-size+ 8)

(defconstant +wal-catalog-chunk-size+
  (- +wal-segment-size+ +wal-header-size+ +wal-catalog-chunk-header-size+)
  "Maximum catalog bytes per record. The count, writer and replay must agree on segment boundaries.")

(defun wal-catalog-prefix-size (deletes)
  "One 32-bit count, each deleted relfilenode and the 32-bit image length."
  (+ 8 (* 4 (length deletes))))

(defun make-catalog-octets (size)
  "Allocate an owned catalog vector. The second value is the unprefixed image offset."
  (values (make-array size :element-type '(unsigned-byte 8)) 0))

(defun wal-encode-catalog-prefix (image-size deletes &key allocate-payload timestamp)
  "Encode the deletion list and image size. Return the buffer and prefix length.
ALLOCATE-PAYLOAD reserves space after the prefix for the caller to fill directly,
avoiding a second full catalog buffer. A split append uses just the prefix."
  (let* ((base (if timestamp 8 0))
         (prefix-size (+ base (wal-catalog-prefix-size deletes)))
         (payload (if allocate-payload
                      (funcall allocate-payload (+ prefix-size image-size))
                      (make-catalog-octets prefix-size)))
         (offset (+ base 4)))
    (when timestamp (wal-set-i64 payload 0 timestamp))
    (wal-set-u32 payload base (length deletes))
    (dolist (relfilenode deletes)
      (wal-set-u32 payload offset relfilenode)
      (incf offset 4))
    (wal-set-u32 payload offset image-size)
    (values payload prefix-size)))

(defun wal-encode-catalog-payload (bytes deletes)
  (multiple-value-bind (payload offset)
      (wal-encode-catalog-prefix (length bytes) deletes :allocate-payload #'make-catalog-octets)
    (replace payload bytes :start1 offset)))

(defun wal-decode-catalog-payload (payload &key borrow-image-p)
  "Validate PAYLOAD and return deletion IDs and the catalog image.
BORROW-IMAGE-P lets synchronous consumers read the immutable input without
copying the complete image."
  (when (< (length payload) 8)
    (error "WAL catalog record is too short"))
  (let* ((count (wal-u32 payload 0))
         (offset 4))
    (when (> (+ offset (* count 4) 4) (length payload))
      (error "WAL catalog record has an invalid delete list"))
    (let ((deletes '()))
      (loop repeat count
            do (push (wal-u32 payload offset) deletes)
               (incf offset 4))
      (setf deletes (nreverse deletes))
      (let ((catalog-length (wal-u32 payload offset)))
        (incf offset 4)
        (unless (= (+ offset catalog-length) (length payload))
          (error "WAL catalog record has an invalid catalog image length (offset ~a, image ~a, payload ~a)"
                 offset catalog-length (length payload)))
        (values deletes
                (if borrow-image-p
                    (make-array catalog-length :element-type '(unsigned-byte 8)
                                               :displaced-to payload :displaced-index-offset offset)
                    (subseq payload offset)))))))

(defun wal-encode-catalog-chunk-payload (bytes index count)
  "Encode just the chunk prefix when BYTES is NIL for a split append."
  (let ((payload (make-array (+ +wal-catalog-chunk-header-size+
                                (length bytes))
                             :element-type '(unsigned-byte 8)
                             :initial-element 0)))
    (wal-set-u32 payload 0 index)
    (wal-set-u32 payload 4 count)
    (replace payload bytes :start1 +wal-catalog-chunk-header-size+)
    payload))

(defun wal-decode-catalog-chunk-payload (payload &optional (copy-bytes-p t))
  (when (< (length payload) (1+ +wal-catalog-chunk-header-size+))
    (error "WAL catalog chunk is too short"))
  (let ((index (wal-u32 payload 0))
        (count (wal-u32 payload 4)))
    (unless (and (plusp count) (< index count))
      (error "WAL catalog chunk has an invalid index or count"))
    (values index count
            (when copy-bytes-p (subseq payload +wal-catalog-chunk-header-size+)))))

(defun wal-catalog-chunk-count (payload)
  (let ((count (ceiling (length payload) +wal-catalog-chunk-size+)))
    (unless (<= count #xFFFFFFFF)
      (error "WAL catalog image requires too many chunks"))
    count))

(defun wal-encode-catalog-commit-payload (payload chunk-count)
  (let ((commit (make-array 12 :element-type '(unsigned-byte 8)
                               :initial-element 0)))
    (wal-set-u32 commit 0 chunk-count)
    (wal-set-u64 commit 4 (length payload))
    commit))

(defun wal-decode-catalog-commit-payload (payload)
  (unless (= (length payload) 12)
    (error "WAL catalog commit record has an invalid length"))
  (let ((count (wal-u32 payload 0))
        (length (wal-u64 payload 4)))
    (unless (plusp count)
      (error "WAL catalog commit record has an invalid chunk count"))
    (values count length)))

(defun wal-encode-commit-timestamp (timestamp)
  (let ((payload (make-array 8 :element-type '(unsigned-byte 8))))
    (wal-set-i64 payload 0 timestamp)
    payload))

(defun wal-decode-commit-timestamp (payload)
  (unless (= (length payload) 8)
    (error "WAL commit record has an invalid payload"))
  (wal-i64 payload 0))

(defun wal-encode-catalog-transaction-commit (timestamp catalog-payload)
  "Encode the XID terminal payload after WAL catalog chunks have been staged."
  (let ((count (wal-catalog-chunk-count catalog-payload))
        (bytes (make-array 20 :element-type '(unsigned-byte 8))))
    (unless (plusp count) (error "WAL catalog transaction requires a catalog image"))
    (wal-set-i64 bytes 0 timestamp)
    (wal-set-u32 bytes 8 count)
    (wal-set-u64 bytes 12 (length catalog-payload))
    bytes))

(defun wal-decode-catalog-transaction-commit (payload)
  "Return catalog chunk count, catalog byte length, and signed commit timestamp."
  (unless (= (length payload) 20)
    (error "WAL catalog transaction commit has an invalid length"))
  (let ((count (wal-u32 payload 8))
        (size (wal-u64 payload 12)))
    (unless (and (plusp count) (plusp size))
      (error "WAL catalog transaction commit has an invalid image size or chunk count"))
    (values count size (wal-i64 payload 0))))

(defun wal-normal-transaction-xid-p (xid)
  (and (typep xid '(unsigned-byte 64))
       (>= (ldb (byte 32 0) xid) 3)))

(defun wal-transaction-terminal-type-p (type)
  (or (= type +wal-record-commit+) (= type +wal-record-catalog-transaction-commit+)))

(defun wal-catalog-terminal-type-p (type)
  (or (= type +wal-record-catalog+)
      (= type +wal-record-catalog-commit+)
      (= type +wal-record-catalog-transaction-commit+)))

(defun wal-record-commit-timestamp (record)
  "Read the signed commit time from either transaction terminal."
  (let ((payload (wal-record-payload record)))
    (if (= (wal-record-type record) +wal-record-catalog-transaction-commit+)
        (nth-value 2 (wal-decode-catalog-transaction-commit payload))
        (wal-decode-commit-timestamp payload))))

(defun wal-check-abort-identity (xid parent)
  (unless (and (wal-normal-transaction-xid-p xid)
               (or (eql parent 0) (and (wal-normal-transaction-xid-p parent) (< parent xid))))
    (error "invalid WAL abort identity")))

(defun wal-encode-abort (xid parent timestamp)
  "Encode one abort attempt. Zero parent denotes a top-level transaction."
  (wal-check-abort-identity xid parent)
  (let ((bytes (make-array 16 :element-type '(unsigned-byte 8))))
    (wal-set-i64 bytes 0 timestamp)
    (wal-set-u64 bytes 8 parent)
    bytes))

(defun wal-encode-restore-point (name timestamp)
  "Store a signed creation time and one bounded UTF-8 name."
  (let ((text (string->bytes name)))
    (unless (and (<= 1 (length text) 63) (not (find 0 text)))
      (error "restore point name must contain 1 to 63 non-NUL bytes"))
    (let ((bytes (make-array (+ 8 (length text)) :element-type '(unsigned-byte 8))))
      (wal-set-i64 bytes 0 timestamp)
      (replace bytes text :start1 8))))

(defun wal-record-catalog-outcome-p (record)
  "An independent SQL catalog publication reserves its own full XID.
Catalog maintenance carries XID zero and no transaction outcome."
  (and (member (wal-record-type record) (list +wal-record-catalog+ +wal-record-catalog-commit+))
       (not (zerop (wal-record-xid record)))))

(defun wal-standalone-catalog-payload (record)
  "Borrow the existing catalog codec's bytes after any SQL commit timestamp."
  (let ((payload (wal-record-payload record)))
    (if (zerop (wal-record-xid record))
        payload
        (progn
          (unless (and (wal-normal-transaction-xid-p (wal-record-xid record)) (>= (length payload) 16))
            (error "invalid standalone WAL catalog commit"))
          (make-array (- (length payload) 8) :element-type '(unsigned-byte 8)
                                             :displaced-to payload :displaced-index-offset 8)))))

(defun wal-record-outcome (record)
  "Return kind, full XID, signed microseconds, restore name and parent XID.
Consume in WAL order. An ordinary metadata or page record has no outcome.
Batch consumers still verify the complete prefix before using a decision."
  (let ((type (wal-record-type record))
        (xid (wal-record-xid record))
        (payload (wal-record-payload record)))
    (cond
      ((wal-transaction-terminal-type-p type)
       (unless (wal-normal-transaction-xid-p xid) (error "invalid WAL commit identity"))
       (values :commit xid (wal-record-commit-timestamp record)))
      ((wal-record-catalog-outcome-p record)
       (let ((image (wal-standalone-catalog-payload record)))
         (when (= type +wal-record-catalog-commit+)
           (wal-decode-catalog-commit-payload image)))
       (values :commit xid (wal-i64 payload 0)))
      ((= type +wal-record-abort+)
       (unless (= (length payload) 16) (error "invalid WAL abort payload"))
       (let ((parent (wal-u64 payload 8)))
         (wal-check-abort-identity xid parent)
         (values :abort xid (wal-i64 payload 0) nil (when (plusp parent) parent))))
      ((= type +wal-record-restore-point+)
       (unless (and (zerop xid) (<= 9 (length payload) 71) (not (find 0 payload :start 8)))
         (error "invalid WAL restore point"))
       (values :restore-point nil (wal-i64 payload 0) (bytes->string (subseq payload 8)))))))

(defstruct wal-catalog-chunk-prefix
  count (next 0) (bytes 0))

(defun wal-note-catalog-chunk-prefix (record prefix)
  "Check a catalog chunk header without retaining or copying the catalog bytes."
  (unless (eql 0 (wal-record-xid record))
    (error "WAL catalog chunks must not carry an XID"))
  (let ((payload (wal-record-payload record)))
    (multiple-value-bind (index count) (wal-decode-catalog-chunk-payload payload nil)
      (let ((state (or prefix (make-wal-catalog-chunk-prefix :count count))))
        (unless (and (= count (wal-catalog-chunk-prefix-count state))
                     (= index (wal-catalog-chunk-prefix-next state)))
          (error "invalid WAL catalog chunk sequence"))
        (incf (wal-catalog-chunk-prefix-next state))
        (incf (wal-catalog-chunk-prefix-bytes state) (- (length payload) +wal-catalog-chunk-header-size+))
        state))))

(defun wal-check-catalog-chunk-prefix (record prefix)
  "Require a terminal to certify the complete catalog chunk prefix."
  (let ((type (wal-record-type record))
        (payload (wal-record-payload record)))
    (multiple-value-bind (count length)
        (cond ((= type +wal-record-catalog-commit+)
               (wal-decode-catalog-commit-payload (wal-standalone-catalog-payload record)))
              ((= type +wal-record-catalog-transaction-commit+)
               (unless (wal-normal-transaction-xid-p (wal-record-xid record))
                 (error "invalid WAL catalog transaction XID"))
               (wal-decode-catalog-transaction-commit payload)))
      (if count
          (unless (and prefix (= count (wal-catalog-chunk-prefix-count prefix)
                                 (wal-catalog-chunk-prefix-next prefix))
                       (= length (wal-catalog-chunk-prefix-bytes prefix)))
            (error "incomplete WAL catalog chunk prefix"))
          (when prefix (error "WAL catalog chunks lack a catalog commit record")))))
  (values))

(defun wal-terminal-record-type-p (type)
  (member type (list +wal-record-commit+ +wal-record-catalog+
                     +wal-record-catalog-commit+ +wal-record-catalog-transaction-commit+ +wal-record-checkpoint+
                     +wal-record-maintenance+ +wal-record-clog-reset+ +wal-record-xid-reservation+
                     +wal-record-running-xacts+ +wal-record-parameter-change+
                     +wal-record-full-page-writes-change+ +wal-record-logical-decoding-status-change+
                     +wal-record-abort+ +wal-record-restore-point+)
          :test #'=))

(defun wal-decode-record (bytes expected-lsn &key borrow-payload-p)
  "Validate the record header and checksum at EXPECTED-LSN and decode it.
The payload owns its bytes by default. With BORROW-PAYLOAD-P, callers must
keep the octet input unchanged for the lifetime of the read-only payload."
  (let ((version (and (>= (length bytes) +wal-header-size+)
                      (wal-u16 bytes 4))))
    (unless (and (>= (length bytes) +wal-header-size+)
                 (= (wal-u32 bytes 8) (length bytes))
                 (wal-record-header-valid-p bytes version expected-lsn))
      (error "invalid WAL record at LSN ~a" expected-lsn))
    (let ((saved-crc (wal-u32 bytes 28)))
      (unless (= saved-crc (wal-record-crc32 bytes))
        (error "WAL checksum mismatch at LSN ~a" expected-lsn)))
    (let* ((type (wal-u16 bytes 6))
           (xid (wal-u64 bytes 20))
           (payload (if borrow-payload-p
                        (make-array (- (length bytes) +wal-header-size+)
                                    :element-type '(unsigned-byte 8)
                                    :displaced-to bytes :displaced-index-offset +wal-header-size+)
                        (subseq bytes +wal-header-size+)))
           (end (+ expected-lsn (length bytes))))
      (let ((record (make-wal-record :version version :type type :xid xid
                                     :start expected-lsn :end end :payload payload
                                     :crc (wal-u32 bytes 28))))
        (when (= type +wal-record-end-of-recovery+)
          (wal-end-of-recovery-record-info record))
        (when (or (= type +wal-record-abort+) (= type +wal-record-restore-point+))
          (wal-record-outcome record))
        record))))
