;;;; Transport bounds, event ownership and bounded cursor primitives.

(in-package #:pg)

(defconstant +max-unscoped-logical-materialization-bytes+ +max-logical-wal-transaction-bytes+)

(defconstant +max-logical-read-transactions+ 128)
(defconstant +max-logical-read-bytes+ (* 8 1024 1024))
(defconstant +max-logical-read-scan-bytes+ (* 16 1024 1024))

(defconstant +logical-unchanged-toast+ :logical-unchanged-toast
  "Internal row-codec marker for an unchanged external non-key value.")

(define-condition logical-transport-frame-overflow (simple-error) ())

(defstruct logical-change
  kind database-oid relation-oid relation-name columns key-attnums
  old-values new-values event-payload (publication-selection :unknown))

(defstruct logical-transaction
  xid commit-lsn commit-record-lsn commit-timestamp changes spool)

(defstruct logical-cursor
  "Bounded logical event reader over octets or a positioned binary stream.
Discard the cursor after a read error; the stream may have advanced."
  bytes stream size (offset 0) expected-crc)

(defstruct logical-event-lease cursor start (active-p t) (visiting-p nil))

(defstruct logical-event-slice lease offset length type checksum)

(defvar *logical-event-lease* nil)

(defun logical-encoding-sink (limit &optional stream)
  "Apply the transaction spool's size diagnostic to a checked byte sink."
  (make-checked-output-sink limit stream "logical change stream transaction exceeds the 64 MiB limit"))

(defun logical-event-slice-visit (slice function &key (check-crc t))
  "Visit a slice in bounded blocks while its event callback owns the cursor."
  (let* ((lease (logical-event-slice-lease slice))
         (cursor (logical-event-lease-cursor lease))
         (stream (logical-cursor-stream cursor))
         (offset (logical-event-slice-offset slice))
         (length (logical-event-slice-length slice))
         (saved (and stream (file-position stream)))
         (crc #xffffffff))
    (unless (and (logical-event-lease-active-p lease) (not (logical-event-lease-visiting-p lease))
                 (<= (+ offset length) (logical-cursor-limit cursor)))
      (error "logical event slice is expired or busy"))
    (sb-sys:without-interrupts
      (setf (logical-event-lease-visiting-p lease) t)
      (unwind-protect
           (sb-sys:with-local-interrupts
             (progn
               (when stream
                 (unless (and saved (file-position stream (+ (logical-event-lease-start lease) offset)))
                   (error "cannot seek logical event slice")))
               (loop for position from offset below (+ offset length) by 65536
                     for count = (min 65536 (- (+ offset length) position))
                     for bytes = (if stream
                                     (let ((buffer (make-array count :element-type '(unsigned-byte 8))))
                                       (unless (= (read-sequence buffer stream) count)
                                         (error "truncated logical event slice"))
                                       buffer)
                                     (subseq (logical-cursor-bytes cursor) position (+ position count)))
                     do (loop for byte across bytes
                              do (setf crc (logxor (ash crc -8)
                                                   (aref *wal-crc32-table*
                                                         (logand (logxor crc byte) #xff)))))
                        (funcall function bytes))
               (let ((checksum (logxor crc #xffffffff)))
                 (when (and check-crc (/= checksum (logical-event-slice-checksum slice)))
                   (error "logical event slice checksum mismatch"))
                 checksum)))
        (unwind-protect
             (when (and stream saved)
               (unless (file-position stream saved) (error "cannot restore logical event position")))
          (setf (logical-event-lease-visiting-p lease) nil))))))

(defmacro define-logical-code-map (to-code-name from-code-name label
                                   invalid-item-format invalid-code-format
                                   &rest entries)
  "Generate inverse octet codecs from one declaration of unique keyword/code pairs."
  (let ((names (mapcar #'first entries))
        (codes (mapcar #'second entries)))
    (unless (and (every #'keywordp names)
                 (every (lambda (code) (typep code '(integer 1 255))) codes)
                 (= (length entries) (length (remove-duplicates names)) (length (remove-duplicates codes))))
      (error "~a codes must have unique names and nonzero octets" label)))
  `(progn
     (defun ,to-code-name (item)
       (case item
         ,@entries
         (otherwise (error ,invalid-item-format item))))
     (defun ,from-code-name (code)
       (case code
         ,@(loop for (name code) in entries collect `(,code ,name))
         (otherwise (error ,invalid-code-format code))))))

(define-logical-code-map logical-type-code logical-type-from-code
  "logical column type"
  "logical replication does not support type ~a"
  "invalid logical column type code ~a"
  (:int4 1) (:int8 2) (:varchar 3) (:numeric 4) (:int2 5)
  (:float4 6) (:float8 7) (:date 8) (:time 9) (:timestamp 10)
  (:timestamptz 11) (:interval 12) (:timetz 13) (:text 14) (:bytea 15)
  (:json 16) (:jsonb 17) (:bytea-array 18) (:json-array 19) (:jsonb-array 20)
  (:bool 21) (:uuid 22) (:bool-array 23) (:int2-array 24) (:int4-array 25)
  (:int8-array 26) (:text-array 27) (:varchar-array 28) (:uuid-array 29))

(define-logical-code-map logical-kind-code logical-kind-from-code
  "logical row change"
  "invalid logical row change kind ~a"
  "invalid logical row change code ~a"
  (:insert 1) (:update 2) (:delete 3) (:truncate 4)
  (:ddl 5) (:sequence-state 6) (:transaction-ddl 7))

(defun logical-write-u8 (buffer value)
  (unless (and (integerp value) (<= 0 value #xFF))
    (error "logical WAL byte is out of range: ~a" value))
  (if (functionp buffer)
      (funcall buffer value)
      (vector-push-extend value buffer)))

(defmacro define-logical-int-writer (name bytes)
  (let* ((bits (* bytes 8))
         (max-value (1- (ash 1 bits)))
         (error-message (format nil "logical WAL ~d-bit value is out of range: ~~a" bits)))
    `(defun ,name (buffer value)
       (unless (and (integerp value) (<= 0 value ,max-value))
         (error ,error-message value))
       (dotimes (shift ,bytes)
         (logical-write-u8 buffer (logand (ash value (* -8 shift)) #xFF))))))

(define-logical-int-writer logical-write-u16 2)
(define-logical-int-writer logical-write-u32 4)
(define-logical-int-writer logical-write-u64 8)

(defun logical-write-string-u32 (buffer string)
  "Encode UTF-8 in bounded blocks, retaining the existing u32 byte length."
  (let ((size (loop for start from 0 below (length string) by 4096
                    for end = (min (length string) (+ start 4096))
                    sum (length (sb-ext:string-to-octets string :external-format :utf-8
                                                                :start start :end end)))))
    (logical-write-u32 buffer size)
    (loop for start from 0 below (length string) by 4096
          for end = (min (length string) (+ start 4096))
          do (emit-output-octets buffer
                                 (sb-ext:string-to-octets string :external-format :utf-8
                                                                 :start start :end end)))))

(defun logical-cursor-limit (cursor)
  "Return the known byte bound of a vector- or stream-backed cursor."
  (if (logical-cursor-stream cursor)
      (logical-cursor-size cursor)
      (length (logical-cursor-bytes cursor))))

(defun logical-cursor-require (cursor count)
  (unless (and (integerp count) (not (minusp count))
               (<= (+ (logical-cursor-offset cursor) count) (logical-cursor-limit cursor)))
    (error "truncated logical row-change payload")))

(defun logical-read-u8 (cursor)
  (logical-cursor-require cursor 1)
  (let ((byte (if (logical-cursor-stream cursor)
                  (read-byte (logical-cursor-stream cursor) nil nil)
                  (aref (logical-cursor-bytes cursor) (logical-cursor-offset cursor)))))
    (unless byte (error "truncated logical row-change payload"))
    (incf (logical-cursor-offset cursor))
    byte))

(defmacro define-logical-int-reader (name bytes vector-reader)
  `(defun ,name (cursor)
     (logical-cursor-require cursor ,bytes)
     (if (logical-cursor-stream cursor)
         (loop for shift below ,bytes sum (ash (logical-read-u8 cursor) (* 8 shift)))
         (prog1 (,vector-reader (logical-cursor-bytes cursor) (logical-cursor-offset cursor))
           (incf (logical-cursor-offset cursor) ,bytes)))))

(define-logical-int-reader logical-read-u16 2 wal-u16)
(define-logical-int-reader logical-read-u32 4 wal-u32)
(define-logical-int-reader logical-read-u64 8 wal-u64)

(defun logical-read-octets (cursor count)
  (logical-cursor-require cursor count)
  (let ((bytes (if (logical-cursor-stream cursor)
                   (let ((result (make-array count :element-type '(unsigned-byte 8))))
                     (unless (= (read-sequence result (logical-cursor-stream cursor)) count)
                       (error "truncated logical row-change payload"))
                     result)
                   (subseq (logical-cursor-bytes cursor) (logical-cursor-offset cursor)
                           (+ (logical-cursor-offset cursor) count)))))
    (incf (logical-cursor-offset cursor) count)
    bytes))

(defun logical-read-string-u32 (cursor)
  (sb-ext:octets-to-string (logical-read-octets cursor (logical-read-u32 cursor))
                           :external-format :utf-8))

(defun logical-u32-signed (value)
  (if (logbitp 31 value) (- value #x100000000) value))

(defun logical-u64-signed (value)
  (if (logbitp 63 value) (- value #x10000000000000000) value))

(defun classify-logical-transaction-change (change &optional schema-contract-p)
  "Report staged DDL, accepting only operations that may share an XID."
  (case (logical-change-kind change)
    ((:insert :update :delete :truncate) :row)
    (:transaction-ddl (if schema-contract-p :schema-contract :transaction-ddl))
    (otherwise (error "catalog event appears in a transactional row-change record"))))
