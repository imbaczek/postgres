;;;; Heap attribute readers, fixed layouts and tuple deformation.

(in-package #:pg)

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

(declaim (inline single-fixed-heap-tuple-offset))

(declaim (inline single-heap-attribute-cursor))

(defun single-heap-attribute-cursor (page start limit infomask)
  "Return the data cursor of a non-NULL attribute in a singleton tuple."
  (declare (inline page-u16))
  (unless (<= 0 start (+ start +size-of-heap-tuple-header+) limit (length page))
    (ereport "XX001" "invalid heap tuple bounds"))
  (let ((cursor (heap-tuple-data-offset page start limit 1 infomask)))
    (unless (or (zerop (page-u16 page (+ start +heap-tuple-natts-off+)))
                (and (logtest infomask +heap-hasnull+)
                     (logbitp 0 (aref page (+ start +size-of-heap-tuple-header+)))))
      cursor)))

(defun single-fixed-heap-tuple-offset (bytes start limit infomask width alignment)
  "Return the offset of a non-NULL fixed-width attribute in a single-column tuple."
  (declare (inline align-up))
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

(declaim (inline decode-heap-varlena))

(defun decode-heap-varlena (bytes offset limit type slot
                            &key fetch-p max-raw-size wide-value character-count-p
                              octet-slots inline-octet-slots wire-text-slots text-sample
                              inline-text-reader reuse retain-compression-p)
  "Decode one aligned attribute and advance the tuple walk exactly once.
Return the value, next offset, optional original compressed datum and
whether this slot needs a TOAST fetch. Even skipped attributes validate
their framing. The caller owns the row and its compression vector."
  (declare (type vector bytes) (type fixnum offset limit slot)
           #+sbcl (inline heap-inline-varlena-extent heap-inline-varlena-range))
  (when (= (aref bytes offset) 1)
    (multiple-value-bind (pointer end)
        (heap-decode-external-varlena bytes offset limit fetch-p max-raw-size)
      (return-from decode-heap-varlena
        (values (cond (pointer pointer) (fetch-p wide-value) (t +null+))
                end nil (not (null pointer))))))
  (multiple-value-bind (end raw-size start) (heap-inline-varlena-extent bytes offset limit)
    (cond
      ((not fetch-p) (values +null+ end))
      ((and max-raw-size (> raw-size max-raw-size)) (values wide-value end))
      ((and start (member type '(:text :varchar :json :jsonb :numeric :bytea)))
       (values (or (and character-count-p (heap-text-character-count bytes start end))
                   (and inline-text-reader (member type '(:text :varchar))
                        (funcall inline-text-reader slot bytes start end))
                   (decode-plain-heap-value bytes start end type slot octet-slots
                                            inline-octet-slots wire-text-slots text-sample reuse))
               end))
      ((member slot octet-slots) (values (heap-inline-octet-count-for-size (- raw-size 4)) end))
      (t
       (let ((payload (if start (subseq bytes start end)
                          (pglz-decompress bytes (- raw-size 4) :start (+ offset 8) :end end))))
         (values (if character-count-p
                     (heap-text-character-count payload 0 (length payload))
                     (heap-decode-varlena-payload payload type))
                 end
                 (and retain-compression-p (not start)
                      (make-heap-compressed-varlena :payload (subseq bytes (+ offset 4) end)))))))))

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
                      (multiple-value-bind (value end compressed external-p)
                          (decode-heap-varlena bytes cursor limit type i
                                               :fetch-p (or (null demand) (= demand i))
                                               :max-raw-size max-varlena-size :wide-value wide-value
                                               :character-count-p character-count-p :octet-slots octet-slots
                                               :inline-octet-slots inline-octet-slots :wire-text-slots wire-text-slots
                                               :text-sample text-sample :inline-text-reader inline-text-reader
                                               :reuse (when (eql i reuse-slot) reuse)
                                               :retain-compression-p (not (eq metadata :none)))
                        (setf (aref values i) value cursor end)
                        (when external-p (setf may-have-external-values-p t))
                        (when compressed
                          (unless physical-compressed
                            (setf physical-compressed (make-array natts :initial-element nil)))
                          (setf (aref physical-compressed i) compressed))))))))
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

(declaim (inline retained-heap-version-p))

(defun retained-heap-version-p (tuple removal-horizon &optional my-xid)
  "Retain the same tuple versions during a heap rewrite and an index build.
A new insertion by the current writer is retained without consulting CLOG."
  (and tuple
       (or (and (eql my-xid (htup-xmin tuple)) (zerop (htup-xmax tuple)))
           (not (tuple-prunable-p (htup-xmin tuple) (htup-xmax tuple) removal-horizon)))))

(defun deform-live-heap-item (page block offnum off len columns &optional toast-visibility-p inline-octet-slots my-xid raw-filter)
  "Deform a tuple whose bounds were verified by the enclosing heap slot walk.
MY-XID is the active full transaction ID. Its rolled-back rows are rejected by
the invalid xmin bit before checking transaction status. RAW-FILTER uses the
HEAPAM-SCAN convention after ruling out abandoned tuple layouts."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type (unsigned-byte 15) off len)
           (inline page-u16 page-u32))
  (let ((mask (page-u16 page (+ off +heap-tuple-infomask-off+))))
    (when (logtest +heap-xmin-invalid+ mask)
      (return-from deform-live-heap-item nil))
    (let ((xmin (full-xid-from-32 (page-u32 page (+ off +heap-tuple-xmin-off+)))))
      ;; An abandoned ALTER TABLE may have written a tuple in a different shape.
      (unless (if toast-visibility-p
                  (not (heap-toast-tuple-visible-p xmin mask))
                  (and (> xmin +frozen-xid+)
                       (not (eql xmin my-xid))
                       (= (clog-get-for-visibility xmin) +clog-aborted+)))
        (when (and raw-filter (not (funcall raw-filter page off (+ off len) mask)))
          (return-from deform-live-heap-item nil))
        (multiple-value-bind (values raw-xmin xmax cid infomask
                              ctid-block ctid-offnum physical-compressed)
            (deform-heap-tuple page columns :start off :limit (+ off len)
              :inline-octet-slots inline-octet-slots)
          (declare (ignore raw-xmin))
          (make-htup :block block :offnum offnum
                     :ctid-block ctid-block :ctid-offnum ctid-offnum
                     :xmin xmin :xmax (full-xid-from-32 xmax) :cid cid
                     :infomask infomask :values values :physical-compressed physical-compressed))))))

(defun heapam-deform-page-item (page block offnum columns &optional toast-visibility-p inline-octet-slots my-xid)
  "Check a single line pointer before decoding either a heap or TOAST tuple."
  (with-live-heap-item (page offnum off len)
    (deform-live-heap-item page block offnum off len columns toast-visibility-p inline-octet-slots my-xid)))

(defun heapam-get-tuple (relfilenode block offnum columns &optional toast-visibility-p)
  "Fetch and deform the live tuple at BLOCK and OFFNUM, or return NIL if absent.
When TOAST-VISIBILITY-P is true, apply the parent-driven TOAST insertion
visibility predicate to the tuple header before decoding its attributes; return
NIL if it fails. This is not an MVCC snapshot check: the caller must establish
visibility and protect the lifetime of the owning parent separately."
  (with-buf-read-page (page relfilenode block)
    (when page
      (heapam-deform-page-item page block offnum columns toast-visibility-p))))

(defun heapam-get-tuple-xids (relfilenode block offnum)
  "Return the full insertion and deletion XIDs for a unique index probe.
Ordinary tuple fetch deforms the row and checks abort status separately.
Leave transaction checks to the caller, including uncommitted versions."
  (with-buf-read-page (page relfilenode block)
    (when page
      (with-live-heap-item (page offnum offset length)
        (unless (logtest +heap-xmin-invalid+ (page-u16 page (+ offset +heap-tuple-infomask-off+)))
          (values (full-xid-from-32 (page-u32 page (+ offset +heap-tuple-xmin-off+)))
                  (full-xid-from-32 (page-u32 page (+ offset +heap-tuple-xmax-off+)))))))))
