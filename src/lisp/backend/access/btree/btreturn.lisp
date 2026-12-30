;;;; btreturn.lisp -- Return SQL values owned by the caller of a B-tree scan.

(in-package #:pg)

(defun btree-return-key-layout (type)
  "Return the tag and width only for components whose ordered bytes retain
the SQL value. Numeric scale, float signs and interval fields need an image."
  (case type
    ((:int2 :int4 :int8 :date :time :timestamp :timestamptz :bool
      :oid :regcollation :pg-lsn :xid8 :oid8)
     (multiple-value-bind (tag bits width) (fixed-index-key-component 0 type)
       (declare (ignore bits))
       (values tag width)))
    (:uuid (values 20 16))
    (:bytea (values 15 nil))
    ((:varchar :text :name) (values +btree-text-key-tag+ nil))))

(defun btree-return-octets (page start limit text-p)
  "Consume an escaped component. Two zeros end the component and
0,255 stands for a single zero in the value. The common text case
needs no intermediate octet vector."
  (loop with escapes = 0
        for pos = start then (+ stop 2)
        for stop = (position 0 page :start pos :end limit)
        do (unless (and stop (< (1+ stop) limit))
             (ereport "XX001" "unterminated index key"))
           (case (aref page (1+ stop))
             (0
              (let ((end (+ stop 2)))
                (when (zerop escapes)
                  (return (values (if text-p
                                      (bytes->string page :start start :end stop)
                                      (subseq page start stop))
                                  end)))
                (let ((out (make-array (- stop start escapes) :element-type '(unsigned-byte 8))))
                  (loop with src = start for dst below (length out)
                        for byte = (aref page src)
                        do (setf (aref out dst) byte)
                           (incf src (if (zerop byte) 2 1)))
                  (return (values (if text-p (bytes->string out) out) end)))))
             (255 (incf escapes))
             (otherwise (ereport "XX001" "invalid index key escape")))))

(defun btree-return-key-fields (columns)
  "Bind tags and widths once. Computing the ordering bias for each
64-bit key would allocate a bignum even when the value fits a fixnum."
  (let ((fields (loop for column across columns
                      for type = (pg-column-type column)
                      collect (multiple-value-bind (tag width) (btree-return-key-layout type)
                                (list (1- (pg-column-attnum column)) type tag width)))))
    (when (some (lambda (field) (or (third field) (eq :numeric (second field)))) fields) fields)))

(defun btree-return-component (page start limit expected width)
  "Read one typed component from the ordered key. Signed integers use a
big-endian bias. Subtract the bias in the high word before combining it
with the low word so that a small int8 result stays a fixnum."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type fixnum start limit) (optimize (speed 3)))
  (when (>= start limit) (ereport "XX001" "truncated index key"))
  (let ((tag (aref page start))
        (pos (1+ start)))
    (when (zerop tag) (return-from btree-return-component (values +null+ pos)))
    (unless (eql expected tag) (ereport "XX001" "wrong index key type"))
    (unless width
      (return-from btree-return-component
        (btree-return-octets page pos limit (= tag +btree-text-key-tag+))))
    (when (> (+ pos width) limit) (ereport "XX001" "truncated fixed index key"))
    (values
     (ecase tag
       (5 (- (bytes-to-u16 page pos) #x8000))
       ((1 8) (- (bytes-to-u32 page pos) #x80000000))
       ((2 9 10 11 24)
        (+ (ash (- (bytes-to-u32 page pos) (if (= tag 24) 0 #x80000000)) 32)
           (bytes-to-u32 page (+ pos 4))))
       (14 (bytes-to-u32 page pos))
       (19 (case (aref page pos)
             (0 nil) (1 t)
             (otherwise (ereport "XX001" "invalid Boolean index key"))))
       (20 (sql-uuid-from-octets page pos)))
     (+ pos width))))

(defstruct btree-return-layout
  "Derived once per scan. IMAGE reads the typed payload through a
private buffer. Projection can retain each datum after the next pull.
KEYS is absent when the image already supplies the whole row."
  width keys image buffer)

(defun btree-return-numeric (page start limit scale)
  "Invert APPEND-NUMERIC-INDEX-KEY using this TID's display scale.
Trailing zeroes are immaterial to comparisons. Restore them only after
validating the magnitude and the exact division of any group padding."
  (labels ((bad () (ereport "XX001" "invalid numeric index key"))
           (take ()
             (when (>= start limit) (bad))
             (prog1 (aref page start) (incf start))))
    (let ((tag (take)))
      (when (and (zerop tag) (eq scale +null+))
        (return-from btree-return-numeric (values +null+ start)))
      (unless (and (= tag 4) (typep scale '(integer 0 16383))) (bad)))
    (let ((sign (take)))
      (case sign
        (2 (values (make-sql-decimal 0 scale) start))
        ((0 4 5)
         (unless (zerop scale) (bad))
         (values (case sign (0 :numeric-negative-infinity) (4 :numeric-positive-infinity)
                       (5 :numeric-nan)) start))
        ((1 3)
         (let ((mask (if (= sign 1) #xff 0)))
           (flet ((octet () (logxor (take) mask)))
             (let* ((exponent (progn
                                (when (> (+ start 4) limit) (bad))
                                (prog1 (- (logxor (bytes-to-u32 page start)
                                                  (if (= sign 1) #xffffffff 0))
                                          #x80000000)
                                  (incf start 4))))
                    (digits (- (octet) 1))
                    (width 2)
                    (last digits))
               (unless (and (<= -16382 exponent 131072) (<= 10 digits 99)) (bad))
               (loop for high = (octet) until (zerop high)
                     do (setf last (+ (ash (1- high) 16) (ash (octet) 8) (octet)))
                        (unless (< last 10000000) (bad))
                        (incf width 7)
                        (setf digits (+ (* digits 10000000) last)))
               (let ((power (- (+ exponent scale) width)))
                 (unless (and (plusp last) (>= power -6)) (bad))
                 (multiple-value-bind (coefficient remainder)
                     (if (minusp power)
                         (truncate digits (sql-numeric-power-of-ten (- power)))
                         (values (* digits (sql-numeric-power-of-ten power)) 0))
                   (unless (zerop remainder) (bad))
                   (values (make-sql-decimal (if (= sign 1) (- coefficient) coefficient) scale)
                           start)))))))
        (otherwise (bad))))))

(defun btree-validate-fixed-image-key (page start limit value type)
  "Validate a normalized fixed key against the row image without allocating
an encoded key, then return the next byte. Float signs and interval fields
retain their image values."
  (when (eq value +null+)
    (unless (and (< start limit) (zerop (aref page start)))
      (ereport "XX001" "index key does not match return tuple"))
    (return-from btree-validate-fixed-image-key (1+ start)))
  (multiple-value-bind (tag bits width) (fixed-index-key-component value type)
    (let ((end (+ start 1 width)))
      (unless (and (<= end limit) (= (aref page start) tag)
                   (loop for pos from (1+ start) below end
                         for shift from (* 8 (1- width)) downto 0 by 8
                         always (= (aref page pos) (ldb (byte 8 shift) bits))))
        (ereport "XX001" "index key does not match return tuple"))
      end)))

(defun btree-return-key-values (page start limit fields row &optional image)
  "Scatter key components into heap slots. Pair numeric keys with the
scale at their own position in the typed image, even when two index
positions name the same column. Other normalized keys have full images."
  (loop with pos = 0 for (slot type expected width) in fields
        do (cond (expected
                  (multiple-value-bind (value next) (btree-return-component page start limit expected width)
                    (setf (svref row slot) value start next)))
                 ((eq type :numeric)
                  (multiple-value-bind (value next) (btree-return-numeric page start limit (svref image pos))
                    (setf (svref row slot) value start next)))
                 ((member type '(:float4 :float8 :interval))
                  (setf start (btree-validate-fixed-image-key page start limit (svref row slot) type)))
                 (t
                  (let* ((encoded (encode-index-key (list (svref row slot)) (list type)))
                         (size (length encoded)))
                    (unless (and (<= (+ start size) limit)
                                 (zerop (compare-octet-vector-to-span encoded page start size)))
                      (ereport "XX001" "index key does not match return tuple"))
                    (incf start size))))
        unless expected do (incf pos))
  (unless (= start limit) (ereport "XX001" "trailing bytes in index key"))
  row)

(defun deform-index-return-tuple (page start limit columns &optional destination)
  "Decode an owned vector in index order. START is the heap codec's
alignment origin. Only the attribute count and later bytes exist here.
Never request transaction metadata or heap TOAST provenance."
  (unless (= (length columns) (page-u16 page (+ start +heap-tuple-natts-off+)))
    (ereport "XX001" "wrong column count in index leaf return tuple"))
  (let ((values (deform-heap-tuple page columns :start start :limit limit
                                                :destination destination :metadata :none)))
    (when (some #'heap-external-varlena-p values)
      (ereport "XX001" "external value in index leaf return tuple"))
    values))

(defun bind-index-return-image (columns)
  "Prepare the heap decoder for the leaf's typed columns.
A successful inline read of the final field proves that the no-NULL
fixed prefix fits. Otherwise the general decoder handles the tuple."
  (let* ((fixed (make-fixed-heap-row-layout columns))
         (last (1- (length columns)))
         (type (unless fixed (pg-column-type (aref columns last))))
         (prefix (and (member type '(:numeric :text :varchar :bytea))
                      (make-fixed-heap-row-layout (subseq columns 0 last))))
         (suffix (and prefix (make-inline-value-reader columns last (when (eq type :bytea) #'subseq)))))
    (lambda (page start limit row buffer)
      (let ((mask (page-u16 page (+ start +heap-tuple-infomask-off+))))
        (unless (or (and fixed (decode-fixed-heap-row page start limit mask fixed buffer))
                    (and suffix
                         (multiple-value-bind (value handled) (funcall suffix page start limit mask)
                           (when handled
                             (fill-fixed-heap-row buffer page start (cdr prefix) 0 last)
                             (setf (svref buffer last) value)
                             t))))
          (deform-index-return-tuple page start limit columns buffer)))
      (loop for column across columns for value across buffer
            do (setf (svref row (1- (pg-column-attnum column))) value)))))

(defun btree-scan-current-values (cursor layout &optional destination)
  "Return the last TID's SQL values in heap order before advancing the
cursor. The caller must still hold the lease for this descent. Posting
members share a lossless key. A typed image belongs to one TID."
  (declare (type btree-return-layout layout) (type (or null simple-vector) destination)
           (inline page-u16 page-u32 page-get-lp page-upper page-lower page-lp-count))
  (let* ((frame (car (btree-scan-cursor-stack cursor)))
         (page (btree-scan-frame-page frame))
         (slot (- (the fixnum (btree-scan-frame-next frame)) (btree-scan-cursor-step cursor))))
    (declare (type (simple-array (unsigned-byte 8) (*)) page) (type (unsigned-byte 16) slot))
    (with-slots (keys image width buffer) layout
      (with-live-page-item (page slot start size)
        (multiple-value-bind (field count key-end tuple) (btree-leaf-item-shape page start size)
          (declare (ignore count))
          (unless (eq (null tuple) (null image))
            (ereport "XX001" "unexpected index leaf format"))
          (let ((row (if destination (fill destination +null+)
                         (make-array width :initial-element +null+))))
            (when tuple
              ;; Keep hoff, alignment and the null bitmap in heap coordinates.
              ;; No decoder may inspect the omitted prefix before the tag.
              (funcall image page (- tuple +btree-return-prefix+) (+ start size) row buffer))
            (cond ((null keys) row)
                  ((logbitp 15 field)
                   (let ((key (btree-logical-key (btree-unpack-key (subseq page start key-end) field))))
                     (btree-return-key-values key 0 (length key) keys row buffer)))
                  (t (btree-return-key-values page (+ start 2) key-end keys row buffer)))))))))
