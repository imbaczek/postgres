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

(defun btree-return-component (page start limit column)
  "Read one typed component from the ordered key. Signed integers use a
big-endian bias. Subtract the bias in the high word before combining it
with the low word so that a small int8 result stays a fixnum."
  (when (>= start limit) (ereport "XX001" "truncated index key"))
  (let ((tag (aref page start))
        (pos (1+ start)))
    (when (zerop tag) (return-from btree-return-component (values +null+ pos)))
    (multiple-value-bind (expected width) (btree-return-key-layout (pg-column-type column))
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
       (+ pos width)))))

(defstruct btree-return-layout
  "Derived once per scan. IMAGE columns use a private deformation
buffer. Each returned datum is independent of that buffer and of the
page. KEYS is absent when the image already supplies the whole row."
  width keys image buffer)

(defun btree-return-key-values (page start limit columns &optional destination)
  "Scatter lossless components into heap slots. In mixed keys, validate
and skip each normalized field using its typed value. Reusing the key
encoder here avoids a second parser for variable-length numeric keys."
  (let ((row (or destination (make-array (length columns)))))
    (loop for column across columns
          for slot = (1- (pg-column-attnum column))
          for type = (pg-column-type column)
          do (if (btree-return-key-layout type)
                 (multiple-value-bind (value next) (btree-return-component page start limit column)
                   (setf (svref row slot) value start next))
                 (let* ((encoded (encode-index-key (list (svref row slot)) (list type)))
                        (size (length encoded)))
                   (unless (and (<= (+ start size) limit)
                                (zerop (compare-octet-vector-to-span encoded page start size)))
                     (ereport "XX001" "index key does not match return tuple"))
                   (incf start size))))
    (unless (= start limit) (ereport "XX001" "trailing bytes in index key"))
    row))

(defun deform-index-return-tuple (page start limit columns &optional destination)
  "Decode a bounded, validated return image into an owned vector in
index order. The format marker replaces xmin. No transaction fields
are interpreted and the index never supplies heap TOAST provenance."
  (unless (= (length columns) (page-u16 page (+ start +heap-tuple-natts-off+)))
    (ereport "XX001" "wrong column count in index leaf return tuple"))
  (let ((values (deform-heap-tuple page columns :start start :limit limit
                                                :destination destination :metadata :none)))
    (when (some #'heap-external-varlena-p values)
      (ereport "XX001" "external value in index leaf return tuple"))
    values))

(defun btree-scan-current-values (cursor layout &optional destination)
  "Return the last TID's SQL values in heap order before advancing the
cursor. The caller must still hold the lease for this descent. Posting
members share a lossless key. A typed image belongs to one TID."
  (let* ((frame (car (btree-scan-cursor-stack cursor)))
         (page (btree-scan-frame-page frame))
         (slot (- (btree-scan-frame-next frame) (btree-scan-cursor-step cursor))))
    (with-slots (keys image width buffer) layout
      (with-live-page-item (page slot start size)
        (multiple-value-bind (field count key-end tuple) (btree-leaf-item-shape page start size)
          (declare (ignore count))
          (unless (eq (null tuple) (null image))
            (ereport "XX001" "unexpected index leaf format"))
          (let ((row (if destination (fill destination +null+)
                         (make-array width :initial-element +null+))))
            (when tuple
              (deform-index-return-tuple page tuple (+ start size) image buffer)
              (loop for column across image for value across buffer
                    do (setf (svref row (1- (pg-column-attnum column))) value)))
            (cond ((null keys) row)
                  ((logbitp 15 field)
                   (let ((key (btree-logical-key (btree-unpack-key (subseq page start key-end) field))))
                     (btree-return-key-values key 0 (length key) keys row)))
                  (t (btree-return-key-values page (+ start 2) key-end keys row)))))))))
