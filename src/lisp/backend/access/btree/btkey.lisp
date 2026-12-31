;;;; Encode SQL values as order-preserving B-tree keys.

(in-package #:pg)

(declaim (ftype function encode-index-key))

(defun encode-jsonb-index-value (jsonb)
  "Encode JSONB in the same ordering as SQL-JSONB-COMPARE."
  (let ((out (make-array 0 :element-type '(unsigned-byte 8)
                           :adjustable t :fill-pointer 0)))
    (labels ((byte-out (byte) (vector-push-extend byte out))
             (count-out (number)
               (loop for shift from 24 downto 0 by 8
                     do (byte-out (ldb (byte 8 shift) number))))
             (string-out (value)
               (loop for byte across (string->bytes value)
                     do (if (zerop byte) (progn (byte-out 0) (byte-out 255))
                            (byte-out byte)))
               (byte-out 0) (byte-out 0))
             (emit (value root-p)
               (cond
                 ((eq value :json-null) (byte-out 1))
                 ((stringp value) (byte-out 2) (string-out value))
                 ((sql-numeric-p value)
                  (byte-out 3)
                  (loop for byte across (encode-index-key (list value) '(:numeric))
                        do (byte-out byte)))
                 ((member value '(:json-false :json-true))
                  (byte-out 4) (byte-out (if (eq value :json-true) 1 0)))
                 ((vectorp value)
                  (if (and root-p (zerop (length value)))
                      (byte-out 0)
                      (progn (byte-out 5) (count-out (length value))
                             (loop for child across value do (emit child nil)))))
                 ((and (consp value) (eq (car value) :object))
                  (byte-out 6) (count-out (length (cdr value)))
                  (dolist (pair (cdr value))
                    (string-out (car pair)) (emit (cdr pair) nil)))
                 (t (error "invalid JSONB index value")))))
      (emit (sql-jsonb-value jsonb) t))
    (coerce out '(simple-array (unsigned-byte 8) (*)))))

(defconstant +btree-text-key-tag+ 3)

(declaim (inline index-key-buffer))

(defun index-key-buffer (size scratch)
  "Use SCRATCH only for an exact fit. Key comparisons include the vector length."
  (declare (type (or null (simple-array (unsigned-byte 8) (*))) scratch))
  (if (and scratch (= (length scratch) size))
      scratch
      (make-array size :element-type '(unsigned-byte 8))))

(defun encode-index-octet-key (tag octets terminator-width &optional scratch)
  "Build an exact-size key for one tagged octet value."
  (let ((key (index-key-buffer (+ 1 (length octets) terminator-width) scratch)))
    (setf (aref key 0) tag)
    (replace key octets :start1 1)
    (when (plusp terminator-width) (fill key 0 :start (1+ (length octets))))
    key))

(declaim (inline signed-index-bits))

(defun encode-index-inline-text-key (octets &optional scratch)
  "Encode an already-transcoded singleton text key, or defer zero escaping."
  (unless (zero-octet-position octets)
    (encode-index-octet-key +btree-text-key-tag+ octets 2 scratch)))

(defun encode-index-text-key (text &optional scratch)
  "Encode directly into a singleton key. Embedded zeros need the general
component encoder's escaping, so defer them as for inline text keys."
  (let* ((end (1+ (sql-text-octet-length text)))
         (key (index-key-buffer (+ end 2) scratch)))
    (when (and (eql end (try-copy-utf8-string-to-octets text key 1 end))
               (not (position 0 key :start 1 :end end)))
      (setf (aref key 0) +btree-text-key-tag+
            (aref key end) 0 (aref key (1+ end)) 0)
      key)))

(defun signed-index-bits (value width)
  (let ((bits (* width 8)))
    (logxor (ldb (byte bits 0) value) (ash 1 (1- bits)))))

(defun fixed-index-key-component (value type)
  "Return the tag, ordered bits and byte width of a scalar index component."
  (case type
    (:int2 (values 5 (signed-index-bits value 2) 2))
    (:int4 (values 1 (signed-index-bits value 4) 4))
    (:int8 (values 2 (signed-index-bits value 8) 8))
    (:date (values 8 (signed-index-bits value 4) 4))
    (:time (values 9 (signed-index-bits value 8) 8))
    (:timestamp (values 10 (signed-index-bits value 8) 8))
    (:timestamptz (values 11 (signed-index-bits value 8) 8))
    (:float4 (values 6 (sql-float-index-bits value type) 4))
    (:float8 (values 7 (sql-float-index-bits value type) 8))
    (:interval (values 12 (signed-index-bits (sql-interval-comparison-value value) 16) 16))
    ((:oid :regcollation) (check-type value (unsigned-byte 32)) (values 14 value 4))
    ((:pg-lsn :xid8 :oid8) (check-type value (unsigned-byte 64)) (values 24 value 8))
    (:bool (values 19 (if value 1 0) 1))))

(defun append-bit-index-key (bits output)
  "Append seven-bit groups ranked in prefix order. A short final group
(including an empty group after a multiple of seven bits) is a distinct
terminal rank, so subsequent composite columns cannot extend this key.
In a preorder walk of the seven-level binary tree, following a zero skips
the parent, while following a one skips the parent and the zero subtree."
  (vector-push-extend 21 output)
  (loop with length = (length bits)
        for start from 0 to length by 7
        for end = (min (+ start 7) length)
        do (vector-push-extend
            (loop for i from start below end
                  for remaining downfrom 7
                  sum (if (char= (char bits i) #\1) (ash 1 remaining) 1))
            output)))

(defun append-inet-index-key (value output)
  "Encode family, a self-delimiting network prefix, and the full host address."
  (multiple-value-bind (address prefix) (sql-inet-parts value)
    (vector-push-extend 22 output)
    (vector-push-extend (length address) output)
    ;; Seven-bit groups are ranked in preorder so a shorter prefix sorts first.
    (loop for start from 0 to prefix by 7
          for end = (min (+ start 7) prefix)
          do (vector-push-extend
              (loop for i from start below end
                    for remaining downfrom 7
                    sum (if (logbitp (- 7 (logand i 7)) (aref address (ash i -3)))
                            (ash 1 remaining)
                            1))
              output))
    (loop for octet across address do (vector-push-extend octet output))))

(defun unsigned-array-index-key-size (array)
  (let ((elements (sql-array-elements array)))
    (+ 6 (* 8 (length (sql-array-dimensions array)))
       (length elements) (* 8 (- (length elements) (count +null+ elements))))))

(defun write-unsigned-array-index-key (array key start)
  "Write one complete unsigned array component into a pre-sized key span."
  (declare (type (vector (unsigned-byte 8)) key) (type fixnum start))
  (let ((position start)
        (dimensions (sql-array-dimensions array)))
    (declare (type fixnum position))
    (flet ((store-byte (byte)
             (setf (aref key position) byte)
             (incf position))
           (store-word (word width)
             (declare (type (unsigned-byte 64) word) (type fixnum width))
             (loop for shift fixnum from (* 8 (1- width)) downto 0 by 8
                   do (setf (aref key position) (ldb (byte 8 shift) word))
                      (incf position))))
      (declare (inline store-byte store-word))
      (store-byte 25)
      (loop for value across (sql-array-elements array)
            do (if (eq value +null+)
                   (store-byte 2)
                   (progn
                     (check-type value (unsigned-byte 64))
                     (store-byte 1)
                     (store-word value 8))))
      (store-byte 0)
      (store-word (length dimensions) 4)
      (dolist (dimension dimensions)
        (store-word dimension 4))
      (dolist (lower (sql-array-lower-bounds array))
        (store-word (logxor (logand lower #xffffffff) #x80000000) 4))))
  key)

(declaim (inline encode-single-index-component))

(declaim (inline write-fixed-index-key-component))

(defun write-fixed-index-key-component (key start tag bits width)
  "Fill one fixed-width component using the ordered tag and bits."
  (setf (aref key start) tag)
  (loop for offset from (1+ start)
        for shift from (* 8 (1- width)) downto 0 by 8
        do (setf (aref key offset) (ldb (byte 8 shift) bits)))
  key)

(declaim (inline match-fixed-index-key-component))

(defun match-fixed-index-key-component (key start limit value type)
  "Return the next byte when KEY encodes VALUE at START, or NIL on mismatch.
Compare normalized bits in place so TOAST and index-only scans can check
an existing key without allocating an encoded copy."
  (when (eq value +null+)
    (return-from match-fixed-index-key-component
      (and (< start limit) (zerop (aref key start)) (1+ start))))
  (multiple-value-bind (tag bits width) (fixed-index-key-component value type)
    (let ((end (+ start 1 width)))
      (and (<= end limit) (= (aref key start) tag)
           (loop for pos from (1+ start) below end
                 for shift from (* 8 (1- width)) downto 0 by 8
                 always (= (aref key pos) (ldb (byte 8 shift) bits)))
           end))))

(defun encode-single-index-component (value type &optional scratch)
  "Encode common standalone keys directly, returning NIL for the general path."
  (unless (eq value +null+)
    (multiple-value-bind (tag bits width) (fixed-index-key-component value type)
      (when tag
        (return-from encode-single-index-component
          (write-fixed-index-key-component
           (index-key-buffer (1+ width) scratch)
           0 tag bits width)))))
  (case type
    ((:pg-lsn-array :xid8-array :oid8-array)
     (when (sql-array-p value)
       (write-unsigned-array-index-key
        value (make-array (unsigned-array-index-key-size value)
                          :element-type '(unsigned-byte 8)) 0)))
    (:uuid
     (when (sql-uuid-p value)
       (encode-index-octet-key 20 (sql-uuid-bytes value) 0 scratch)))
    ((:varchar :text :name)
     (when (stringp value)
       (encode-index-text-key value scratch)))))

(defun append-numeric-index-key (value output)
  "Order by sign, decimal exponent and significant digits, as in
cmp_var_common. The heap's base-10000 representation preserves scale
but cannot be compared bytewise. Pack the comparison digits so a wide
key still fits beside its typed return tuple.

A leading pair fits in one byte. Each further seven digits fit in three
bytes with a nonzero first byte. Right-pad the last group with zeros.
The zero terminator sorts before any further group, even in a composite
key. Complement magnitude bytes, including the terminator, for negatives."
  (vector-push-extend 4 output)
  (case value
    (:numeric-negative-infinity (vector-push-extend 0 output))
    (:numeric-positive-infinity (vector-push-extend 4 output))
    (:numeric-nan (vector-push-extend 5 output))
    (otherwise
     (let* ((coefficient (sql-numeric-coefficient value))
            (negative (minusp coefficient)))
       (when (zerop coefficient)
         (return-from append-numeric-index-key (vector-push-extend 2 output)))
       (vector-push-extend (if negative 1 3) output)
       (let* ((digits (format nil "~d" (abs coefficient)))
              (end (length digits))
              (exponent (- end (sql-numeric-scale value))))
         (loop while (char= (char digits (1- end)) #\0) do (decf end))
         (flet ((emit (bits width)
                  (loop for shift from (* 8 (1- width)) downto 0 by 8
                        for byte = (ldb (byte 8 shift) bits)
                        do (vector-push-extend (if negative (logxor byte #xff) byte) output)))
                (group (start width)
                  (loop with n = 0 for i from start below (+ start width)
                        do (setf n (+ (* n 10) (if (< i end) (digit-char-p (char digits i)) 0)))
                        finally (return n))))
           (emit (signed-index-bits exponent 4) 4)
           (emit (1+ (group 0 2)) 1)
           (loop for start from 2 below end by 7
                 do (emit (+ #x10000 (group start 7)) 3))
           (emit 0 1)))))))

(defun encode-index-key (values types &optional scratch)
  "Encode index column values so that byte-wise order matches SQL order for
supported types. Null sorts before any non-null value; ints are sign-flipped.
Bytea escapes zero octets and uses a zero terminator to preserve lexicographic
order, including prefixes, in composite keys. SCRATCH may be a private octet vector from a
closed scan. A singleton encoder can overwrite it even on fallback."
  (when (and (null (rest values)) (null (rest types)))
    (let ((key (encode-single-index-component (first values) (first types) scratch)))
      (when key (return-from encode-index-key key))))
  ;; Reserve one small buffer for common fixed-width keys and their type tag.
  (let ((out (make-array 17 :adjustable t :fill-pointer 0
                            :element-type '(unsigned-byte 8))))
    (labels ((push-byte (b) (vector-push-extend b out))
             (push-int-be (v bytes)
               (loop for shift from (* 8 (1- bytes)) downto 0 by 8
                     do (push-byte (ldb (byte 8 shift) v))))
             (push-terminated-octets (bytes)
               (cond ((zero-octet-position bytes)
                      (loop for byte across bytes
                            do (push-byte byte)
                               (when (zerop byte) (push-byte 255))))
                     (t
                      ;; The common text case needs no escaping. Append it as
                      ;; one contiguous span, including within a composite key.
                      (let* ((start (fill-pointer out))
                             (end (+ start (length bytes))))
                        (when (> (+ end 2) (array-total-size out))
                          (setf out (adjust-array out (max (+ end 2) (* 2 (array-total-size out))))))
                        (setf (fill-pointer out) end)
                        (replace out bytes :start1 start))))
               (push-byte 0)
               (push-byte 0)))
      (loop for v in values
            for ty in types
            do (multiple-value-bind (tag bits width)
                   (unless (eq v +null+) (fixed-index-key-component v ty))
                 (cond
                   ((eq v +null+)
                    (push-byte 0))
                   (tag
                    (push-byte tag)
                    (push-int-be bits width))
                   ((eq ty :uuid)
                    (push-byte 20)
                    (loop for octet across (sql-uuid-bytes v) do (push-byte octet)))
                   ((eq ty :timetz)
                    (push-byte 13)
                    (multiple-value-bind (utc zone) (sql-timetz-comparison-values v)
                      (push-int-be (signed-index-bits utc 8) 8)
                      (push-int-be (signed-index-bits zone 4) 4)))
                   ((eq ty :numeric) (append-numeric-index-key v out))
                   ((member ty '(:pg-lsn-array :xid8-array :oid8-array))
                    (let* ((start (fill-pointer out))
                           (end (+ start (unsigned-array-index-key-size v))))
                      (when (> end (array-total-size out))
                        (setf out (adjust-array out (max end (* 2 (array-total-size out))))))
                      (setf (fill-pointer out) end)
                      (write-unsigned-array-index-key v out start)))
                   ((member ty '(:bytea-array :jsonb-array :inet-array))
                    (push-byte (ecase ty (:bytea-array 17) (:jsonb-array 18) (:inet-array 23)))
                    (loop for item across (sql-array-elements v)
                          do (if (eq item +null+)
                                 (push-byte 2)
                                 (progn
                                   (push-byte 1)
                                   (ecase ty
                                     (:bytea-array (push-terminated-octets item))
                                     (:jsonb-array (push-terminated-octets (encode-jsonb-index-value item)))
                                     (:inet-array (append-inet-index-key item out))))))
                    (push-byte 0)
                    (push-int-be (length (sql-array-dimensions v)) 4)
                    (dolist (dimension (sql-array-dimensions v))
                      (push-int-be dimension 4))
                    (dolist (lower (sql-array-lower-bounds v))
                      (push-int-be (logxor (logand lower #xffffffff) #x80000000) 4)))
                   ((eq ty :inet)
                    (append-inet-index-key v out))
                   ((eq ty :jsonb)
                    (push-byte 16)
                    (loop for byte across (encode-jsonb-index-value v) do (push-byte byte)))
                   ((eq ty :bytea)
                    (check-type v (vector (unsigned-byte 8)))
                    (push-byte 15)
                    (push-terminated-octets v))
                   ((member ty '(:bit :varbit))
                    (append-bit-index-key v out))
                   ((member ty '(:varchar :text :name))
                    (push-byte +btree-text-key-tag+)
                    (push-terminated-octets (string->bytes v)))
                   (t
                    (ereport "XX000" "unsupported index key type ~a" ty))))))
    (coerce out '(simple-array (unsigned-byte 8) (*)))))
