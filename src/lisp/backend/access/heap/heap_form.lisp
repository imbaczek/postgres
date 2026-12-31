;;;; Heap tuple sizing, construction and batch writers.

(in-package #:pg)

(defun make-heap-layout-scratch (width)
  "Allocate paired offset and varlena vectors for repeated tuple formation."
  (cons (make-array width) (make-array width)))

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
