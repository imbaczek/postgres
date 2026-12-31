;;;; Inline, compressed and external datum framing, payload conversion and TOAST chunks.

(in-package #:pg)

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
