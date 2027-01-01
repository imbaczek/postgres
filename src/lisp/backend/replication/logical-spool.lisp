;;;; Stream logical changes into event spools and visit them with scoped cursors.
(in-package #:pg)

(defvar *logical-spool-test-after-measure* nil)

(defun logical-spool-write-measured (spool size checksum encode)
  "Write one frame under the spool's quota. Publish the size and event count
only after a second encoding has matched both measurements."
  (call-with-logical-spool-owner
   spool
   (lambda ()
     (logical-spool-ensure-file spool)
     (logical-spool-write-header spool size checksum)
     (multiple-value-bind (writer written)
         (logical-encoding-sink size (logical-spool-stream spool))
       (funcall encode writer)
       (multiple-value-bind (actual actual-checksum) (funcall written)
         (unless (and (= actual size) (= actual-checksum checksum))
           (error "logical event changed during encoding"))))
     (incf (logical-spool-bytes spool) size)
     (incf (logical-spool-count spool)))))

(defun logical-spool-append-cursor (spool cursor expected-crc)
  "Copy a validated, rewound event into SPOOL without materializing its bytes."
  (logical-spool-check-writable spool)
  (let ((size (logical-cursor-limit cursor)))
    (unless (and (zerop (logical-cursor-offset cursor)) (<= 1 size #xffffffff))
      (error "invalid logical event cursor"))
    (flet ((encode (sink)
             (loop for left = (- size (logical-cursor-offset cursor))
                   while (plusp left)
                   do (funcall sink (logical-read-octets cursor (min 65536 left))))))
      (declare (dynamic-extent #'encode))
      (with-spool-failure-guard (spool)
        (multiple-value-bind (sink metrics) (logical-encoding-sink size)
          (encode sink)
          (multiple-value-bind (count checksum) (funcall metrics)
            (unless (and (= count size) (= checksum expected-crc))
              (error "logical event checksum mismatch"))
            (when (logical-cursor-stream cursor)
              (unless (file-position (logical-cursor-stream cursor) 0)
                (error "cannot rewind logical event spool")))
            (setf (logical-cursor-offset cursor) 0)
            (logical-spool-write-measured spool size checksum #'encode))))))
  (values))

(defun logical-measure-change (change limit available)
  "Keep a small resident event as an owned snapshot on its measuring pass.
The ordinary counting sink does not retain bytes. For an oversized event,
feed it the bounded prefix and keep streaming, preserving the original limit
and the checksum for the second pass without re-reading any source fields."
  (multiple-value-bind (counter metrics) (logical-encoding-sink limit)
    (let ((room (min limit available 1024)))
      (if (plusp room)
          (let ((prefix (make-array 1024 :element-type '(unsigned-byte 8)))
                (used 0)
                (overflow nil))
            (declare (dynamic-extent prefix) (type (integer 0 1024) used))
            (flet ((emit (part)
                     (cond (overflow (funcall counter part))
                           ((and (integerp part) (< used room))
                            (setf (aref prefix used) part)
                            (incf used))
                           ((and (not (integerp part)) (<= (+ used (length part)) room))
                            (replace prefix part :start1 used)
                            (incf used (length part)))
                           (t
                            (setf overflow t)
                            (funcall counter (subseq prefix 0 used))
                            (funcall counter part)))))
              (declare (dynamic-extent #'emit))
              (logical-encode-change change #'emit))
            (unless overflow
              (return-from logical-measure-change (values used nil (subseq prefix 0 used)))))
          (logical-encode-change change counter)))
    (funcall metrics)))

(defun logical-spool-append-change (spool change remaining &key after-measure)
  "Run admission before publishing any event. Check every second encoding
against the measured size and CRC, including the forced mutation test path."
  (logical-spool-check-writable spool)
  (with-spool-failure-guard (spool)
    (let ((room (if (or (logical-spool-stream spool) *logical-spool-test-after-measure*)
                    0 (- *logical-capture-memory-bytes* (logical-spool-bytes spool)))))
      (multiple-value-bind (size checksum snapshot) (logical-measure-change change remaining room)
        (unless (<= 1 size #xffffffff) (error "invalid logical spool event length"))
        (when after-measure (funcall after-measure size))
        (when *logical-spool-test-after-measure*
          (funcall *logical-spool-test-after-measure* change))
        (cond (snapshot (logical-spool-append spool snapshot))
              ((and (null (logical-spool-stream spool))
                    (<= (+ (logical-spool-bytes spool) size) *logical-capture-memory-bytes*))
               (let* ((buffer (make-array size :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
                      (event (logical-encode-change change buffer)))
                 (unless (and (= (length event) size) (= (wal-crc32 event) checksum))
                   (error "logical event changed during encoding"))
                 (logical-spool-append spool event)))
              (t
               (flet ((encode (sink) (logical-encode-change change sink)))
                 (declare (dynamic-extent #'encode))
                 (logical-spool-write-measured spool size checksum #'encode))))
        size))))

(defun logical-spool-visit-cursor (function cursor size &optional stream end)
  "Expire CURSOR even on a callback exit. File visitors must restore the
verified position as well as consuming the cursor's declared byte extent."
  (unwind-protect
       (progn
         (funcall function cursor)
         (unless (and (= (logical-cursor-offset cursor) size)
                      (or (null stream) (eql (file-position stream) end)))
           (error "logical spool cursor did not consume its event")))
    (setf (logical-cursor-stream cursor) nil
          (logical-cursor-bytes cursor) #()
          (logical-cursor-size cursor) nil
          (logical-cursor-offset cursor) 0)))

(defun logical-spool-map-event-cursors (spool function)
  "Visit CRC-verified bounded cursors. A file cursor rereads the checked frame."
  (flet ((memory (events)
           (dolist (event events)
             (logical-spool-visit-cursor
              function (make-logical-cursor :bytes event :expected-crc (wal-crc32 event)) (length event))))
         (file (stream)
           (let ((start nil))
             (logical-spool-map-file-frames
              spool stream 65536
              (lambda (size)
                (declare (ignore size))
                (setf start (file-position stream))
                (unless (integerp start) (error "invalid logical spool event position")))
              nil
              (lambda (size checksum)
                (unless (file-position stream start) (error "cannot seek logical spool event"))
                (logical-spool-visit-cursor
                 function (make-logical-cursor :stream stream :size size :expected-crc checksum)
                 size stream (+ start size)))))))
    (declare (dynamic-extent #'memory #'file))
    (call-with-logical-spool-frames spool #'memory #'file)))
