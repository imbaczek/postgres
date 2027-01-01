;;;; Binary COPY borrows frontend spans and reuses the Bind and DataRow codecs.

(in-package #:pg)

(defparameter +copy-binary-header+
  ;; Signature, flags and extension length. Only the signature is fixed on input.
  (make-array 19 :element-type '(unsigned-byte 8)
                 :initial-contents '(80 71 67 79 80 89 10 255 13 10 0  0 0 0 0  0 0 0 0)))

(defstruct (copy-binary-reader (:copier nil))
  next-frame
  (bytes (make-array 0 :element-type '(unsigned-byte 8)) :type (simple-array (unsigned-byte 8) (*)))
  (offset 0 :type fixnum)
  (scratch (make-payload)))

(defun read-copy-binary-span (reader size &optional eof-ok skip)
  "Borrow SIZE bytes until the next call. Join only fragmented fields, growing
with received data, never with an unchecked frontend length. An extension
can be skipped without retaining its bytes. Only the row count permits EOF."
  (declare (type copy-binary-reader reader) (type fixnum size))
  (let* ((bytes (copy-binary-reader-bytes reader))
         (offset (copy-binary-reader-offset reader))
         (end (+ offset size)))
    (when (<= end (length bytes))
      (setf (copy-binary-reader-offset reader) end)
      (return-from read-copy-binary-span (values bytes offset end))))
  (let ((scratch (copy-binary-reader-scratch reader)))
    (setf (fill-pointer scratch) 0)
    (loop with remaining = size
          for bytes = (copy-binary-reader-bytes reader)
          for start = (copy-binary-reader-offset reader)
          for take = (min remaining (- (length bytes) start))
          do (when (and (plusp take) (not skip))
               (payload-push-span scratch bytes start (+ start take)))
             (when (zerop (decf remaining take))
               (setf (copy-binary-reader-offset reader) (+ start take))
               (return (values (sb-ext:array-storage-vector scratch) 0 size)))
             (let ((frame (funcall (copy-binary-reader-next-frame reader))))
               (unless frame
                 (if eof-ok (return nil) (ereport "22P04" "unexpected EOF in COPY data")))
               (setf (copy-binary-reader-bytes reader) frame
                     (copy-binary-reader-offset reader) 0)))))

(defun read-copy-binary-header (reader)
  "ReceiveCopyBinaryHeader ignores low flag bits and skips a nonnegative extension."
  (multiple-value-bind (bytes offset) (read-copy-binary-span reader 19)
    (when (mismatch bytes +copy-binary-header+ :start1 offset :end1 (+ offset 11) :end2 11)
      (ereport "22P04" "COPY file signature not recognized"))
    (unless (zerop (bytes-to-u16 bytes (+ offset 11)))
      (ereport "22P04" "unrecognized critical flags in COPY file header"))
    (let ((size (read-wire-integer bytes (+ offset 15) :int4)))
      (when (minusp size) (ereport "22P04" "invalid COPY file header extension length"))
      (when (plusp size) (read-copy-binary-span reader size nil t)))))

(defun read-copy-binary-field (reader column size)
  (multiple-value-bind (bytes start end) (read-copy-binary-span reader size)
    (let* ((type (pg-column-type column))
           (typmod (pg-column-typmod column))
           (value (extended-binary-input bytes type nil start end)))
      (if (and typmod (>= typmod 0))
          (coerce-dml-assignment-value value type type typmod)
          value))))

(defun read-copy-binary-row (reader columns attnums)
  "Receive and convert one field at a time, in transfer order. The returned
values own their bytes even if a later field reuses the same scratch space."
  (let ((row (make-array (length columns) :initial-element +null+))
        (used (+ 2 (* 4 (length attnums)))))
    (loop for n in attnums for index = (1- n)
          do (multiple-value-bind (bytes offset) (read-copy-binary-span reader 4)
               (let ((size (read-wire-integer bytes offset :int4)))
                 (cond ((= size -1))
                       ((minusp size) (ereport "22P04" "invalid field size"))
                       ((> (incf used size) +max-query-message-size+)
                        (ereport "54000" "COPY row exceeds the size limit"))
                       (t (setf (svref row index)
                                (read-copy-binary-field reader (aref columns index) size)))))))
    (fill-copy-defaults row columns attnums)))

(defun map-copy-binary-rows (next-frame columns attnums emit)
  "Accept a protocol EOF between rows. After a trailer require immediate
protocol EOF so that trailing bytes and CopyFail cannot commit the load."
  (let ((reader (make-copy-binary-reader :next-frame next-frame))
        (width (length attnums)))
    (read-copy-binary-header reader)
    (loop
      (check-for-interrupts)
      (multiple-value-bind (bytes offset) (read-copy-binary-span reader 2 t)
        (unless bytes (return))
        (let ((count (read-wire-integer bytes offset :int2)))
          (cond ((= count -1)
                 (when (read-copy-binary-span reader 1 t)
                   (ereport "22P04" "received copy data after EOF marker"))
                 (return))
                ((/= count width)
                 (ereport "22P04" "row field count is ~d, expected ~d" count width))
                (t (funcall emit (read-copy-binary-row reader columns attnums)))))))))

(defun encode-copy-binary-frame (row targets buffer start first)
  "A binary CopyData row has exactly the DataRow body. The first frame
also contains the file header. Publish the envelope only if both fit."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer) (type fixnum start))
  (let* ((at (if first (+ start (length +copy-binary-header+)) start))
         (end (encode-small-select-data-row row targets buffer at)))
    (when end
      (when first
        (replace buffer +copy-binary-header+ :start1 (+ start 5))
        (store-wire-u32 buffer (1+ start) (- end start 1)))
      (setf (aref buffer start) (char-code #\d))
      end)))

(defun send-copy-binary-trailer (stream count)
  (let ((output (make-payload)))
    (when (zerop count) (payload-push output +copy-binary-header+))
    (payload-push-u16 output #xffff)
    (copy-write-frame stream #\d output :flush nil)))
