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

(defun logical-verify-and-copy-fragment (cursor expected-crc &optional get-spool)
  "Check the complete decoded event even if it belongs to another database.
Acquire a destination only after verification. Rewind the same cursor for
the copy so the normal write-time CRC also detects a late source change."
  (declare (dynamic-extent get-spool))
  (let ((size (logical-cursor-limit cursor)))
    (unless (<= 1 size #xffffffff)
      (error "invalid logical event cursor"))
    (flet ((encode (sink)
             (when (logical-cursor-stream cursor)
               (unless (file-position (logical-cursor-stream cursor) 0)
                 (error "cannot rewind logical event spool")))
             (setf (logical-cursor-offset cursor) 0)
             (loop for left = (- size (logical-cursor-offset cursor))
                   while (plusp left)
                   do (funcall sink (logical-read-octets cursor (min 65536 left))))))
      (declare (dynamic-extent #'encode))
      (multiple-value-bind (sink metrics) (logical-encoding-sink size)
        (encode sink)
        (multiple-value-bind (count checksum) (funcall metrics)
          (unless (and (= count size) (= checksum expected-crc))
            (error "logical event checksum mismatch"))))
      (when get-spool
        (let ((spool (funcall get-spool)))
          (logical-spool-check-writable spool)
          (with-spool-failure-guard (spool)
            (logical-spool-write-measured spool size expected-crc #'encode))))))
  (values))

(defun logical-encode-bounded (change buffer room &optional overflow-sink)
  "Encode at most ROOM bytes into BUFFER and return the byte count.
On a measuring pass, an event that does not fit goes to OVERFLOW-SINK
including its prefix. On a replay pass ROOM is the measured size and
there is no overflow sink. Fail before copying any part past that bound."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum room))
  (let ((used 0) (overflow nil))
    (declare (type fixnum used))
    (flet ((emit (part)
             (cond (overflow (funcall overflow-sink part))
                   ((and (integerp part) (< used room))
                    (setf (aref buffer used) part)
                    (incf used))
                   ((and (not (integerp part)) (<= (+ used (length part)) room))
                    (replace buffer part :start1 used)
                    (incf used (length part)))
                   (overflow-sink
                    (setf overflow t)
                    (funcall overflow-sink (subseq buffer 0 used))
                    (funcall overflow-sink part))
                   (t (ereport "54000" "logical event exceeds its measured size")))))
      (declare (dynamic-extent #'emit))
      (logical-encode-change change #'emit))
    (unless overflow used)))

(defun logical-measure-change (change limit available)
  "Capture a small resident event on its measuring pass. Larger events
use the streaming counter and checksum without retaining the whole input."
  (multiple-value-bind (counter metrics) (logical-encoding-sink limit)
    (let ((room (min limit available 1024)))
      (if (plusp room)
          (let ((prefix (make-array 1024 :element-type '(unsigned-byte 8))))
            (declare (dynamic-extent prefix))
            (let ((size (logical-encode-bounded change prefix room counter)))
              (when size
                (return-from logical-measure-change (values size nil (subseq prefix 0 size))))))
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
               (let ((event (make-array size :element-type '(unsigned-byte 8))))
                 (unless (and (= (logical-encode-bounded change event size) size)
                              (= (wal-crc32 event) checksum))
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
