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

(declaim (inline wal-record-magic-p))
(defun wal-record-magic-p (bytes)
  "Recognize the native magic in a buffer with at least four octets."
  (and (= (aref bytes 0) (char-code #\P))
       (= (aref bytes 1) (char-code #\G))
       (= (aref bytes 2) (char-code #\W))
       (= (aref bytes 3) (char-code #\L))))

(defun wal-record-header-valid-p (bytes version expected-lsn)
  "Check native WAL header fields shared by complete and streaming readers.
The caller supplies a complete header. Record length and checksum checks are
specific to the reader's input boundary."
  (and (wal-record-magic-p bytes)
       (= version +wal-version+)
       (= (wal-u64 bytes 12) expected-lsn)
       (wal-valid-type-p (wal-u16 bytes 6))))

(declaim (inline wal-frame-crc32))

(defun wal-frame-crc32 (bytes payload)
  "Compute the record checksum over BYTES and the optional separate PAYLOAD.
The decoder has already checked the frame length. Use one body range for either
layout so a separate payload does not cause a second checksum dispatch."
  (let ((table (and (boundp '*wal-crc32-table*) *wal-crc32-table*)))
    (when (and (typep bytes '(simple-array (unsigned-byte 8) (*)))
               (or (null payload) (typep payload '(simple-array (unsigned-byte 8) (*))))
               (>= (length bytes) +wal-header-size+)
               (typep table '(simple-array (unsigned-byte 32) (256))))
      (let ((crc (logxor #xffffffff (%wal-crc32-octets bytes 0 28 table))))
        (declare (type (unsigned-byte 32) crc))
        (loop repeat 4
              do (setf crc (logxor (ash crc -8) (aref table (logand crc #xff)))))
        (return-from wal-frame-crc32
          (if payload
              (wal-crc32-typed-range payload 0 (length payload) table crc)
              (wal-crc32-typed-range bytes +wal-header-size+ (length bytes) table crc))))))
  (let ((copy (copy-seq bytes)))
    (wal-set-u32 copy 28 0)
    (let ((checksum (wal-crc32 copy)))
      (if payload
          (wal-crc32 payload 0 (length payload) (logxor #xffffffff checksum))
          checksum))))

(defun wal-record-crc32 (bytes)
  "Return the final CRC of a WAL record with its checksum field treated as zero.
For a simple octet record of at least 32 bytes and a typed table, process bytes
0 through 27, invert that result back to raw state, apply four zero bytes, then
process bytes 32 onward.  This read-only path allocates no heap storage.
Other vectors or tables use the copy, zero and public CRC fallback, preserving
its behavior and allocation.  The record format uses CRC32C (Castagnoli)."
  (wal-frame-crc32 bytes nil))
