;;;; heapam.lisp -- heap tuples on pages: form, deform, insert, delete-mark,
;;;; scan, lazy pruning.

(in-package #:pg)

;; pg-column is defined by the later catalog component in pg.asd.
(declaim (notinline pg-column-type pg-column-missing-value))

(declaim (ftype function sql-varlena-array-encode sql-varlena-array-decode))

(defvar *datum-origin-capture* nil
  "When true, retain detached compression provenance for query projection.")

(defvar *query-row-origins* nil
  "Per-slot compression provenance for the row currently emitted.")

(defvar *query-row-presence* nil)

(defstruct datum-origin compressed external-p descriptor)

(defstruct htup
  block
  offnum
  ctid-block
  ctid-offnum
  xmin
  xmax
  cid
  infomask
  values
  physical-compressed
  origins)

;;; The PostgreSQL FSM is persisted in a separate relation fork. Keep the MVP's
;;; page-space candidates in memory and rebuild them once per relation after a
;;; restart. Buckets are lower bounds, so a candidate is never reported as
;;; having more space than it actually does.
(defconstant +heap-fsm-category-count+ 256)
(defconstant +heap-fsm-category-size+ (/ +blcksz+ +heap-fsm-category-count+))

(defstruct heap-fsm-page
  block capacity previous next)

(defstruct heap-fsm
  (buckets (make-hash-table :test #'eql))
  (pages (make-hash-table :test #'eql))
  spare-page bulk-target
  (nonempty-categories (make-array +heap-fsm-category-count+
                                   :initial-element 0)))

(defvar *heap-fsms* (make-hash-table :test #'eql))
(defvar *heap-fsm-lock*
  (sb-thread:make-mutex :name "pg heap FSM"))

(defun heap-fsm-category (space)
  (min (1- +heap-fsm-category-count+)
       (floor (max 0 space) +heap-fsm-category-size+)))

(defun heap-page-insert-capacity (page &optional (reuse-start-slot 1))
  "Return free bytes plus one line pointer if an LP_UNUSED slot remains."
  (+ (page-free-space page)
     (if (page-first-unused-slot page reuse-start-slot) +size-of-item-id+ 0)))

(defun heap-fsm-forget (relfilenode)
  (sb-thread:with-mutex (*heap-fsm-lock*)
    (remhash relfilenode *heap-fsms*))
  (values))

(defun heap-fsm-unlink-page (fsm page)
  "Detach PAGE from its exact-space bucket, keeping the block lookup intact.
The in-memory FSM keeps candidates in most-recent order within each bucket.
Back-links avoid a linear search on removal. PostgreSQL's on-disk FSM uses
a max tree over approximate categories instead of these exact-space buckets."
  (let ((space (heap-fsm-page-capacity page))
        (previous (heap-fsm-page-previous page))
        (next (heap-fsm-page-next page))
        (buckets (heap-fsm-buckets fsm)))
    (cond (previous (setf (heap-fsm-page-next previous) next))
          (next (setf (gethash space buckets) next))
          (t (remhash space buckets)
             (decf (aref (heap-fsm-nonempty-categories fsm) (heap-fsm-category space)))))
    (when next
      (setf (heap-fsm-page-previous next) previous))
    (setf (heap-fsm-page-previous page) nil
          (heap-fsm-page-next page) nil)))

(defun heap-fsm-drop-page (fsm page)
  "Remove the block lookup and keep one detached page entry for reuse."
  (remhash (heap-fsm-page-block page) (heap-fsm-pages fsm))
  (setf (heap-fsm-spare-page fsm) page))

(defun heap-fsm-record-page-unlocked (fsm block space)
  (let* ((pages (heap-fsm-pages fsm))
         (buckets (heap-fsm-buckets fsm))
         (page (gethash block pages)))
    (when page
      (heap-fsm-unlink-page fsm page))
    (cond ((plusp space)
           (unless page
             (setf page (or (heap-fsm-spare-page fsm) (make-heap-fsm-page))
                   (heap-fsm-spare-page fsm) nil
                   (gethash block pages) page
                   (heap-fsm-page-block page) block))
           (let ((head (gethash space buckets)))
             (if head
                 (setf (heap-fsm-page-previous head) page)
                 (incf (aref (heap-fsm-nonempty-categories fsm) (heap-fsm-category space))))
             (setf (heap-fsm-page-capacity page) space
                   (heap-fsm-page-next page) head
                   (gethash space buckets) page)))
          (page (heap-fsm-drop-page fsm page))))
  (values))

(defun heap-fsm-record-page (fsm block space &optional bulk-p)
  "Record BLOCK's current free space, removing its previous category first."
  (sb-thread:with-mutex (*heap-fsm-lock*)
    (heap-fsm-record-page-unlocked fsm block space)
    (when bulk-p (setf (heap-fsm-bulk-target fsm) block))))

(defun heap-fsm-take-page (fsm space-needed &optional bulk-p)
  "Remove a candidate and return its block and estimated capacity.
As in RelationGetBufferForTuple, try the last bulk target first. When
switching pages for a batch, look for room for four similar tuples to
avoid dirtying a whole page for each tiny hole. Cap that preference
at 1/32 page. Smaller writes can still use every recorded gap."
  (sb-thread:with-mutex (*heap-fsm-lock*)
    (flet ((take (page)
             (heap-fsm-unlink-page fsm page)
             (heap-fsm-drop-page fsm page)
             (return-from heap-fsm-take-page
               (values (heap-fsm-page-block page) (heap-fsm-page-capacity page)))))
      (when bulk-p
        (let ((target (gethash (heap-fsm-bulk-target fsm) (heap-fsm-pages fsm))))
          (when (and target (>= (heap-fsm-page-capacity target) space-needed))
            (take target))))
      (let* ((minimum-space (max 0 space-needed (if bulk-p (min (* 4 space-needed) (/ +blcksz+ 32)) 0)))
             (minimum-category (floor minimum-space +heap-fsm-category-size+)))
        (loop for category from minimum-category below +heap-fsm-category-count+
              when (plusp (aref (heap-fsm-nonempty-categories fsm) category))
                do (loop for space from (max minimum-space (* category +heap-fsm-category-size+))
                           below (* (1+ category) +heap-fsm-category-size+)
                         for page = (gethash space (heap-fsm-buckets fsm))
                         when page do (take page)))))))

(defun heap-fsm-for-relation (relfilenode)
  (or (sb-thread:with-mutex (*heap-fsm-lock*)
        (gethash relfilenode *heap-fsms*))
      (let* ((fsm (make-heap-fsm))
             (nblocks (buf-nblocks relfilenode))
             (scratch (when (> nblocks 3) (make-page))))
        ;; The initial inventory needs only each page's free-space capacity.
        ;; One private miss buffer avoids an owned 8 KiB copy per page while
        ;; preserving WAL-visible page selection and borrow cleanup.
        (dotimes (block nblocks)
          (with-buf-read-page (page relfilenode block :main scratch)
            (when page
              (heap-fsm-record-page-unlocked
               fsm block (heap-page-insert-capacity page)))))
        (sb-thread:with-mutex (*heap-fsm-lock*)
          (or (gethash relfilenode *heap-fsms*)
              (setf (gethash relfilenode *heap-fsms*) fsm))))))

(defmacro define-heap-array-types (&rest elements)
  "Project the supported array element types into the heap codec's layout tables."
  (let ((entries
          (loop for element in elements
                for array = (or (sql-array-type element)
                                (error "no SQL array type for ~a" element))
                collect (list element array (type-oid element)
                              (sql-expression-type-length element)
                              (ecase (sql-type-alignment-code array) (#\i 4) (#\d 8))))))
    `(progn
       (defun heap-varlena-array-element-type (type)
         (case type
           ,@(loop for (element array) in entries collect (list array element))))
       (defun heap-varlena-alignment (type)
         (case type
           ,@(loop for (nil array nil nil alignment) in entries
                   when (/= alignment 4) collect (list array alignment))
           (otherwise 4)))
       (defun sql-array-fixed-element-width (type)
         (case type
           ,@(loop for (element nil nil width) in entries
                   when (plusp width) collect (list element width))))
       (defun sql-varlena-array-element-oid (type)
         (ecase type
           ,@(loop for (element nil oid) in entries collect (list element oid)))))))

(define-heap-array-types :bytea :json :jsonb :bool :int2 :int4 :int8 :text :varchar :uuid :bit :varbit :inet :oid :xid :oid8 :xid8 :pg-lsn :regcollation :name)

(defun heap-varlena-type-p (type)
  "Recognize the variable-width types implemented by the physical heap codec."
  (or (member type '(:varchar :text :json :jsonb :bytea :inet :numeric :bit :varbit))
      (heap-varlena-array-element-type type)))

(defun heap-encode-bit-payload (bits)
  "Store the little-endian bit count followed by PostgreSQL's MSB-first bytes."
  (let* ((count (length bits))
         (payload (make-array (+ 4 (ceiling count 8)) :element-type '(unsigned-byte 8)
                                                      :initial-element 0)))
    (page-set-u32 payload 0 count)
    (pack-sql-bit-bytes bits payload 4)))

(defun heap-decode-bit-payload (payload)
  (let ((count (when (>= (length payload) 4) (page-u32 payload 0))))
    (unless (and count (<= count +sql-bit-max-input-length+)
                 (= (length payload) (+ 4 (ceiling count 8))))
      (ereport "XX001" "invalid stored bit string length"))
    (unpack-sql-bit-bytes payload 4 count)))

(defun heap-encode-inet-payload (value)
  "Encode PostgreSQL's family, prefix length and address varlena payload."
  (multiple-value-bind (address prefix) (sql-inet-parts value)
    (let ((payload (make-array (+ 2 (length address)) :element-type '(unsigned-byte 8))))
      (setf (aref payload 0) (if (= (length address) 4) 2 3)
            (aref payload 1) prefix)
      (replace payload address :start1 2))))

(defun heap-decode-inet-payload (payload)
  "Validate and decode an IPv4 or IPv6 heap value."
  (let ((width (and (>= (length payload) 2)
                    (case (aref payload 0) (2 4) (3 16)))))
    (unless (and width (= (length payload) (+ 2 width))
                 (<= (aref payload 1) (* 8 width)))
      (ereport "XX001" "invalid stored inet payload"))
    (make-sql-inet :address (subseq payload 2) :prefix (aref payload 1))))

(defun heap-decode-varlena-payload (payload type)
  "Interpret already validated inline or detoasted bytes for a stored type."
  (case type
    (:bytea payload)
    (:inet (heap-decode-inet-payload payload))
    (:jsonb (sql-jsonb-from-octets payload))
    (:numeric (sql-numeric-from-varlena-payload payload))
    ((:bit :varbit) (heap-decode-bit-payload payload))
    ((:varchar :text :json) (bytes->string payload :compact-ascii-p t))
    (otherwise
     (let ((element (heap-varlena-array-element-type type)))
       (unless element (ereport "XX001" "stored value has unsupported type"))
       (sql-varlena-array-decode payload element)))))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defparameter *fixed-heap-readers*
    '((:bool heap-read-bool) (:uuid sql-uuid-from-octets) (:name heap-read-name)
      (:int2 heap-read-int2) (:int4 heap-read-int4) (:int8 heap-read-int8)
      (:oid page-u32) (:xid page-u32) (:regcollation page-u32)
      (:oid8 page-u64) (:xid8 page-u64) (:pg-lsn page-u64)
      (:float4 heap-read-float4) (:float8 heap-read-float8)
      (:date heap-read-int4) (:time heap-read-int8) (:timetz heap-read-timetz)
      (:timestamp heap-read-int8) (:timestamptz heap-read-int8) (:interval heap-read-interval))
    "Compile the same fixed-width readers into precomputed layouts and the null-aware decoder."))

(defmacro define-heap-column-layout ()
  "Compile registry metadata for the heap codec's fixed-width scalar types."
  `(progn
     (defun column-align (col)
       (let ((type (pg-column-type col)))
         (case type
           ,@(loop for (type) in *fixed-heap-readers*
                   collect (list type (ecase (sql-type-alignment-code type)
                                        (#\c 1) (#\s 2) (#\i 4) (#\d 8))))
           (otherwise
            (if (heap-varlena-type-p type)
                (heap-varlena-alignment type)
                1)))))
     (defun column-fixed-size (col)
       (case (pg-column-type col)
         ,@(loop for (type) in *fixed-heap-readers*
                 collect (list type (sql-expression-type-length type)))))
     (defun fixed-heap-column-reader (column)
       (case (pg-column-type column)
         ,@(loop for (type reader) in *fixed-heap-readers*
                 collect `(,type #',reader))))))

(define-heap-column-layout)

(defconstant +vartag-ondisk-oid+ 18)

(defconstant +vartag-ondisk-oid8+ 4)

(defconstant +external-varlena-fixed-size+ 14)

;; Physical on-disk TOAST descriptor (varatt_external_oid / _oid8 in
;; varatt.h), not the value it references. RAW-SIZE is the original size
;; including the four-byte header; EXTERNAL-INFO holds the saved size without
;; that header in its low 30 bits and the compression method in its high two.
;; VALUE-ID identifies the value in the TOAST table, RELATION-ID identifies the
;; table, and ID-WIDTH selects a 4- or 8-byte value ID. These are copied scalar
;; fields; the descriptor owns neither TOAST storage nor materialized data.
;; The codec preserves the fields as opaque bits and checks their widths, not
;; whether sizes, compression method, or IDs describe a valid TOAST value.

(defstruct heap-external-varlena
  raw-size external-info value-id relation-id id-width)

;; PAYLOAD is the PostgreSQL tcinfo word followed by a PGLZ stream.
(defstruct heap-compressed-varlena payload)

(defun make-owned-datum-origin (external-p payload descriptor)
  "Detach both octet sequences. COPY-DATUM-ORIGIN only copies the structure,
leaving the compressed payload and the TOAST descriptor shared."
  (make-datum-origin :external-p external-p
                     :compressed (and payload (make-heap-compressed-varlena :payload (copy-seq payload)))
                     :descriptor (and descriptor (copy-seq descriptor))))

(defun copy-owned-datum-origin (origin)
  "Keep a scalar subquery result independent of the current heap row."
  (when origin
    (let ((compressed (datum-origin-compressed origin)))
      (make-owned-datum-origin (datum-origin-external-p origin)
                               (and compressed (heap-compressed-varlena-payload compressed))
                               (datum-origin-descriptor origin)))))

(defun heap-tuple-header-size (values)
  "Reserve a null bitmap only when the tuple actually contains SQL NULL."
  (maxalign (+ +size-of-heap-tuple-header+
               (if (find +null+ values :test #'eq) (ceiling (length values) 8) 0))))

(defun plain-varlena-header-size (column length)
  "A short header is allowed only when the payload fits and storage
permits packing. LENGTH does not include any header bytes."
  (if (and (<= length 126) (not (char= (pg-column-effective-storage column) #\p))) 1 4))

(defun heap-varlena-header-size (value data column)
  "Return the header bytes to add to encoded DATA. An external descriptor carries its header."
  (cond ((heap-external-varlena-p value) 0)
        ((heap-compressed-varlena-p value) 4)
        (t (plain-varlena-header-size column (length data)))))

(defun heap-encode-text-with-scratch (value scratch index)
  "Encode one bounded text value into caller-owned storage for this tuple.
Keep the encoder's simple octet vector and reuse the displaced view to
expose exactly the bytes written for the current value."
  (let* ((needed (* 4 (length value)))
         (span (aref scratch index)))
    (unless (and span (>= (length (car span)) needed))
      (let ((bytes (make-array needed :element-type '(unsigned-byte 8))))
        (setf span (cons bytes (make-array needed :element-type '(unsigned-byte 8)
                                                  :displaced-to bytes :fill-pointer 0))
              (aref scratch index) span)))
    (let ((end (try-copy-utf8-string-to-octets value (car span) 0 (length (car span)))))
      (if end
          (progn
            (setf (fill-pointer (cdr span)) end)
            (cdr span))
          (string->bytes value)))))

(defun heap-encode-varlena-payload (value type &optional text-scratch slot)
  "Encode a non-NULL logical datum without its varlena header.
BYTEA may alias VALUE. A text result using TEXT-SCRATCH is valid until
the next write to SLOT. The caller handles TOAST and compression."
  (case type
    (:bytea (check-type value (vector (unsigned-byte 8))) value)
    (:jsonb (sql-jsonb-to-octets value))
    (:inet (heap-encode-inet-payload value))
    (:numeric (sql-numeric-to-varlena-payload value))
    ((:bit :varbit) (heap-encode-bit-payload value))
    (otherwise
     (let ((element (heap-varlena-array-element-type type)))
       (cond (element (sql-varlena-array-encode value element))
             (text-scratch (heap-encode-text-with-scratch value text-scratch slot))
             (t (string->bytes value)))))))

(defun heap-tuple-layout (values columns &optional cached-varlena scratch text-scratch)
  "Compute the exact physical layout used to form a heap tuple.
Return size, attribute offsets, encoded varlena data, infomask and header size.
CACHED-VARLENA, when supplied, must correspond to the same columns and unchanged
inline values at each cached index. Clear an entry when its inline value or type
changes; external descriptors are always encoded afresh. The cache vector is
copied, but its payloads are not: inline bytea payloads may alias VALUES and
must remain stable while the layout is used. SCRATCH, when supplied, holds
caller-owned offset and varlena vectors that can be overwritten next time.
TEXT-SCRATCH provides reusable octet storage for bounded inline strings.
Its encoded payloads are valid until the caller reuses that scratch."
  (let* ((natts (length columns))
         (hoff (heap-tuple-header-size values))
         (offsets (if scratch (fill (car scratch) nil)
                      (make-array natts :initial-element nil)))
         (varlena-data (cond ((and scratch cached-varlena) (replace (cdr scratch) cached-varlena))
                             (cached-varlena (copy-seq cached-varlena))
                             (scratch (fill (cdr scratch) nil))
                             (t (make-array natts :initial-element nil))))
         (cursor hoff)
         (infomask 0)
         (has-null nil)
         (has-external nil)
         (has-varwidth nil))
    (loop for i from 0 below natts
          for v = (aref values i)
          for col = (aref columns i)
          for type = (pg-column-type col)
          for null-p = (eq v +null+)
          ;; Preserve the variable-width flag even for a NULL attribute.
          for varlena-p = (and (or (not null-p) (not has-varwidth))
                               (heap-varlena-type-p type))
          for external-p = (and (not null-p) (heap-external-varlena-p v))
          do (when varlena-p (setf has-varwidth t))
             (when external-p (setf has-external t))
             (cond
               (null-p (setf has-null t))
               (t
                (when varlena-p
                  (setf (aref varlena-data i)
                        (if external-p
                            (heap-encode-external-varlena v)
                            (or (and (heap-compressed-varlena-p v) (heap-compressed-varlena-payload v))
                                (aref varlena-data i)
                                (heap-encode-varlena-payload v type text-scratch i)))))
                (let* ((data (aref varlena-data i))
                       (header-size (and varlena-p (heap-varlena-header-size v data col))))
                  (when (or (null header-size) (= header-size 4))
                    (setf cursor (align-up cursor (column-align col))))
                  (setf (aref offsets i) cursor)
                  (incf cursor (if header-size (+ header-size (length data))
                                   (column-fixed-size col)))))))
    (when has-null (setf infomask (logior infomask +heap-hasnull+)))
    ;; Keep the flag behavior for a value vector longer than its columns.
    (when (or has-external
              (loop for index from natts below (length values)
                      thereis (heap-external-varlena-p (aref values index))))
      (setf infomask (logior infomask +heap-hasexternal+)))
    (when has-varwidth
      (setf infomask (logior infomask +heap-hasvarwidth+)))
    (values cursor offsets varlena-data infomask hoff)))

(defun heap-write-name (value bytes start)
  "Copy a normalized name into a zero-filled NameData field."
  (let ((data (string->bytes value)))
    (unless (< (length data) (sql-expression-type-length :name))
      (ereport "XX000" "unclipped name datum"))
    (replace bytes data :start1 start)))

(defun heap-read-name (bytes start)
  "Read a bounded NameData field whose enclosing layout has validated its width."
  (let ((end (position 0 bytes :start start :end (+ start (sql-expression-type-length :name)))))
    (unless end (ereport "XX001" "unterminated name datum"))
    (bytes->string bytes :start start :end end)))

(defun write-heap-tuple-header (bytes xmin xmax cid block off natts infomask hoff)
  ;; HeapTupleHeaderData stores 32-bit TransactionIds. The allocator keeps
  ;; full XIDs and advances the epoch when these low 32 bits wrap.
  (page-set-u32 bytes +heap-tuple-xmin-off+ (xid32-of xmin))
  (page-set-u32 bytes +heap-tuple-xmax-off+ (xid32-of xmax))
  (page-set-u32 bytes +heap-tuple-cid-off+ cid)
  (page-set-u32 bytes +heap-tuple-ctid-block-off+ block)
  (page-set-u16 bytes +heap-tuple-ctid-offnum-off+ off)
  (page-set-u16 bytes +heap-tuple-natts-off+ natts)
  (page-set-u16 bytes +heap-tuple-infomask-off+ infomask)
  (setf (aref bytes +heap-tuple-hoff-off+) hoff)
  bytes)

(defun fill-heap-tuple (bytes values columns offsets varlena-data)
  "Fill attributes and the NULL bitmap in a zeroed tuple body, as in heap_fill_tuple."
  (loop for i from 0 below (length columns)
        for v = (aref values i)
        for off = (aref offsets i)
        for col = (aref columns i)
        do (if (eq v +null+)
               (let ((byte-index (+ +size-of-heap-tuple-header+ (floor i 8))))
                 (setf (aref bytes byte-index)
                       (logior (aref bytes byte-index) (ash 1 (mod i 8)))))
               (case (pg-column-type col)
                 (:timetz
                  (page-set-u64 bytes off (logand (sql-timetz-microseconds v) #xffffffffffffffff))
                  (page-set-u32 bytes (+ off 8) (logand (sql-timetz-zone-west v) #xffffffff)))
                 (:interval
                  (page-set-u64 bytes off (logand (sql-interval-microseconds v) #xffffffffffffffff))
                  (page-set-u32 bytes (+ off 8) (logand (sql-interval-days v) #xffffffff))
                  (page-set-u32 bytes (+ off 12) (logand (sql-interval-months v) #xffffffff)))
                 (:float4 (page-set-u32 bytes off (sql-float-bits v :float4)))
                 (:float8 (page-set-u64 bytes off (sql-float-bits v :float8)))
                 (:bool (setf (aref bytes off) (if v 1 0)))
                 (:uuid (sql-uuid-copy-octets v bytes off))
                 (:name (heap-write-name v bytes off))
                 (:int2
                  (page-set-u16 bytes off (logand v #xffff)))
                 ((:oid :xid :regcollation)
                  (check-type v (unsigned-byte 32))
                  (page-set-u32 bytes off v))
                 ((:oid8 :xid8 :pg-lsn)
                  (check-type v (unsigned-byte 64))
                  (page-set-u64 bytes off v))
                 ((:int4 :date)
                  (page-set-u32 bytes off (logand v #xFFFFFFFF)))
                 ((:int8 :time :timestamp :timestamptz)
                  (page-set-u64 bytes off (logand v #xFFFFFFFFFFFFFFFF)))
                 (otherwise
                  (when (heap-varlena-type-p (pg-column-type col))
                    (let ((data (aref varlena-data i)))
                      (ecase (heap-varlena-header-size v data col)
                        (0 (replace bytes data :start1 off))
                        (1
                         (setf (aref bytes off) (logior (ash (1+ (length data)) 1) 1))
                         (replace bytes data :start1 (1+ off)))
                        (4
                         (page-set-u32 bytes off (logior (ash (+ 4 (length data)) 2)
                                                         (if (heap-compressed-varlena-p v) 2 0)))
                         (replace bytes data :start1 (+ off 4))))))))))
  bytes)

(defun zeroed-heap-tuple-buffer (size destination)
  "Reset every byte, including alignment padding. Reuse an exact-sized
private buffer only after the previous row has been copied."
  (if (and destination (= (length destination) size))
      (fill destination 0)
      (make-array size :element-type '(unsigned-byte 8) :initial-element 0)))

(defun form-heap-tuple (values columns xmin xmax cid block off &optional return-varlena-p layout-scratch destination text-scratch cached-varlena)
  "Build a HeapTupleHeaderData + null bitmap + attribute data byte vector.
Inline :bytea values are octet vectors copied into the returned tuple; callers
must keep them stable during this call. :varchar, :text, :json, :jsonb, :bytea and :numeric may instead be
physical external descriptors, written unaligned with HEAP_HASEXTERNAL set.
This codec does not create or fetch TOAST data. RETURN-VARLENA-P also returns
the encoded varlena payloads for reuse within this row. A caller supplying
LAYOUT-SCRATCH may reuse it once it has consumed the returned payloads.
An octet DESTINATION must be private and disjoint from the input payloads.
Reuse it when its size matches exactly, or allocate without changing it.
TEXT-SCRATCH may reuse bounded inline text encodings when no payloads are returned.
CACHED-VARLENA follows the same contract as in HEAP-TUPLE-LAYOUT."
  (multiple-value-bind (cursor offsets varlena-data infomask hoff)
      (heap-tuple-layout values columns cached-varlena layout-scratch (unless return-varlena-p text-scratch))
    (let ((bytes (zeroed-heap-tuple-buffer cursor destination)))
      (write-heap-tuple-header bytes xmin xmax cid block off (length columns) infomask hoff)
      (fill-heap-tuple bytes values columns offsets varlena-data)
      (if return-varlena-p (values bytes varlena-data) bytes))))

(defun heap-batch-text-layout (text column scratch slot offsets data short aligned)
  "Update only the last attribute and return the new tuple size."
  (let* ((payload (heap-encode-text-with-scratch text scratch slot))
         (header (plain-varlena-header-size column (length payload)))
         (start (if (= header 1) short aligned)))
    (setf (svref offsets slot) start (svref data slot) payload)
    (+ start header (length payload))))

(defun make-heap-batch-writer (columns xid cid scratch &optional text-scratch)
  "Cache the fixed prefix of a heap tuple. A single trailing text field
can change its length and header without moving the preceding attributes.
Keep the general encoder's scratch separate for NULLs and TOAST values.
A destination is private until page insertion has copied the tuple."
  (let* ((width (length columns))
         (last (1- width))
         (tail (and text-scratch (plusp width)
                    (member (pg-column-type (aref columns last)) '(:text :varchar))
                    (aref columns last))))
    (flet ((encode (values destination)
             (form-heap-tuple values columns xid 0 cid 0 0 nil scratch destination text-scratch)))
      (unless (loop for i below (if tail last width) always (column-fixed-size (aref columns i)))
        (return-from make-heap-batch-writer #'encode))
      (let ((sample (make-array width :initial-element 0)))
        (when tail (setf (svref sample last) ""))
        (multiple-value-bind (size offsets data mask hoff) (heap-tuple-layout sample columns)
          (let* ((short (when tail (svref offsets last)))
                 (aligned (when tail (align-up short (column-align tail))))
                 (template (make-array (or aligned size) :element-type '(unsigned-byte 8)
                                                         :initial-element 0)))
            (write-heap-tuple-header template xid 0 cid 0 0 width mask hoff)
            (lambda (values destination)
              (block write-row
                (when (or (find +null+ values) (and tail (not (stringp (aref values last)))))
                  (return-from write-row (encode values destination)))
                (let* ((end (if tail (heap-batch-text-layout (aref values last) tail text-scratch
                                                             last offsets data short aligned)
                                size))
                       (bytes (if (and destination (= (length destination) end))
                                  destination
                                  (make-array end :element-type '(unsigned-byte 8)))))
                  (replace bytes template)
                  (fill-heap-tuple bytes values columns offsets data))))))))))

(defun heap-encode-external-varlena (pointer)
  "Return a fresh little-endian physical descriptor, validating field widths.
The external header and tag precede unaligned fields; no TOAST semantic
validation, allocation, or materialization is performed."
  (let* ((width (heap-external-varlena-id-width pointer))
         (raw (heap-external-varlena-raw-size pointer))
         (info (heap-external-varlena-external-info pointer))
         (id (heap-external-varlena-value-id pointer))
         (relation (heap-external-varlena-relation-id pointer)))
    (unless (and (member width '(4 8))
                 (typep raw '(unsigned-byte 32))
                 (typep info '(unsigned-byte 32))
                 (typep relation '(unsigned-byte 32))
                 (integerp id) (<= 0 id) (< id (ash 1 (* 8 width))))
      (error "Invalid external varlena fields"))
    (let ((bytes (make-array (+ +external-varlena-fixed-size+ width) :element-type '(unsigned-byte 8)
                                                                     :initial-element 0)))
      (setf (aref bytes 0) 1
            (aref bytes 1) (if (= width 4) +vartag-ondisk-oid+ +vartag-ondisk-oid8+))
      (page-set-u32 bytes 2 raw)
      (page-set-u32 bytes 6 info)
      (if (= width 4)
          (page-set-u32 bytes 10 id)
          (page-set-u64 bytes 10 id))
      (page-set-u32 bytes (+ 10 width) relation)
      bytes)))

(defun heap-decode-external-varlena (bytes offset &optional (limit (length bytes)))
  "Decode an on-disk descriptor at OFFSET and return it and its exclusive end.
Check the header, supported tag, and bounds; preserve field bits without
validating TOAST semantics. The result does not retain or own BYTES."
  (unless (and (integerp offset) (<= 0 offset)
               (<= (+ offset 2) limit)
               (= (aref bytes offset) 1))
    (error "Invalid external varlena header"))
  (let* ((tag (aref bytes (1+ offset)))
         (width (cond ((= tag +vartag-ondisk-oid+) 4)
                      ((= tag +vartag-ondisk-oid8+) 8)
                      (t (error "Unsupported external varlena tag"))))
         (end (+ offset +external-varlena-fixed-size+ width)))
    (when (> end limit)
      (error "Truncated external varlena"))
    (values (make-heap-external-varlena
             :raw-size (page-u32 bytes (+ offset 2))
             :external-info (page-u32 bytes (+ offset 6))
             :value-id (if (= width 4) (page-u32 bytes (+ offset 10))
                           (page-u64 bytes (+ offset 10)))
             :relation-id (page-u32 bytes (+ offset 10 width))
             :id-width width)
            end)))

(defstruct (heap-inline-octet-count (:constructor make-heap-inline-octet-count (size)))
  "The byte count of a varlena datum for callers that need only its size."
  (size 0 :type fixnum :read-only t))

(defun toast-assemble-chunks (chunks size chunk-size &key (offset 0) (length (- size offset))
                                                       validate-only)
  "Validate the selected TOAST chunks and return a fresh copy of the requested slice.
CHUNKS contains ordered (sequence . octet-vector) pairs covering the slice.
VALIDATE-ONLY performs the same bounds, sequence, octet and length checks,
returns NIL, and does not allocate the result vector. In this mode, a chunk
may provide the validated byte length of an inline datum instead of its data."
  (unless (and (typep size '(integer 0 1073741823))
               (typep chunk-size '(integer 1 *))
               (typep offset '(integer 0 *))
               (typep length '(integer 0 *))
               (<= (+ offset length) size))
    (error "Invalid TOAST slice bounds"))
  (unless (and (listp chunks)
               (or (null chunks)
                   (handler-case (list-length chunks) (type-error () nil))))
    (ereport "XX001" "invalid TOAST chunk list"))
  (let* ((total (ceiling size chunk-size))
         (first (floor offset chunk-size))
         (last (if (zerop length) (1- first) (floor (1- (+ offset length)) chunk-size)))
         (expected first))
    (dolist (chunk chunks)
      (unless (consp chunk)
        (ereport "XX001" "invalid TOAST chunk"))
      (let* ((sequence (car chunk))
             (data (cdr chunk))
             (expected-size (if (= expected (1- total))
                                (- size (* expected chunk-size))
                                chunk-size)))
        (unless (and (eql sequence expected) (<= expected last)
                     (if (and validate-only (heap-inline-octet-count-p data))
                         (= (heap-inline-octet-count-size data) expected-size)
                         (and (vectorp data)
                              (= (length data) expected-size)
                              (or (typep data '(vector (unsigned-byte 8)))
                                  (every (lambda (octet) (typep octet '(unsigned-byte 8))) data)))))
          (ereport "XX001" "invalid TOAST chunk ~a" sequence))
        (incf expected)))
    (unless (= expected (1+ last))
      (ereport "XX001" "missing TOAST chunk ~a" expected))
    (unless validate-only
      (let ((result (make-array length :element-type '(unsigned-byte 8))))
        (dolist (chunk chunks)
          (let* ((chunk-start (* (car chunk) chunk-size))
                 (copy-start (max offset chunk-start))
                 (copy-end (min (+ offset length) (+ chunk-start (length (cdr chunk))))))
            (replace result (cdr chunk) :start1 (- copy-start offset)
                                        :start2 (- copy-start chunk-start)
                                        :end2 (- copy-end chunk-start))))
        result))))

#+sbcl
(declaim (sb-ext:maybe-inline heap-inline-varlena-range))

(defun heap-inline-varlena-range (bytes offset &optional (limit (length bytes)) decline-p)
  "Return inclusive start and exclusive end offsets into BYTES, without copying.
Accept only little-endian inline short or uncompressed four-byte headers;
reject external and compressed datums and lengths outside BYTES.
With DECLINE-P return NIL for missing headers or non-inline values so
scan predicates can request ordinary deformation and TOAST handling."
  (when (>= offset limit)
    (when decline-p (return-from heap-inline-varlena-range nil))
    (error "Truncated varlena header"))
  (let* ((header (aref bytes offset))
         (shortp (oddp header)))
    (when (or (= header 1) (and (not shortp) (logbitp 1 header)))
      (when decline-p (return-from heap-inline-varlena-range nil))
      (error "Unsupported external or compressed varlena datum"))
    (unless (or shortp (<= (+ offset 4) limit))
      (error "Truncated varlena header"))
    (let* ((header-size (if shortp 1 4))
           (total (if shortp (ash header -1) (ash (page-u32 bytes offset) -2)))
           (end (+ offset total)))
      (unless (and (>= total header-size) (<= end limit))
        (error "Invalid varlena length"))
      (values (+ offset header-size) end))))

(defun heap-decode-inline-compressed (bytes offset &optional (limit (length bytes)))
  "Decode one aligned inline PGLZ datum and return its bytes and physical end."
  (unless (<= (+ offset 8) limit)
    (ereport "XX001" "truncated compressed varlena"))
  (let* ((header (page-u32 bytes offset))
         (total (ash header -2))
         (end (+ offset total))
         (info (page-u32 bytes (+ offset 4)))
         (raw-size (logand info #x3fffffff)))
    (unless (and (= (logand header 3) 2) (> total 8)
                 (<= end limit) (zerop (ash info -30))
                 (> raw-size 0))
      (ereport "XX001" "invalid compressed varlena"))
    (values (pglz-decompress bytes raw-size :start (+ offset 8) :end end) end)))

(declaim (inline heap-inline-raw-size))

(defun heap-inline-raw-size (start end)
  "Normalize the header to four bytes even for short inline datums, as
toast_raw_datum_size does before applying the ANALYZE width limit."
  (+ 4 (- end start)))

(defun heap-inline-varlena-bytes (bytes offset &optional (limit (length bytes)))
  "Return a fresh uncompressed payload and the physical end of an inline datum."
  (if (= (logand (aref bytes offset) 3) 2)
      (heap-decode-inline-compressed bytes offset limit)
      (multiple-value-bind (start end) (heap-inline-varlena-range bytes offset limit)
        (values (subseq bytes start end) end))))

(defparameter +short-heap-inline-octet-counts+
  (map 'simple-vector #'make-heap-inline-octet-count
       (loop for size below 256 collect size))
  "Reuse the immutable scan value for common inline lengths.")

(declaim (inline heap-inline-octet-count-for-size))

(defun heap-inline-octet-count-for-size (size)
  (if (typep size '(unsigned-byte 8))
      (svref +short-heap-inline-octet-counts+ size)
      (make-heap-inline-octet-count size)))

(defstruct (heap-inline-character-count (:constructor make-heap-inline-character-count (size)))
  "A scan-private count for text whose only consumers need its character length."
  (size 0 :type fixnum :read-only t))

(defun heap-text-character-count (bytes start end)
  "Count a bounded inline UTF-8 span. Keep the ordinary decoder's error reporting."
  (when (and (typep bytes '(simple-array (unsigned-byte 8) (*)))
             (<= 0 start end (length bytes)))
    (cond ((%octet-span-ascii-p bytes start end)
           (return-from heap-text-character-count (make-heap-inline-character-count (- end start))))
          ((%multibyte-utf8-span-valid-p bytes start end)
           (return-from heap-text-character-count
             (make-heap-inline-character-count (%utf8-span-scalar-count bytes start end))))))
  (bytes->string bytes :start start :end end))

#+sbcl
(declaim (sb-ext:maybe-inline heap-varlena-physical-end-and-raw-size))

(defun heap-varlena-physical-end-and-raw-size (bytes offset &optional (limit (length bytes)))
  "Return an inline or external datum's physical end and uncompressed datum size."
  (cond ((= (aref bytes offset) 1)
         (multiple-value-bind (pointer end) (heap-decode-external-varlena bytes offset limit)
           (values end (heap-external-varlena-raw-size pointer))))
        ((= (logand (aref bytes offset) 3) 2)
         (unless (<= (+ offset 8) limit) (ereport "XX001" "truncated compressed varlena"))
         (let* ((total (ash (page-u32 bytes offset) -2))
                (info (page-u32 bytes (+ offset 4)))
                (end (+ offset total)))
           (unless (and (> total 8) (<= end limit) (zerop (ash info -30))
                        (> (logand info #x3fffffff) 0))
             (ereport "XX001" "invalid compressed varlena"))
           (values end (+ 4 (logand info #x3fffffff)))))
        (t (multiple-value-bind (start end) (heap-inline-varlena-range bytes offset limit)
             (values end (heap-inline-raw-size start end))))))

(defmacro heap-decode-case (type bytes cursor start limit destination uuid-reuse &body other)
  "Use the SQL registry's alignment and width for each fixed heap datum."
  `(case ,type
     ,@(loop for (key reader) in *fixed-heap-readers*
             for width = (sql-expression-type-length key)
             for alignment = (ecase (sql-type-alignment-code key)
                               (#\c 1) (#\s 2) (#\i 4) (#\d 8))
             do (assert (plusp width))
             collect
             `(,key
               ,@(unless (= alignment 1)
                   `((setf ,cursor (+ ,start (align-up (- ,cursor ,start) ,alignment)))))
               (when (> (+ ,cursor ,width) ,limit)
                 (ereport "XX001" "truncated heap attribute"))
               (setf ,destination (,reader ,bytes ,cursor ,@(when (eq key :uuid) (list uuid-reuse))))
               (incf ,cursor ,width)))
     ,@other))

(declaim (inline heap-tuple-data-offset heap-read-int4))

(defun heap-tuple-data-offset (bytes start limit natts infomask)
  (let ((cursor (+ start (aref bytes (+ start +heap-tuple-hoff-off+)))))
    (unless (<= (+ start +size-of-heap-tuple-header+) cursor limit)
      (ereport "XX001" "invalid heap tuple header length"))
    (when (and (logtest infomask +heap-hasnull+)
               (> (+ start +size-of-heap-tuple-header+ (ceiling natts 8)) cursor))
      (ereport "XX001" "truncated heap null bitmap"))
    cursor))

(defun heap-read-int4 (bytes offset)
  (return-x86-page-word heap-read-int4 bytes offset 4 sb-sys:signed-sap-ref-32)
  (let ((value (page-u32 bytes offset)))
    (if (logbitp 31 value) (- value #x100000000) value)))

(declaim (inline heap-read-int8))

(defun heap-read-int8 (bytes offset)
  (return-x86-page-word heap-read-int8 bytes offset 8 sb-sys:signed-sap-ref-64)
  (let ((bits (page-u64 bytes offset)))
    (if (logbitp 63 bits) (- bits #x10000000000000000) bits)))

(declaim (inline single-fixed-heap-tuple-offset))

(declaim (inline single-heap-attribute-cursor))

(defun single-heap-attribute-cursor (page start limit infomask)
  "Return the data cursor of a non-NULL attribute in a singleton tuple."
  (unless (<= 0 start (+ start +size-of-heap-tuple-header+) limit (length page))
    (ereport "XX001" "invalid heap tuple bounds"))
  (let ((cursor (heap-tuple-data-offset page start limit 1 infomask)))
    (unless (or (zerop (page-u16 page (+ start +heap-tuple-natts-off+)))
                (and (logtest infomask +heap-hasnull+)
                     (logbitp 0 (aref page (+ start +size-of-heap-tuple-header+)))))
      cursor)))

(defun single-fixed-heap-tuple-offset (bytes start limit infomask width alignment)
  "Return the offset of a non-NULL fixed-width attribute in a single-column tuple."
  (let ((cursor (single-heap-attribute-cursor bytes start limit infomask)))
    (when cursor
      (let ((offset (+ start (align-up (- cursor start) alignment))))
        (unless (<= (+ offset width) limit)
          (ereport "XX001" "truncated heap attribute"))
        offset))))

(defun single-int4-heap-tuple-value (bytes start limit infomask)
  "Decode a single int4 SQL value, including NULL."
  (let ((offset (single-fixed-heap-tuple-offset bytes start limit infomask 4 4)))
    (if offset (heap-read-int4 bytes offset) +null+)))

(defun heap-fixed-prefix-end (columns slot &optional (first 0)
                                             (cursor (maxalign +size-of-heap-tuple-header+)))
  "Advance over the fixed-width attributes before SLOT, without padding for SLOT."
  (loop for position from first below slot
        for column = (aref columns position)
        for size = (column-fixed-size column)
        unless size return nil
          do (setf cursor (+ (align-up cursor (column-align column)) size))
        finally (return cursor)))

(declaim (inline heap-read-bool heap-read-int2 heap-read-float4 heap-read-float8
                 heap-read-timetz heap-read-interval))

(defun heap-read-bool (bytes offset)
  (not (zerop (aref bytes offset))))

(defun heap-read-int2 (bytes offset)
  (let ((value (page-u16 bytes offset)))
    (if (logbitp 15 value) (- value #x10000) value)))

(defun heap-read-float4 (bytes offset)
  (return-x86-page-word heap-read-float4 bytes offset 4 sb-sys:sap-ref-single)
  (sql-float-from-bits (page-u32 bytes offset) :float4))

(defun heap-read-float8 (bytes offset)
  (return-x86-page-word heap-read-float8 bytes offset 8 sb-sys:sap-ref-double)
  (sql-float-from-bits (page-u64 bytes offset) :float8))

(defun heap-read-timetz (bytes offset)
  (make-sql-timetz (heap-read-int8 bytes offset) (heap-read-int4 bytes (+ offset 8))))

(defun heap-read-interval (bytes offset)
  (make-sql-interval (heap-read-int4 bytes (+ offset 12))
                     (heap-read-int4 bytes (+ offset 8))
                     (heap-read-int8 bytes offset)))

(defstruct heap-text-sample
  "An executor-owned UTF-8 image and its decoded string. Both are read-only
until the outer row advances. Never point into a shared page."
  octets value)

(defun matching-heap-text (sample bytes start end)
  "Borrow a validated value only for byte-identical plain text. Index
equality alone cannot establish the contents of a heap attribute."
  (when (and sample (heap-text-sample-value sample))
    (let ((octets (heap-text-sample-octets sample)))
      (when (and (= (- end start) (length octets))
                 (zerop (compare-octet-vector-to-span octets bytes start (- end start))))
        (heap-text-sample-value sample)))))

(defun make-fixed-heap-row-layout (columns)
  "Precompute offsets and readers for fixed-width rows with a canonical header."
  (let ((cursor (maxalign +size-of-heap-tuple-header+))
        (layout (make-array (length columns))))
    (dotimes (slot (length columns))
      (let* ((column (aref columns slot))
             (reader (fixed-heap-column-reader column)))
        (unless reader (return-from make-fixed-heap-row-layout nil))
        (setf cursor (align-up cursor (column-align column))
              (aref layout slot) (cons cursor reader))
        (incf cursor (column-fixed-size column))))
    (cons cursor layout)))

(declaim (inline canonical-fixed-heap-row-p))

(defun canonical-fixed-heap-row-p (bytes start limit infomask layout)
  "Validate tuple bounds and recognize rows addressed by the fixed layout."
  (unless (<= 0 start (+ start +size-of-heap-tuple-header+) limit (length bytes))
    (ereport "XX001" "invalid heap tuple bounds"))
  (let ((header (maxalign +size-of-heap-tuple-header+)))
    (when (and (not (logtest +heap-hasnull+ infomask))
               (= (aref bytes (+ start +heap-tuple-hoff-off+)) header)
               (= (page-u16 bytes (+ start +heap-tuple-natts-off+)) (length (cdr layout))))
      (when (> (+ start (car layout)) limit)
        (when (> (+ start header) limit)
          (ereport "XX001" "invalid heap tuple header length"))
        (ereport "XX001" "truncated heap attribute"))
      t)))

(declaim (inline fill-fixed-heap-row))

(defun fill-fixed-heap-row (values bytes start slots first end)
  (loop for slot from first below end
        for attribute = (aref slots slot)
        do (setf (aref values slot)
                 (funcall (cdr attribute) bytes (+ start (car attribute))))))

(defun decode-canonical-fixed-heap-row (bytes start layout predicate-slot predicate-value &optional destination)
  "Decode an already validated tuple, retaining its decoded predicate value."
  (let* ((slots (cdr layout))
         (count (length slots))
         (values (or destination (make-array count))))
    (fill-fixed-heap-row values bytes start slots 0 predicate-slot)
    (setf (aref values predicate-slot) predicate-value)
    (fill-fixed-heap-row values bytes start slots (1+ predicate-slot) count)
    values))

(defun decode-fixed-heap-row (bytes start limit infomask layout &optional destination)
  "Decode a canonical row, or return NIL when NULLs or schema evolution need the general decoder."
  (when (canonical-fixed-heap-row-p bytes start limit infomask layout)
    (let* ((slots (cdr layout))
           (count (length slots))
           (values (or destination (make-array count))))
      (fill-fixed-heap-row values bytes start slots 0 count)
      values)))

(declaim (inline decode-plain-heap-value))

(defun decode-plain-heap-value (bytes start end type i octet-slots inline-octet-slots wire-text-slots text-sample reuse)
  (cond ((or (and octet-slots (member i octet-slots))
             (and inline-octet-slots (member i inline-octet-slots)))
         (heap-inline-octet-count-for-size (- end start)))
        ((eq type :bytea) (subseq bytes start end))
        ((eq type :jsonb) (sql-jsonb-from-octets bytes start end))
        ((eq type :numeric)
         (sql-numeric-from-varlena-payload bytes :start start :end end))
        (t (or (and wire-text-slots (member i wire-text-slots)
                    (member type '(:text :varchar))
                    (copy-validated-utf8-span bytes start end))
               (and text-sample (member type '(:text :varchar))
                    (matching-heap-text text-sample bytes start end))
               (bytes->string bytes :start start :end end :compact-ascii-p t :reuse reuse)))))

(declaim (inline inline-varlena-field-cursor))

(defun inline-varlena-field-cursor (page start limit prefix aligned)
  "Use the padded offset only when a zero byte follows the fixed prefix.
Short varlena headers may start at the unaligned offset."
  (let ((cursor (+ start prefix)))
    (if (and (/= aligned prefix) (< cursor limit) (zerop (aref page cursor)))
        (+ start aligned)
        cursor)))

(declaim (inline read-inline-heap-fixed))
(defun read-inline-heap-fixed (page offset limit reader width)
  "Check the tuple boundary before calling a fixed-width column reader.
Inline this check in the page predicate to avoid a second scan callback."
  (unless (<= (+ offset width) limit)
    (ereport "XX001" "truncated heap attribute"))
  (funcall reader page offset))

(declaim (inline canonical-inline-heap-row-p))

(defun canonical-inline-heap-row-p (page start limit infomask natts)
  "Recognize the no-NULL current row layout used by fixed-prefix readers."
  (let ((header (maxalign +size-of-heap-tuple-header+)))
    (and (not (logtest +heap-hasnull+ infomask))
         (<= (+ start header) limit (length page))
         (= (aref page (+ start +heap-tuple-hoff-off+)) header)
         (= (page-u16 page (+ start +heap-tuple-natts-off+)) natts))))

(defun make-inline-value-reader (columns slot &optional span-test)
  "Read or test a value without constructing preceding datums. Fixed
layouts cannot locate fields beyond multiple variable-length attributes.
Return unhandled for compressed or external data, or noncanonical rows."
  (let* ((natts (length columns))
         (column (aref columns slot))
         (type (pg-column-type column))
         (reader (fixed-heap-column-reader column))
         (width (column-fixed-size column))
         (alignment (column-align column))
         (first (or (position-if-not #'column-fixed-size columns :end slot) slot))
         (prefix (heap-fixed-prefix-end columns first))
         (steps (loop for i from first below slot
                      for col = (aref columns i)
                      for size = (column-fixed-size col)
                      unless (or size (heap-varlena-type-p (pg-column-type col)))
                        do (return-from make-inline-value-reader nil)
                      collect (cons size (column-align col)))))
    (declare (type fixnum natts prefix alignment))
    (when (or reader span-test (member type '(:numeric :varchar :text)))
      (lambda (page start limit infomask)
        (declare (type (simple-array (unsigned-byte 8) (*)) page)
                 (type fixnum start limit infomask)
                 (inline page-u16 page-u32 maxalign heap-inline-varlena-range)
                 (optimize (speed 3)))
        (block read-column
          (unless (canonical-inline-heap-row-p page start limit infomask natts)
            (return-from read-column nil))
          (let ((cursor prefix))
            (declare (type fixnum cursor))
            (flet ((payload (align)
                     (declare (type fixnum align))
                     (let ((offset (inline-varlena-field-cursor page start limit cursor (align-up cursor align))))
                       (multiple-value-bind (begin end) (heap-inline-varlena-range page offset limit t)
                         (unless begin (return-from read-column nil))
                         (values begin end)))))
              (declare (inline payload))
              (loop for (size . align) in steps
                    do (setf cursor (if size (+ (align-up cursor align) size)
                                        (- (nth-value 1 (payload align)) start))))
              (values (if reader
                          (read-inline-heap-fixed page (+ start (align-up cursor alignment)) limit reader width)
                          (multiple-value-bind (begin end) (payload alignment)
                            (if span-test
                                (funcall span-test page begin end)
                                (decode-plain-heap-value page begin end type slot nil nil nil nil nil))))
                      t))))))))

(defun deform-heap-tuple (bytes columns &key demand max-varlena-size wide-value (metadata :full)
                                          (start 0) (limit (length bytes)) destination reuse-slot octet-slots character-slots wire-text-slots decode-through inline-octet-slots text-sample inline-text-reader)
  "Return values, XIDs, command ID, infomask, and successor TID.
Decoded values never retain the page. Inline compressed attributes are decompressed,
and external attributes remain physical descriptors for deferred TOAST fetching.
START and LIMIT bound the tuple. Attributes beyond its physical count use missing values.
METADATA :NONE returns only values. :COMPRESSION also returns compressed-datum
provenance and a flag indicating that external values may need materialization.
DESTINATION, when supplied, is a caller-owned row vector with one slot per column.
REUSE-SLOT permits overwriting a private string or UUID in DESTINATION.
The caller must ensure its previous value is no longer retained.
OCTET-SLOTS and CHARACTER-SLOTS request private byte or character counts for proven zero-based slots.
INLINE-OCTET-SLOTS leaves compressed and external datum decoding in place.
WIRE-TEXT-SLOTS requests owned UTF-8 bytes at zero-based terminal output slots.
INLINE-TEXT-READER may consume a plain text span (slot, bytes, start, end).
It must return an owned value or NIL to request ordinary decoding.
TEXT-SAMPLE permits borrowing an equal plain string until the next outer pull.
DECODE-THROUGH is the last required zero-based slot. Later values remain NULL."
  (unless (<= 0 start (+ start +size-of-heap-tuple-header+) limit (length bytes))
    (ereport "XX001" "invalid heap tuple bounds"))
  (let* ((natts (length columns))
         (required-natts (if decode-through (min natts (1+ decode-through)) natts))
         (physical-natts (page-u16 bytes (+ start +heap-tuple-natts-off+)))
         (infomask (page-u16 bytes (+ start +heap-tuple-infomask-off+)))
         (has-nulls-p (logtest infomask +heap-hasnull+))
         (bitmap-start (+ start +size-of-heap-tuple-header+))
         (reuse (when reuse-slot (aref destination reuse-slot)))
         (values (typecase destination
                   (simple-vector (fill destination +null+))
                   (null (make-array natts :initial-element +null+))
                   (t (fill destination +null+))))
         (physical-compressed nil)
         (may-have-external-values-p (< physical-natts required-natts))
         (cursor (heap-tuple-data-offset bytes start limit physical-natts infomask)))
    (loop for i from 0 below (min required-natts physical-natts)
          for col = (aref columns i)
          unless (and has-nulls-p
                      (logbitp (logand i 7) (aref bytes (+ bitmap-start (ash i -3)))))
            do (let* ((type (pg-column-type col))
                      (character-count-p (and character-slots (member i character-slots)
                                              (member type '(:text :varchar)))))
                 (heap-decode-case type bytes cursor start limit (aref values i)
                     (when (eql i reuse-slot) reuse)
                   (otherwise
                    (when (heap-varlena-type-p type)
                      (unless (and (< cursor limit) (not (zerop (aref bytes cursor))))
                        (setf cursor (+ start (align-up (- cursor start) (heap-varlena-alignment type)))))
                      (when (>= cursor limit) (ereport "XX001" "truncated heap attribute"))
                      (if (and (or (null demand) (= i demand))
                               (member type '(:text :varchar :json :jsonb :numeric :bytea))
                               (/= 1 (aref bytes cursor))
                               (/= 2 (logand 3 (aref bytes cursor))))
                          (multiple-value-bind (start end) (heap-inline-varlena-range bytes cursor limit)
                            (setf (aref values i)
                                  (if (and max-varlena-size
                                           (> (heap-inline-raw-size start end) max-varlena-size))
                                      wide-value
                                      (or (and character-count-p (heap-text-character-count bytes start end))
                                          (and inline-text-reader (member type '(:text :varchar))
                                               (funcall inline-text-reader i bytes start end))
                                          (decode-plain-heap-value bytes start end type i octet-slots
                                                                   inline-octet-slots wire-text-slots text-sample
                                                                   (when (eql i reuse-slot) reuse))))
                                  cursor end))
                          (multiple-value-bind (physical-end raw-size)
                              (heap-varlena-physical-end-and-raw-size bytes cursor limit)
                            (cond ((and demand (/= i demand)) (setf cursor physical-end))
                                  ((and max-varlena-size (> raw-size max-varlena-size))
                                   (setf (aref values i) wide-value cursor physical-end))
                                  ((and (member i octet-slots) (/= (aref bytes cursor) 1))
                                   (setf (aref values i) (heap-inline-octet-count-for-size (- raw-size 4))
                                         cursor physical-end))
                                  (t (if (= (aref bytes cursor) 1)
                                         (multiple-value-bind (pointer end)
                                             (heap-decode-external-varlena bytes cursor limit)
                                           (setf (aref values i) pointer cursor end may-have-external-values-p t))
                                         (multiple-value-bind (payload end)
                                             (heap-inline-varlena-bytes bytes cursor limit)
                                           (when (and (not (eq metadata :none))
                                                      (= (logand (aref bytes cursor) 3) 2))
                                             (unless physical-compressed
                                               (setf physical-compressed (make-array natts :initial-element nil)))
                                             (setf (aref physical-compressed i)
                                                   (make-heap-compressed-varlena :payload (subseq bytes (+ cursor 4) end))))
                                           (setf (aref values i) (if character-count-p
                                                                     (heap-text-character-count payload 0 (length payload))
                                                                     (heap-decode-varlena-payload payload type))
                                                 cursor end))))))))))))
    (loop for i from physical-natts below required-natts
          do (setf (aref values i) (pg-column-missing-value (aref columns i))))
    (ecase metadata
      (:none values)
      (:compression (values values physical-compressed may-have-external-values-p))
      (:full
       (values values
               (page-u32 bytes (+ start +heap-tuple-xmin-off+))
               (page-u32 bytes (+ start +heap-tuple-xmax-off+))
               (page-u32 bytes (+ start +heap-tuple-cid-off+))
               infomask
               (page-u32 bytes (+ start +heap-tuple-ctid-block-off+))
               (page-u16 bytes (+ start +heap-tuple-ctid-offnum-off+))
               physical-compressed)))))

(defun heapam-deform-page-item (page block offnum off len columns &optional toast-visibility-p inline-octet-slots my-xid raw-filter)
  "Deform a live line pointer, optionally taking inline sizes for selected slots.
MY-XID is the active full transaction ID. Its rolled-back rows are rejected by
the invalid xmin bit before checking transaction status. RAW-FILTER uses the
HEAPAM-SCAN convention after ruling out abandoned tuple layouts."
  (when (< len +size-of-heap-tuple-header+)
    (ereport "XX001" "invalid heap tuple bounds"))
  (when (logtest +heap-xmin-invalid+ (page-u16 page (+ off +heap-tuple-infomask-off+)))
    (return-from heapam-deform-page-item nil))
  (let ((xmin (full-xid-from-32 (page-u32 page (+ off +heap-tuple-xmin-off+)))))
    ;; An abandoned ALTER TABLE may have written a tuple in a different shape.
    (unless (if toast-visibility-p
                (not (heap-toast-tuple-visible-p
                      xmin (page-u16 page (+ off +heap-tuple-infomask-off+))))
                (and (> xmin +frozen-xid+)
                     (not (eql xmin my-xid))
                     (= (clog-get-for-visibility xmin) +clog-aborted+)))
      (when (and raw-filter
                 (not (funcall raw-filter page off (+ off len)
                               (page-u16 page (+ off +heap-tuple-infomask-off+)))))
        (return-from heapam-deform-page-item nil))
      (multiple-value-bind (values raw-xmin xmax cid infomask
                            ctid-block ctid-offnum physical-compressed)
          (deform-heap-tuple page columns :start off :limit (+ off len)
            :inline-octet-slots inline-octet-slots)
        (declare (ignore raw-xmin))
        (make-htup :block block :offnum offnum
                   :ctid-block ctid-block :ctid-offnum ctid-offnum
                   :xmin xmin :xmax (full-xid-from-32 xmax) :cid cid
                   :infomask infomask :values values :physical-compressed physical-compressed)))))

(defun heapam-get-tuple (relfilenode block offnum columns &optional toast-visibility-p)
  "Fetch and deform the live tuple at BLOCK and OFFNUM, or return NIL if absent.
When TOAST-VISIBILITY-P is true, apply the parent-driven TOAST insertion
visibility predicate to the tuple header before decoding its attributes; return
NIL if it fails. This is not an MVCC snapshot check: the caller must establish
visibility and protect the lifetime of the owning parent separately."
  (with-buf-read-page (page relfilenode block)
    (when page
      (with-live-page-item (page offnum off len)
        (heapam-deform-page-item page block offnum off len columns toast-visibility-p)))))

(declaim (inline check-heap-item-bounds))

(defun check-heap-item-bounds (page offset length)
  "Check the live item extent before reading or altering a tuple header.
WITH-LIVE-PAGE-ITEM checks the slot flags but leaves bounds to its caller."
  (declare (inline page-lower page-upper page-u16))
  (unless (and (>= length +size-of-heap-tuple-header+)
               (<= +size-of-page-header+ (page-lower page) (page-upper page) offset)
               (<= (+ offset length) (length page)))
    (ereport "XX001" "invalid heap tuple bounds")))

(defun heapam-get-tuple-xids (relfilenode block offnum)
  "Return the full insertion and deletion XIDs for a unique index probe.
Ordinary tuple fetch deforms the row and checks abort status separately.
Leave transaction checks to the caller, including uncommitted versions."
  (with-buf-read-page (page relfilenode block)
    (when page
      (with-live-page-item (page offnum offset length)
        (check-heap-item-bounds page offset length)
        (unless (logtest +heap-xmin-invalid+ (page-u16 page (+ offset +heap-tuple-infomask-off+)))
          (values (full-xid-from-32 (page-u32 page (+ offset +heap-tuple-xmin-off+)))
                  (full-xid-from-32 (page-u32 page (+ offset +heap-tuple-xmax-off+)))))))))

(defvar *heap-savepoint-undoing-p* nil)

(defun heap-savepoint-recording-p ()
  (and *backend* (backend-savepoints *backend*) (not *heap-savepoint-undoing-p*)))

(defmacro publish-heap-page (relfilenode block page &optional owned-p extending-p)
  "Stage a heap page and its visibility-map clear in the same WAL publication.
OWNED-P transfers PAGE, and :RECYCLE also permits reuse after WAL retires it.
Expand the ownership mode at the call site so scalar edits can supply local
buffer and visibility operations. Only insertions can request an EOF check."
  (let ((node (gensym "RELFILENODE-"))
        (number (gensym "BLOCK-")))
    `(let ((,node ,relfilenode)
           (,number ,block))
       (with-wal-page-batch
         ,@(when extending-p
             `((when ,extending-p
                 (current-page-generation (find :extension *held-heap-page-locks* :key #'page-lock-block))
                 (unless (= ,number (buf-nblocks ,node))
                   (ereport "40001" "heap length changed during extension")))))
         (buf-write ,node ,number ,page
                    ,@(when owned-p
                        (list :main (case owned-p ((:recycle :insert-heap) owned-p) (t :take-ownership)))))
         (visibilitymap-clear ,node ,number)
         t))))

(defmacro with-heap-publication ((node journal &optional inserts) &body body)
  "Make undo and dirty tracking visible together with a successful edit.
BODY publishes a prepared page and returns false on a stale proposal.
Prepare the journal locally before entering this noninterruptible section.
A canceled private edit must never restore over a later writer."
  (let ((file (gensym "NODE-")) (undo (gensym "UNDO-")) (count (gensym "INSERTS-")))
    `(let ((,file ,node) (,undo ,journal) ,@(when inserts `((,count ,inserts))))
       (sb-sys:without-interrupts
         (when (progn ,@body)
           (when ,undo (setf (backend-heap-undo-log *backend*) ,undo))
           (mark-dirty ,file)
           ,@(when inserts
               `((when ,count (note-maintenance-heap-publish ,file ,count))))
           t)))))

(defun publish-heap-insert-page (relfilenode block page offsets xmin maintenance-p inserted-count &optional extending-p)
  "Publish a page and tally INSERTED-COUNT for maintenance.
When a savepoint is active, journal one offset or a newest-first list of offsets."
  (let ((journal
          (when (heap-savepoint-recording-p)
            (let ((xid (xid32-of xmin))
                  (prior (backend-heap-undo-log *backend*)))
              (etypecase offsets
                (integer (cons (list :insert relfilenode block offsets xid) prior))
                (list (nconc (loop for offnum in offsets
                                   collect (list :insert relfilenode block offnum xid))
                             prior)))))))
    (with-heap-publication (relfilenode journal (and maintenance-p inserted-count))
      (publish-heap-page relfilenode block page :insert-heap extending-p))))

(declaim (sb-ext:maybe-inline write-heap-successor))

(defun write-heap-successor (page offset block offnum)
  (declare (inline page-set-u32))
  (page-set-u32 page (+ offset +heap-tuple-ctid-block-off+) block)
  (page-set-u16 page (+ offset +heap-tuple-ctid-offnum-off+) offnum)
  t)

(defun heap-page-add-tuple (page tuple block allow-reuse &optional (reuse-start-slot 1) compaction-scratch-cell)
  "Add TUPLE and associate its header with the stable line pointer."
  (declare (inline write-heap-successor))
  (multiple-value-bind (offnum reused-p offset)
      (page-add-item page tuple :allow-reuse allow-reuse :reuse-start-slot reuse-start-slot
                                :compaction-scratch-cell compaction-scratch-cell)
    (when offnum
      (write-heap-successor page offset block offnum))
    (values offnum reused-p)))

(defun heap-insert-space (tuple)
  "Space needed for a formed tuple and a new line pointer."
  (+ +size-of-item-id+ (maxalign (length tuple))))

(defun call-with-heap-insert-target (node fsm required function &optional bulk-p)
  "Call FUNCTION with an owned page, its block and whether slots can be reused.
An FSM entry is a hint. Read and test the actual page after taking its lock.
A busy earlier candidate falls back to extension to preserve lock order.
For a new block hold extension from the logical EOF lookup through publication.
Return the chosen block and the callback's non-NIL result."
  (declare (dynamic-extent function))
  (when (> required (- +blcksz+ +size-of-page-header+))
    (ereport "54000" "row is too large for a heap page"))
  (loop
    (multiple-value-bind (block capacity) (heap-fsm-take-page fsm required bulk-p)
      (unless block (return))
      (let ((result (call-with-heap-page-lock
                     node block
                     (lambda ()
                       (let ((page (buf-read node block)))
                         (when page (funcall function page block t))))
                     t)))
        (when (eq result :busy)
          ;; UPDATE has already locked a higher block. Preserve this hint
          ;; for another inserter but do not select it again in this attempt.
          (heap-fsm-record-page fsm block capacity)
          (return))
        (when result (return-from call-with-heap-insert-target (values block result))))))
  (with-heap-page-lock (node :extension)
    (let ((block (buf-nblocks node)))
      (values block (or (funcall function (wal-init-private-page) block nil)
                        (ereport "54000" "row is too large for a heap page"))))))

(defun heapam-insert (relfilenode columns values xmin cid &key maintenance-p)
  "Insert a tuple and return its block and line pointer."
  (let ((tuple (form-heap-tuple values columns xmin 0 cid 0 0))
        (fsm (heap-fsm-for-relation relfilenode)))
    (call-with-heap-insert-target
     relfilenode fsm (heap-insert-space tuple)
     (lambda (page block reuse-p)
       (multiple-value-bind (offnum reused-p)
           (heap-page-add-tuple page tuple block reuse-p)
         (let ((capacity (if (or reused-p (not offnum))
                             (heap-page-insert-capacity page)
                             (page-free-space page))))
           (when offnum
             (publish-heap-insert-page relfilenode block page offnum xmin maintenance-p 1 (not reuse-p)))
           (heap-fsm-record-page fsm block capacity))
         offnum)))))

(defun append-formed-heap-tuples (page block tuples)
  "Fill contiguous space on a private page with no reusable slots.
Unlike PAGE-ADD-ITEM, this writes the page boundaries once per batch.
Return the unconsumed list and the range of new slots, end exclusive.
The caller handles any fragmentation through ordinary page insertion."
  (declare (inline maxalign page-set-u32 page-set-lp write-heap-successor))
  (let* ((lower (page-lower page))
         (upper (page-upper page))
         (first (1+ (line-pointer-count-for-lower lower)))
         (slot first))
    (declare (type fixnum lower upper first slot))
    (loop while tuples
          for tuple = (first tuples)
          for length = (length tuple)
          while (<= (+ +size-of-item-id+ (maxalign length)) (- upper lower))
          do (setf upper (copy-normal-page-item tuple page slot 0 length upper))
             (write-heap-successor page upper block slot)
             (pop tuples)
             (incf lower +size-of-item-id+)
             (incf slot))
    (setf (page-lower page) lower (page-upper page) upper)
    (values tuples first slot)))

(defun call-with-heap-rewrite-writer (node xid function)
  "Pass FUNCTION a tuple sink for an empty, exclusively owned replacement heap.
Ordinary insertion publishes even partially filled pages at batch boundaries.
Keep the active page private until the next tuple needs another page.
Only then look for room left by larger rows on earlier pages.
Copy the supplied tuple before returning so the caller can reuse its bytes."
  (declare (dynamic-extent function)
           (inline maxalign page-set-u32 page-set-lp write-heap-successor))
  (unless (zerop (buf-nblocks node))
    (error "Expected an empty replacement heap for relation ~d" node))
  (let ((fsm (heap-fsm-for-relation node))
        (page (page-init))
        (block 0)
        (next-block 1)
        (prior-slots 0)
        (largest-gap 0)
        (slot 0)
        (lower +size-of-page-header+)
        (upper +blcksz+))
    (declare (type fixnum block slot lower upper next-block prior-slots largest-gap)
             (type (simple-array (unsigned-byte 8) (*)) page))
    (labels ((publish ()
               (setf (page-lower page) lower (page-upper page) upper)
               (with-write-lock
                 (let ((offsets (when (heap-savepoint-recording-p)
                                  (loop for i from slot above prior-slots collect i))))
                   (publish-heap-insert-page node block page offsets xid nil (- slot prior-slots))
                   (heap-fsm-record-page fsm block (- upper lower))
                   (setf largest-gap (max largest-gap (- upper lower))))))
             (next-page (needed)
               (publish)
               (let ((earlier (when (<= needed largest-gap)
                                (heap-fsm-take-page fsm needed))))
                 (if earlier
                     ;; All existing pages belong to this writer. No slot has been deleted.
                     (progn
                       (setf block earlier page (buf-read node block)
                             lower (page-lower page) upper (page-upper page)
                             prior-slots (page-lp-count page) slot prior-slots)
                       (when (< (- upper lower) needed)
                         (error "Stale space estimate for replacement heap ~d block ~d" node block)))
                     (progn
                       (setf block next-block page (page-init) slot 0 prior-slots 0
                             lower +size-of-page-header+ upper +blcksz+)
                       (incf next-block)))))
             (append-tuple (bytes)
               (declare (type (simple-array (unsigned-byte 8) (*)) bytes))
               (let ((needed (heap-insert-space bytes)))
                 (when (> needed (- upper lower))
                   (when (> needed (- +blcksz+ +size-of-page-header+))
                     (ereport "54000" "row is too large for a heap page"))
                   (next-page needed)))
               (incf slot)
               (incf lower +size-of-item-id+)
               (setf upper (copy-normal-page-item bytes page slot 0 (length bytes) upper))
               (write-heap-successor page upper block slot)))
      (declare (dynamic-extent #'append-tuple))
      (funcall function #'append-tuple)
      (when (plusp slot) (publish)))))

(defun heapam-insert-formed-tuples (relfilenode tuples xmin &key (return-tids-p t) compaction-scratch-cell)
  "Insert a bounded list of preformed tuples and return their TIDs in input order.
When RETURN-TIDS-P is false, report whether any tuples were supplied.
Each page remains private until its heap and
visibility-map changes publish together. As in C heap_multi_insert, the page
copy and publication are shared across rows, while each row gets a stable TID.
Tuple bytes are copied into the private page, so callers may reuse the tuple
buffers after this function returns. COMPACTION-SCRATCH-CELL lets the statement
reuse a private workspace across batches, allocated only when compaction runs."
  (when tuples
    (let ((fsm (heap-fsm-for-relation relfilenode))
          (bulk-p (consp (cdddr tuples)))
          (record-offsets-p (heap-savepoint-recording-p))
          (tids nil))
      (flet ((fill-page (page block allow-reuse)
               (let ((offsets nil)
                     (inserted-count 0)
                     (reuse-start-slot (and allow-reuse (page-first-unused-slot page))))
                 (flet ((record-slots (start end)
                          (setf reuse-start-slot end)
                          (incf inserted-count (- end start))
                          (when (or record-offsets-p return-tids-p)
                            (loop for offnum from start below end
                                  do (when record-offsets-p (push offnum offsets))
                                     (when return-tids-p (push (cons block offnum) tids))))))
                   (declare (inline record-slots))
                   (unless reuse-start-slot
                     (multiple-value-bind (rest first end) (append-formed-heap-tuples page block tuples)
                       (setf tuples rest)
                       (record-slots first end)))
                   ;; Once a contiguous append filled the available space,
                   ;; continue on another page as heap_multi_insert does.
                   ;; Retain the compaction path for a rejected first tuple
                   ;; or a page with reusable slots.
                   (when (and allow-reuse (zerop inserted-count))
                     (loop while tuples
                           for offnum = (heap-page-add-tuple page (first tuples) block t reuse-start-slot compaction-scratch-cell)
                           while offnum
                           do (pop tuples) (record-slots offnum (1+ offnum)))))
                 (let ((capacity (if allow-reuse
                                     (heap-page-insert-capacity page reuse-start-slot)
                                     (page-free-space page))))
                   (when (plusp inserted-count)
                     (publish-heap-insert-page relfilenode block page offsets xmin t inserted-count (not allow-reuse)))
                   (heap-fsm-record-page fsm block capacity (and bulk-p (plusp inserted-count)))
                   (plusp inserted-count)))))
        (loop while tuples
              do (call-with-heap-insert-target relfilenode fsm (heap-insert-space (first tuples)) #'fill-page bulk-p)))
      (if return-tids-p (nreverse tids) t))))

(defun heap-savepoint-header-entry (relfilenode block offnum page offset)
  (list :header relfilenode block offnum
        (page-u32 page (+ offset +heap-tuple-xmin-off+))
        (page-u32 page (+ offset +heap-tuple-xmax-off+))
        (page-u32 page (+ offset +heap-tuple-cid-off+))
        (page-u16 page (+ offset +heap-tuple-infomask-off+))
        (page-u32 page (+ offset +heap-tuple-ctid-block-off+))
        (page-u16 page (+ offset +heap-tuple-ctid-offnum-off+))))

(defmacro with-heap-tuple-edit ((page offset relfilenode block offnum &optional owned-p)
                                &body body)
  "Mutate one live tuple and publish its page after a complete edit.
With OWNED-P, BODY must keep the private page local to the edit."
  (let ((relfilenode-value (gensym "RELFILENODE-"))
        (block-value (gensym "BLOCK-"))
        (offnum-value (gensym "OFFNUM-"))
        (page-value (gensym "PAGE-"))
        (tuple-offset (gensym "TUPLE-OFFSET-"))
        (tuple-length (gensym "TUPLE-LENGTH-"))
        (journal (gensym "JOURNAL-")))
    `(let* ((,relfilenode-value ,relfilenode)
            (,block-value ,block)
            (,offnum-value ,offnum))
       (with-heap-page-lock (,relfilenode-value ,block-value)
         (let ((,page-value (buf-read ,relfilenode-value ,block-value)))
           (when ,page-value
             (with-live-page-item (,page-value ,offnum-value
                                               ,tuple-offset ,tuple-length)
               (check-heap-item-bounds ,page-value ,tuple-offset ,tuple-length)
               (let ((,page ,page-value)
                     (,offset ,tuple-offset)
                     (,journal (when (heap-savepoint-recording-p)
                                 (cons (heap-savepoint-header-entry ,relfilenode-value ,block-value
                                                                    ,offnum-value ,page-value ,tuple-offset)
                                       (backend-heap-undo-log *backend*)))))
                 (multiple-value-prog1
                     (progn ,@body)
                   (with-heap-publication (,relfilenode-value ,journal)
                     (publish-heap-page ,relfilenode-value ,block-value ,page-value ,owned-p)))))))))))

(declaim (inline heap-tuple-inserted-by-p))

(defun heap-tuple-inserted-by-p (page offset xid)
  "Match the on-page xmin that requires a combo command ID on delete.
A speculative edit must leave transaction-local command IDs untouched."
  (= (page-u32 page (+ offset +heap-tuple-xmin-off+)) (xid32-of xid)))

;; Like storage/itemptr.h, reserve a CTID outside the heap address
;; space. It belongs to the deleting XID and has meaning only after
;; that transaction commits. A reader must never follow it locally.
(defconstant +moved-partitions-block+ #xffffffff)
(defconstant +moved-partitions-offset+ #xfffd)

(defun heap-tuple-moved-partitions-p (tuple)
  (and (eql (htup-ctid-block tuple) +moved-partitions-block+)
       (eql (htup-ctid-offnum tuple) +moved-partitions-offset+)))

(defun write-heap-delete-header (page offset xmax cid next-block next-offnum &optional moving-p)
  "Replace xmax, CID and CTID in the same private page edit. A plain
delete restores the self link, even after an aborted update or move."
  ;; Preserve an own insertion's cmin alongside cmax in the existing CID field.
  ;; The infomask distinguishes the transaction-local combo ID from an ordinary CID.
  (let* ((mask (page-u16 page (+ offset +heap-tuple-infomask-off+)))
         (own-insert (heap-tuple-inserted-by-p page offset xmax))
         (old-cid (page-u32 page (+ offset +heap-tuple-cid-off+)))
         (cmin (if (and own-insert (logtest +heap-combo-cid+ mask))
                   (combo-command-id-values xmax old-cid) old-cid))
         (stored (if own-insert (make-combo-command-id xmax cmin cid) cid)))
    (page-set-u32 page (+ offset +heap-tuple-xmax-off+) (xid32-of xmax))
    (page-set-u32 page (+ offset +heap-tuple-cid-off+) stored)
    (page-set-u16 page (+ offset +heap-tuple-infomask-off+)
                  (if own-insert (logior mask +heap-combo-cid+)
                      (logandc2 mask +heap-combo-cid+)))
    (write-heap-successor page offset (if moving-p +moved-partitions-block+ next-block)
                          (if moving-p +moved-partitions-offset+ next-offnum))))

(defun prepare-heap-claims (relfilenode block page items xid cid &optional successors moving-p)
  "Edit only the owned PAGE and a local undo list. Publish neither until
the claim succeeds. An in-place UPDATE consumes one successor per item.
MOVING-P marks all deletions as moves to another heap."
  (assert (not (and moving-p successors)))
  (let* ((update-p (not (null successors)))
         (claim (when (and *wal-ready* *wal-row-page-write-p* *backend* (eql xid (backend-xid *backend*)))
                  (wal-prepare-heap-claim page items xid)))
         (recording (heap-savepoint-recording-p))
         (journal (and recording (backend-heap-undo-log *backend*))))
    (dolist (item items)
      (when recording
        (push (heap-savepoint-header-entry relfilenode block (car item) page (cdr item))
              journal))
      (when update-p (assert successors))
      (let ((tid (when update-p (pop successors))))
        (write-heap-delete-header page (cdr item) xid cid
                                  (if tid (car tid) block) (if tid (cdr tid) (car item)) moving-p)))
    (values journal successors (when claim (wal-finish-heap-claim claim page items)))))

(defun install-heap-claims (node block page journal claim &optional lock generation)
  "Recheck the source under WAL just before staging. Build the map clear
from its newest bytes so edits to a different heap page survive."
  (with-heap-publication (node journal)
    (with-visibilitymap-page-batch (node block 0)
      (when (or (not lock) (= generation (current-page-generation lock)))
        (buf-write node block page :main
                   (if *wal-dirty-page-recycle-pool* :recycle :take-ownership) nil 0 claim)
        t))))

(defun publish-heap-claims (relfilenode block page items xid cid &optional successors moving-p)
  "Publish validated deletions or update links in a single private page edit.
For UPDATE, consume one successor TID per item in order and return
the remaining list tail as the second value.
Keep undo entries local until publication succeeds so savepoint rollback only
sees page edits that reached the buffer manager."
  (multiple-value-bind (journal remaining claim)
      (prepare-heap-claims relfilenode block page items xid cid successors moving-p)
    (install-heap-claims relfilenode block page journal claim)
    (values t remaining)))

(defun heapam-set-page-xmax (relfilenode block offnums xmax cid &optional moving-p)
  "Mark a single deletion or prevalidated TOAST chunks in one publication.
The caller holds the row or TOAST index lease. Reread under the page lock
to preserve concurrent changes to neighboring chunks, including undo."
  (with-heap-page-lock (relfilenode block)
    (let ((page (buf-read relfilenode block))
          (items nil))
      (unless page (return-from heapam-set-page-xmax nil))
      (dolist (offnum offnums)
        (unless (with-live-page-item (page offnum offset length)
                  (check-heap-item-bounds page offset length)
                  (push (cons offnum offset) items))
          (return-from heapam-set-page-xmax nil)))
      (publish-heap-claims relfilenode block page (nreverse items) xmax cid nil moving-p))))

(defun heapam-set-xmax (relfilenode block offnum xmax cid &optional moving-p)
  (let ((slots (list offnum)))
    (declare (dynamic-extent slots))
    (heapam-set-page-xmax relfilenode block slots xmax cid moving-p)))

(declaim (inline heap-page-item-visibility))

(declaim (sb-ext:maybe-inline heap-page-xid-fields))

(defun heap-page-xid-fields (page offset)
  "Read the adjacent raw xmin and xmax fields without boxing a combined XID word."
  #+x86-64
  (return-x86-page-word heap-page-xid-fields page offset 8
                        (lambda (sap start)
                          (let ((word (sb-sys:sap-ref-64 sap start)))
                            (values (ldb (byte 32 0) word) (ldb (byte 32 32) word)))))
  (values (page-u32 page offset) (page-u32 page (+ offset 4))))

;; Fixed-width page walkers need the constructor inline for stack allocation.
(declaim (inline make-heap-page-visibility))

(defstruct (heap-page-visibility
            (:constructor make-heap-page-visibility (&optional (committed-xid-cache (list nil)))))
  "One page's last reusable visibility result and the transaction status cell for MVCC checks.
Fixed-width batches supply their existing status cell. Index scans allocate
state on the first successful heap-page acquisition and reset it before
reading tuples from each replacement page."
  committed-xid-cache cached-xmin cached-xmax cached-reference)

(defun reset-heap-page-visibility (visibility)
  "Keep visibility scratch but discard its proofs when a scan changes heap pages."
  (if visibility
      (progn
        (setf (heap-page-visibility-cached-xmin visibility) nil
              (heap-page-visibility-cached-xmax visibility) nil
              (heap-page-visibility-cached-reference visibility) nil
              (car (heap-page-visibility-committed-xid-cache visibility)) nil)
        visibility)
      (make-heap-page-visibility)))

(defun heap-page-item-visibility (page offset snapshot my-xid state &optional terminal-status-cache)
  "Return visibility, the tuple's infomask and the XID reference used for this check.
Within a page and snapshot, remember visible insertions with no deleter
and versions already hidden by a committed deletion. Our own operations
always need command ID checks, even when both XIDs repeat."
  (declare (type heap-page-visibility state)
           (type (unsigned-byte 15) offset)
           (inline heap-page-xid-fields page-u16))
  (with-slots (committed-xid-cache cached-xmin cached-xmax cached-reference) state
    (multiple-value-bind (raw-xmin raw-xmax)
        (heap-page-xid-fields page (+ offset +heap-tuple-xmin-off+))
      (let ((infomask (page-u16 page (+ offset +heap-tuple-infomask-off+)))
            (reference *next-xid*))
        (cond ((logtest +heap-xmin-invalid+ infomask)
               (values nil infomask reference))
              ((and (eql raw-xmin cached-xmin) (eql raw-xmax cached-xmax)
                    (eql reference cached-reference)
                    (or (null my-xid) (and (/= raw-xmin (xid32-of my-xid)) (/= raw-xmax (xid32-of my-xid)))))
               (values (zerop raw-xmax) infomask reference))
              (t
               (let* ((xmin (full-xid-from-32 raw-xmin reference))
                      (xmax (full-xid-from-32 raw-xmax reference))
                      (cid (page-u32 page (+ offset +heap-tuple-cid-off+)))
                      (visible
                        (flet ((check-visibility ()
                                 (heap-tuple-visible-p xmin xmax cid snapshot my-xid
                                                       infomask committed-xid-cache)))
                          (declare (inline check-visibility))
                          (if terminal-status-cache
                              (let ((*clog-terminal-status-cache* terminal-status-cache))
                                (check-visibility))
                              (check-visibility)))))
                 (when (and (not (eql xmin my-xid))
                            (if (zerop raw-xmax)
                                visible
                                (and (not visible) (not (eql xmax my-xid))
                                     (eql xmax (car committed-xid-cache))
                                     (< xmax (snapshot-xmax snapshot))
                                     (not (member xmax (snapshot-xip snapshot) :test #'=)))))
                   (setf cached-xmin raw-xmin cached-xmax raw-xmax cached-reference reference))
                 (values visible infomask reference))))))))

(defmacro with-visible-heap-item ((page offnum offset length infomask &optional count)
                                  (snapshot state terminal-cache) &body body)
  "Check a candidate TID against the pinned page and the current snapshot.
Only a normal line pointer with a valid tuple extent can reach the MVCC
check. COUNT may cache the line pointer count of this page version."
  (let ((image (gensym "PAGE-"))
        (visible (gensym "VISIBLE-")))
    `(let ((,image ,page))
       (with-live-page-item (,image ,offnum ,offset ,length ,count)
         (check-heap-item-bounds ,image ,offset ,length)
         (multiple-value-bind (,visible ,infomask)
             (heap-page-item-visibility ,image ,offset ,snapshot (and *backend* (backend-xid *backend*))
                                        ,state ,terminal-cache)
           (declare (ignorable ,infomask))
           (when ,visible ,@body))))))

(defun heap-page-item-visible-p (page offset snapshot &optional committed-xid-cache)
  (heap-tuple-visible-p
   (full-xid-from-32 (page-u32 page (+ offset +heap-tuple-xmin-off+)))
   (full-xid-from-32 (page-u32 page (+ offset +heap-tuple-xmax-off+)))
   (page-u32 page (+ offset +heap-tuple-cid-off+))
   snapshot (and *backend* (backend-xid *backend*))
   (page-u16 page (+ offset +heap-tuple-infomask-off+)) committed-xid-cache))

(defun validate-heap-page-claims (relfilenode block candidates xid &optional end proposal-p)
  "Validate a private copy of a page of distinct scan TIDs.
Return live (offnum . offset) pairs and the private page, or NIL for scalar
rechecks. END is the exclusive list tail for this page.
Same-page DELETE may supply just the offsets after full qualification.
The snapshot protects the candidates against reuse. An optimistic DELETE
checks row locks at publication and leaves own inserts to the scalar path
so preparing the proposal cannot allocate a combo command ID."
  (let* ((page (buf-read relfilenode block))
         (items nil)
         (committed-xid-cache (list nil))
         (state (make-heap-page-visibility committed-xid-cache))
         (my-xid (and *backend* (backend-xid *backend*))))
    (declare (dynamic-extent committed-xid-cache state))
    (unless page (return-from validate-heap-page-claims nil))
    (loop for tail on candidates until (eq tail end)
          for candidate = (first tail)
          do (let ((offnum (if (integerp candidate) candidate (htup-offnum candidate))))
               (unless (with-live-page-item (page offnum offset length)
                         (check-heap-item-bounds page offset length)
                         ;; Leave conflicts, including an aborted xmax, to the scalar
                         ;; path. No candidate is changed if any one needs rechecking.
                         (when (and (zerop (page-u32 page (+ offset +heap-tuple-xmax-off+)))
                                    (if proposal-p
                                        (not (heap-tuple-inserted-by-p page offset xid))
                                        (not (on-conflict-row-lock-owner relfilenode block offnum xid)))
                                    (heap-page-item-visibility page offset *current-snapshot* my-xid state))
                           (push (cons offnum offset) items)))
                 (return-from validate-heap-page-claims nil))))
    (values (nreverse items) page)))

(defun install-heap-updates (relfilenode claims tuples xid cid)
  "All source pages stay locked. Revalidate any source that also received
successors because insertion may have compacted it. Once a successor has
been published, abort on failure instead of retrying these rows."
  (let* ((tids (heapam-insert-formed-tuples relfilenode tuples xid))
         (remaining tids))
    (assert tids)
    (loop for (block group end items page) in claims
          do (when (assoc block tids)
               (multiple-value-setq (items page)
                 (validate-heap-page-claims relfilenode block group xid end))
               (unless items
                 (ereport "XX001" "lost update target during heap insertion")))
             (setf remaining (nth-value 1 (publish-heap-claims relfilenode block page items xid cid remaining))))
    (assert (null remaining))
    tids))

(defun heapam-update-page-candidates (relfilenode candidates tuples xid cid)
  "Lock the bounded set of source pages and validate them all before inserting.
Hold extension first so the insertion can append without waiting for a
second writer that holds another source page."
  (assert (= (length candidates) (length tuples)))
  (labels ((claim (tail claims)
             (if tail
                 (let* ((block (htup-block (first tail)))
                        (end (member-if (lambda (tuple) (/= block (htup-block tuple))) tail)))
                   (when end (assert (< block (htup-block (first end)))))
                   (with-heap-page-lock (relfilenode block)
                     (multiple-value-bind (items page) (validate-heap-page-claims relfilenode block tail xid end)
                       (when items (claim end (cons (list block tail end items page) claims))))))
                 (install-heap-updates relfilenode (nreverse claims) tuples xid cid))))
    (with-heap-page-lock (relfilenode :extension)
      (claim candidates nil))))

(defun try-heap-page-delete (lock candidates xid cid &optional moving-p)
  "Prepare a DELETE from owned bytes while other writers can proceed.
Validate conflicts under the page lock. An ON CONFLICT claim
can acquire a row without changing its page. Return :RETRY only if our
private copy was superseded before any part of it was published."
  (let ((node (page-lock-node lock))
        (block (page-lock-block lock))
        (generation (current-page-generation lock)))
    (multiple-value-bind (items page)
        (validate-heap-page-claims node block candidates xid nil t)
      (when items
        (multiple-value-bind (journal remaining claim) (prepare-heap-claims node block page items xid cid nil moving-p)
          (declare (ignore remaining))
          (check-for-interrupts)
          (call-with-heap-page-content
           lock
           (lambda ()
             (check-for-interrupts)
             (unless (loop for (offnum) in items
                             thereis (on-conflict-row-lock-owner node block offnum xid))
               (or (install-heap-claims node block page journal claim lock generation)
                   :retry)))))))))

(defun heapam-delete-page-candidates (relfilenode block candidates xid cid &key toast-columns moving-p)
  "Delete qualified same-page CANDIDATES in one publication, or return NIL.
The statement retains the snapshot that protects candidate TIDs from reuse.
Its writer admission and logical capture decision must precede this call.
When TOAST-COLUMNS is supplied, also return the claimed versions' external pointers.
Collect them from physical tuples after validating the whole batch. Scan rows
may omit attributes needed for cleanup, including dropped columns."
  (when (and *wal-ready* *backend* (not *wal-page-batch*) (not toast-columns)
             (not (recovery-in-progress-p))
             (not (current-relation-replacement relfilenode :main))
             (not (current-relation-replacement relfilenode :visibility)))
    (call-with-page-lock-pin
     relfilenode :main block
     (lambda (lock)
       (loop repeat 2
             for result = (try-heap-page-delete lock candidates xid cid moving-p)
             unless (eq result :retry)
               do (return-from heapam-delete-page-candidates result)
             do (note-storage-event :page-retries)))))
  ;; A hot page falls back to one uninterrupted guarded edit.
  (with-heap-page-lock (relfilenode block)
    (multiple-value-bind (items page) (validate-heap-page-claims relfilenode block candidates xid)
      (unless items (return-from heapam-delete-page-candidates nil))
      (let ((pointers
              (when toast-columns
                (loop for (offnum . offset) in items
                      when (logtest +heap-hasexternal+
                                    (page-u16 page (+ offset +heap-tuple-infomask-off+)))
                        append (let* ((limit (+ offset (nth-value 2 (page-get-lp page offnum))))
                                      (row (deform-heap-tuple page toast-columns :metadata :none
                                                                                 :start offset :limit limit)))
                                 (loop for value across row
                                       when (heap-external-varlena-p value) collect value))))))
        (values (publish-heap-claims relfilenode block page items xid cid nil moving-p) pointers)))))

(defun heapam-set-ctid (relfilenode block offnum ctid-block ctid-offnum)
  (with-heap-tuple-edit (page offset relfilenode block offnum :recycle)
    (write-heap-successor page offset ctid-block ctid-offnum)))

(defun undo-heap-savepoint-entry (entry xid)
  "Undo a tuple in place without resetting unrelated edits on the same page."
  (destructuring-bind (kind node block offnum xmin &optional xmax old-cid mask ctid-block ctid-offnum) entry
    (unless
        (with-heap-tuple-edit (page offset node block offnum :take-ownership)
          (let ((live-xmin (page-u32 page (+ offset +heap-tuple-xmin-off+))))
            ;; VACUUM can freeze a committed xmin while our xmax still protects the TID.
            (unless (or (= xmin live-xmin)
                        (and (eq kind :header)
                             (>= xmin +first-normal-xid+)
                             (= live-xmin +frozen-xid+)
                             (= (xid32-of xid) (page-u32 page (+ offset +heap-tuple-xmax-off+)))))
              (ereport "XX001" "savepoint rollback lost its heap tuple version")))
          (ecase kind
            (:insert
             ;; Index entries stay valid physical pointers to a dead tuple.
             (let* ((cmin (page-u32 page (+ offset +heap-tuple-cid-off+)))
                    (stored (make-combo-command-id xid cmin cmin)))
               (page-set-u32 page (+ offset +heap-tuple-xmax-off+) (xid32-of xid))
               (page-set-u32 page (+ offset +heap-tuple-cid-off+) stored)
               (page-set-u16 page (+ offset +heap-tuple-infomask-off+)
                             (logior +heap-combo-cid+ +heap-xmin-invalid+
                                     (logandc2 (page-u16 page (+ offset +heap-tuple-infomask-off+))
                                               +heap-xmin-committed+)))))
            (:header
             (page-set-u32 page (+ offset +heap-tuple-xmax-off+) xmax)
             (page-set-u32 page (+ offset +heap-tuple-cid-off+) old-cid)
             (page-set-u16 page (+ offset +heap-tuple-infomask-off+) mask)
             (page-set-u32 page (+ offset +heap-tuple-ctid-block-off+) ctid-block)
             (page-set-u16 page (+ offset +heap-tuple-ctid-offnum-off+) ctid-offnum)))
          t)
      (ereport "XX001" "savepoint rollback lost its heap tuple"))))

(defun undo-heap-to-savepoint (checkpoint)
  "Replay the undo journal back to CHECKPOINT in reverse order, one locked page at a time."
  (let ((*heap-savepoint-undoing-p* t)
        (xid (backend-xid *backend*)))
    (loop until (eq (backend-heap-undo-log *backend*) checkpoint)
          do (let ((entry (first (backend-heap-undo-log *backend*))))
               (unless entry (error "savepoint checkpoint is outside the heap journal"))
               (undo-heap-savepoint-entry entry xid)
               (pop (backend-heap-undo-log *backend*)))))
  (values))

(defun fresh-delete-snapshot (fallback)
  (if *backend*
      (make-snapshot (backend-command-id *backend*))
      fallback))

(defun repeatable-read-conflict-p (xid)
  "Whether XID committed after the current transaction snapshot was taken."
  (let ((snapshot (and *backend*
                       (eq (backend-isolation-level *backend*) :repeatable-read)
                       (backend-transaction-snapshot *backend*))))
    (and snapshot
         (or (>= xid (snapshot-xmax snapshot))
             (member xid (snapshot-xip snapshot) :test #'=)))))

(defun heap-tuple-version-key (tuple)
  ;; A retained statement snapshot prevents TID reuse and thus ABA. UPDATE changes TID;
  ;; aborted xmax changes and VACUUM freezing do not change the row version.
  (list (htup-block tuple) (htup-offnum tuple)))

(defun heap-delete-committed-action (tuple block offnum &optional report-conflicts-p)
  "Classify a committed xmax under the target's page lock before following an UPDATE."
  (let ((updated-p (or (/= (htup-ctid-block tuple) block)
                       (/= (htup-ctid-offnum tuple) offnum))))
    (cond
      ((heap-tuple-moved-partitions-p tuple) :partition-move-conflict)
      ((repeatable-read-conflict-p (htup-xmax tuple))
       (list (if updated-p :serialization-update-conflict :serialization-delete-conflict)
             (htup-xmax tuple)))
      ((and updated-p (not (and *backend* (eq (backend-isolation-level *backend*) :repeatable-read))))
       (list :follow (htup-ctid-block tuple) (htup-ctid-offnum tuple) (htup-xmax tuple)))
      ((and report-conflicts-p (not updated-p)) :concurrent-delete)
      (t :skip))))

(defmacro with-dml-publication-lock ((capture-p) &body body)
  "Serialize a captured change with historic publication membership.
Writer admission freezes CAPTURE-P for this XID. Acquire the catalog writer
lock before any page lock and release both before a transaction wait."
  (let ((thunk (gensym "MUTATE-")))
    `(flet ((,thunk () ,@body))
       (declare (dynamic-extent #',thunk))
       (if ,capture-p (with-write-lock (,thunk)) (,thunk)))))

(defun heap-delete-version-action (tuple xid snapshot expected-xmin report-conflicts-p)
  "Classify the target under its content lock. NIL admits qualification
and a possible claim. The caller has already checked ON CONFLICT owners."
  (let ((xmin (htup-xmin tuple))
        (xmax (htup-xmax tuple)))
    (cond
      ((and expected-xmin (/= xmin expected-xmin)) :skip)
      ((= xmax xid) (list :self-modified tuple))
      ((and (not (zerop xmax)) (xid-active-p xmax)) (list :wait xmax))
      ((and (not (zerop xmax)) (xid-committed-p xmax))
       (heap-delete-committed-action tuple (htup-block tuple) (htup-offnum tuple) report-conflicts-p))
      ((not (heap-tuple-visible-p xmin xmax (htup-cid tuple) snapshot
                                  (and *backend* (backend-xid *backend*)) (htup-infomask tuple)))
       :skip)
      ((and (not (zerop xmax)) (not (xid-aborted-p xmax))) :skip))))

(defun heapam-delete-tid (relfilenode columns block offnum xid cid
                          &optional (matches-p (constantly t)) on-delete
                            outside-lock-recheck-p qualified-tuple before-claim report-conflicts-p claim-snapshot
                            moving-p)
  "Delete the latest qualifying version of TID, waiting for a writer.

Under READ COMMITTED, follow a committed update's ctid chain and evaluate
MATCHES-P against the refreshed row before claiming it. Under REPEATABLE READ,
return a serialization-conflict status when the row changed after the retained
snapshot. Return T, the tuple whose xmax was set, its physical location, and a
status keyword. ON-DELETE runs under the page and publication locks and
returns the sixth value. BEFORE-CLAIM runs outside both locks on the
qualified version, which is rechecked before writing xmax. It requires
OUTSIDE-LOCK-RECHECK-P.
A self-modified row is never claimed twice. Return it to the caller
for a command ID check. REPORT-CONFLICTS-P also distinguishes committed
deletion from a failed qualification of a refreshed target.
CLAIM-SNAPSHOT can carry the visibility horizon already refreshed by a prior
claim while the statement continues to evaluate expressions at its original snapshot.
MOVING-P reads the routing decision of the last successful qualification.
It runs under the page lock and must only read private state."
  ;; QUALIFIED-TUPLE identifies the version checked before page acquisition.
  (when before-claim (assert outside-lock-recheck-p))
  (register-relation-writer relfilenode xid)
  (let ((*relation-acquisition-deadlock-check-at* :unarmed)
        (target-block block)
        (target-offnum offnum)
        (snapshot (or claim-snapshot *current-snapshot*))
        (expected-xmin nil)
        (qualified-version (and qualified-tuple (heap-tuple-version-key qualified-tuple)))
        (prepared-version nil)
        (visited nil))
    (loop
      (when (and visited (gethash (cons target-block target-offnum) visited))
        (ereport "XX001" "heap tuple update chain contains a cycle"))
      (let ((action
              (with-dml-publication-lock (on-delete)
                (with-heap-page-lock (relfilenode target-block)
                  (let* ((tuple (heapam-get-tuple relfilenode target-block target-offnum columns))
                         (owner (on-conflict-row-lock-owner relfilenode target-block target-offnum xid))
                         (decision (cond ((null tuple) :skip)
                                         (owner (list :wait owner))
                                         (t (heap-delete-version-action
                                             tuple xid snapshot expected-xmin report-conflicts-p)))))
                    (cond
                      (decision decision)
                      ((and outside-lock-recheck-p
                            (not (equal qualified-version (heap-tuple-version-key tuple))))
                       (list :qualify tuple))
                      ((and before-claim (not (equal prepared-version qualified-version)))
                       (list :prepare-claim tuple))
                      ((and (or outside-lock-recheck-p (funcall matches-p tuple))
                            (heapam-set-xmax relfilenode target-block target-offnum xid cid
                                             (and moving-p (funcall moving-p))))
                       (list :done tuple (when on-delete (funcall on-delete))))
                      (t :skip)))))))
        (case (if (consp action) (car action) action)
          (:done (return (if on-delete
                             (values t (second action) target-block target-offnum :ok (third action))
                             (values t (second action) target-block target-offnum :ok))))
          (:self-modified
           (return (values nil (second action) target-block target-offnum :self-modified)))
          (:concurrent-delete
           (return (values nil nil nil nil :concurrent-delete)))
          (:skip (return (values nil nil nil nil :skip)))
          (:qualify
           (let ((tuple (second action)))
             (setf qualified-version (heap-tuple-version-key tuple))
             (unless (funcall matches-p tuple)
               (return (if report-conflicts-p
                           (values nil tuple target-block target-offnum :recheck-failed)
                           (values nil nil nil nil :skip))))
             (when before-claim
               (funcall before-claim tuple)
               (setf prepared-version qualified-version))))
          (:prepare-claim
           (funcall before-claim (second action))
           (setf prepared-version qualified-version))
          ((:serialization-update-conflict :serialization-delete-conflict :partition-move-conflict)
           (return (values nil nil nil nil (if (consp action) (car action) action))))
          (:wait
           (wait-for-xid (second action) :recheck-on-wakeup-p t)
           ;; READ COMMITTED rechecks a row after its conflicting writer ends.
           ;; REPEATABLE READ retains its original horizon and reports a write
           ;; conflict if the waited-for transaction committed the row.
           (when (or (null *backend*)
                     (eq (backend-isolation-level *backend*) :read-committed))
             (setf snapshot (fresh-delete-snapshot snapshot))
             (when *backend*
               (setf (backend-snapshot *backend*) snapshot))))
          (:follow
           (unless visited
             (setf visited (make-hash-table :test #'equal)))
           (setf (gethash (cons target-block target-offnum) visited) t)
           (setf target-block (second action)
                 target-offnum (third action)
                 expected-xmin (fourth action)
                 snapshot (fresh-delete-snapshot snapshot))
           (when *backend*
             (setf (backend-snapshot *backend*) snapshot))))))))

(defun heapam-prune-page (relfilenode block)
  "Keep heap TIDs stable until VACUUM can establish a removal horizon."
  (declare (ignore relfilenode block))
  0)

(defun htup-visible-p (tuple snapshot)
  (heap-tuple-visible-p (htup-xmin tuple)
                        (htup-xmax tuple)
                        (htup-cid tuple)
                        snapshot
                        (and *backend* (backend-xid *backend*)) (htup-infomask tuple)))

(defun heapam-page-tid-visible-p (page offnum snapshot)
  "Check a line pointer's MVCC visibility without deforming its key."
  (when page
    (with-live-page-item (page offnum offset length)
      (check-heap-item-bounds page offset length)
      (heap-page-item-visible-p page offset snapshot))))

(defun heapam-tid-visible-p (relfilenode block offnum snapshot)
  "Check MVCC visibility when the index key is sufficient to identify the row."
  (with-buf-read-page (page relfilenode block)
    (heapam-page-tid-visible-p page offnum snapshot)))

(defun heap-single-inline-varlena-matches-p (matches page start limit infomask)
  "Call MATCHES on an inline varlena payload without decoding the row.
Return true for external or compressed values so ordinary deformation qualifies them."
  (let ((cursor (single-heap-attribute-cursor page start limit infomask)))
    (when cursor
      (let ((offset (if (and (< cursor limit) (not (zerop (aref page cursor))))
                        cursor
                        (+ start (align-up (- cursor start) 4)))))
        (when (>= offset limit) (ereport "XX001" "truncated heap attribute"))
        (multiple-value-bind (begin end) (heap-inline-varlena-range page offset limit t)
          (or (not begin) (funcall matches page begin end)))))))

(defun heapam-scan-page (page block columns snapshot callback &optional prefilter demand values-filter raw-filter decode-through row-buffer fixed-layout inline-text-reader tid-only-p)
  ;; Keep visibility state private to this page and snapshot, as in the
  ;; fixed-width scans. Only accepted tuples need expanded HTUP metadata.
  (let* ((committed-xid-cache (list nil))
         (state (make-heap-page-visibility committed-xid-cache)))
    (declare (dynamic-extent committed-xid-cache state))
    (do-live-page-items (page offnum off len)
      (multiple-value-bind (visible infomask reference)
          (heap-page-item-visibility page off snapshot (and *backend* (backend-xid *backend*)) state)
        (when (and visible
                   (or (null raw-filter)
                       (funcall raw-filter page off (+ off len) infomask))
                   (or (null prefilter)
                       (funcall prefilter (deform-heap-tuple page columns :demand demand
                                                                          :start off :limit (+ off len)))))
          (if tid-only-p
              (when (eq (funcall callback block offnum) :stop)
                (return-from heapam-scan-page :stop))
              ;; Deform within this line pointer's bounds while the page is held.
              ;; Decoded values do not borrow the page. A caller-supplied row buffer
              ;; is reused for the next tuple and must not escape the callback.
              (multiple-value-bind (values raw-xmin raw-xmax raw-cid raw-infomask
                                    ctid-block ctid-offnum physical-compressed)
                  (cond (row-buffer
                         (or (and fixed-layout
                                  (decode-fixed-heap-row page off (+ off len) infomask fixed-layout row-buffer))
                             (deform-heap-tuple page columns :start off :limit (+ off len)
                                                             :metadata :none :destination row-buffer :inline-text-reader inline-text-reader :decode-through decode-through)))
                        (decode-through
                         (deform-heap-tuple page columns :start off :limit (+ off len)
                                                         :decode-through decode-through))
                        (t (deform-heap-tuple page columns :start off :limit (+ off len))))
                (declare (ignore raw-infomask))
                (when (or (null values-filter) (funcall values-filter values))
                  (let ((tuple (or row-buffer
                                   (make-htup :block block :offnum offnum
                                              :ctid-block ctid-block :ctid-offnum ctid-offnum
                                              :xmin (full-xid-from-32 raw-xmin reference)
                                              :xmax (full-xid-from-32 raw-xmax reference)
                                              :cid raw-cid :infomask infomask
                                              :values values :physical-compressed physical-compressed))))
                    (when (eq (funcall callback tuple) :stop)
                      (return-from heapam-scan-page :stop)))))))))))

(defun acquire-delete-scan-page (handle relfilenode block &optional window)
  "Pin the heap version and check its visibility map bit under one WAL lock.
Use the same batch boundary as heap writers. The map borrow ends here,
but the heap handle protects this version through subsequent callbacks."
  (with-wal-page-batch
    (values (buf-acquire-scan-page handle relfilenode block window)
            (logtest +vm-all-visible-bit+ (visibilitymap-status relfilenode block)))))

(defun scan-visible-page-tids (page block callback raw-filter)
  "Visit qualified slots on a page already visible to the DELETE snapshot.
Like page_collect_tuples in heapam.c, avoid per-row
transaction lookups. Still exclude invalidated subtransaction inserts."
  (do-live-page-items (page offnum off len)
    (let ((infomask (page-u16 page (+ off +heap-tuple-infomask-off+))))
      (when (and (not (logtest +heap-xmin-invalid+ infomask))
                 (or (null raw-filter) (funcall raw-filter page off (+ off len) infomask))
                 (eq (funcall callback block offnum) :stop))
        (return-from scan-visible-page-tids :stop)))))

(defun heapam-scan (relfilenode columns snapshot callback &key prefilter demand values-filter raw-filter decode-through row-buffer inline-text-reader tid-only-p claim-pages-p (blocks :all))
  "Call CALLBACK with each visible HTUP. CALLBACK may return :stop.
PREFILTER receives values from a narrow deformation using zero-based DEMAND.
Only tuples passing PREFILTER reach the main deformation. DECODE-THROUGH is the
last required zero-based slot, -1 for header only, or NIL for all slots.
Later slots remain SQL NULL. VALUES-FILTER tests the resulting vector before
constructing an HTUP. RAW-FILTER can reject a tuple before deformation using
its page, bounds, and infomask. With ROW-BUFFER, CALLBACK receives that reused
values vector instead of an HTUP and must consume it before returning.
Only this private buffer path accepts an INLINE-TEXT-READER for DEFORM-HEAP-TUPLE.
With TID-ONLY-P, pass the block and line-pointer number of each visible raw match as two
arguments. The caller must retain its snapshot while using these locations.
CLAIM-PAGES-P lets batched writers consult private read-ahead again
when taking an owned copy of a page to edit.
BLOCKS may restrict a scan to a sorted list of distinct heap blocks after
a bounded index probe. An empty list means no matches. A function
supplies distinct blocks in order and returns NIL at end of scan."
  (when tid-only-p
    (assert (not (or row-buffer prefilter demand values-filter decode-through inline-text-reader))))
  (let* ((nblocks (when (eq blocks :all) (buf-nblocks relfilenode)))
         (handle (make-buf-page-handle))
         (window (when nblocks (make-sequential-scan-window nblocks)))
         (*smgr-claim-window* (and claim-pages-p window))
         ;; Only the current writer's retained snapshot can use this shortcut.
         ;; Newly created map pages can be ignored for the rest of the scan.
         (mapped (if (and tid-only-p *backend* (>= (or (backend-xid *backend*) 0) +first-normal-xid+)
                          *wal-ready* (null *wal-page-batch*) (not (recovery-in-progress-p))
                          snapshot (eq snapshot *current-snapshot*)
                          (eq snapshot (statement-protection-snapshot nil))
                          (not (current-relation-replacement relfilenode :main))
                          (not (current-relation-replacement relfilenode :visibility)))
                     (* +vm-heap-blocks-per-page+ (buf-nblocks relfilenode :visibility))
                     0))
         ;; Per-tuple visibility checks cost less on sparse pages than
         ;; pinning the heap and map together. Predict that cost from
         ;; the average density so far. The paths cross at about 40 line
         ;; pointers per page. Density never certifies visibility.
         (density 0)
         (fixed-layout (and row-buffer (null decode-through) (make-fixed-heap-row-layout columns))))
    (flet ((scan-block (block)
             ;; A full page of dead rows or raw-filter misses never calls
             ;; the executor. Poll here as in heap_fetch_next_buffer.
             (check-for-interrupts)
             (unwind-protect
                  (multiple-value-bind (page visible)
                      (if (and (< block mapped) (>= density 0))
                          (acquire-delete-scan-page handle relfilenode block window)
                          (buf-acquire-scan-page handle relfilenode block window))
                    (when (and window (plusp mapped) page)
                      (incf density (- (page-lp-count page) 40)))
                    (when (and page
                               (eq :stop
                                   (if visible
                                       (scan-visible-page-tids page block callback raw-filter)
                                       (heapam-scan-page page block columns snapshot callback prefilter demand
                                                         values-filter raw-filter decode-through row-buffer
                                                         fixed-layout inline-text-reader tid-only-p))))
                      (return-from heapam-scan (values))))
               (sb-sys:without-interrupts (buf-release-page handle)))))
      (cond (nblocks (dotimes (block nblocks) (scan-block block)))
            ((functionp blocks) (loop for block = (funcall blocks) while block do (scan-block block)))
            (t (dolist (block blocks) (scan-block block))))))
  ;; The final page may also have been all misses. The handle is free now.
  (check-for-interrupts)
  (values))
