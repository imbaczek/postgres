;;;; Bounded sequential reads and block visits over sealed event spools.

(in-package #:pg)

;; Capture checksums and counts for the sealed in-memory frames before replay.

(defun logical-spool-reader-memory (spool maximum)
  (let ((frames nil) (total 0) (remaining (logical-spool-events spool)))
    (dotimes (index (logical-spool-count spool))
      (unless (consp remaining) (error "invalid logical spool memory event count"))
      (let ((event (pop remaining)))
        (unless (and (typep event '(vector (unsigned-byte 8))) (<= 1 (length event) maximum))
          (error "invalid bounded logical spool event"))
        (incf total (length event))
        (push (vector event (wal-crc32 event)) frames)))
    (unless (and (null remaining) (= total (logical-spool-bytes spool)))
      (error "invalid logical spool memory contents"))
    frames))

;; Bound each allocation by both the frame limit and the remaining spool bytes.

(defun logical-spool-reader-file-frame (stream maximum remaining)
  (let ((size (logical-spool-read-u32 stream))
        (checksum (logical-spool-read-u32 stream)))
    (unless (<= 1 size (min maximum remaining))
      (error "logical spool frame exceeds its bounded reader"))
    (let ((frame (make-array size :element-type '(unsigned-byte 8))))
      (unless (= size (read-sequence frame stream)) (error "truncated logical spool event"))
      (unless (= checksum (wal-crc32 frame)) (error "logical spool checksum mismatch"))
      frame)))

;; NEXT belongs to this thread and callback only.  Reading through EOF checks
;; the final count and extent.  A failed read or incomplete callback poisons
;; the spool; cleanup revokes NEXT, including after partial consumption.

(defun call-with-logical-spool-reader (spool maximum function)
  (unless (and (typep maximum '(integer 1 4294967295)) (functionp function))
    (error "logical spool reader requires a bounded frame size and callback"))
  (call-with-logical-spool-visit
   spool
   (lambda ()
     (logical-spool-require-single-storage spool)
     (let ((active t) (busy nil) (failed nil) (complete nil)
                      (thread sb-thread:*current-thread*)
                      (owner (logical-spool-owner spool)) (stream (logical-spool-stream spool))
                      (head (logical-spool-events spool)) (count (logical-spool-count spool))
                      (bytes (logical-spool-bytes spool)) (frames nil)
                      (index 0) (total 0) (position 0))
       (labels ((check ()
                  (unless (and (not failed) (not (logical-spool-failed-p spool))
                               (logical-spool-sealed-p spool) (not (logical-spool-closed-p spool))
                               (eq owner (logical-spool-owner spool)) (eq stream (logical-spool-stream spool))
                               (eq head (logical-spool-events spool)) (= count (logical-spool-count spool))
                               (= bytes (logical-spool-bytes spool))
                               (or (null stream) (eql position (file-position stream))))
                    (error "logical spool reader lost its sealed source")))
                (next ()
                  (unless (and active (eq thread sb-thread:*current-thread*))
                    (error "logical spool reader ended or changed thread"))
                  (when busy
                    (setf failed t (logical-spool-failed-p spool) t)
                    (error "logical spool reader is already reading"))
                  (sb-sys:without-interrupts
                    (let ((done nil))
                      (setf busy t)
                      (unwind-protect
                           (multiple-value-prog1
                               (sb-sys:with-local-interrupts
                                 (check)
                                 (let ((frame
                                         (if (= index count)
                                             (progn
                                               (unless (and (= total bytes)
                                                            (if stream (null (read-byte stream nil nil)) (null frames)))
                                                 (error "invalid logical spool trailing contents"))
                                               nil)
                                             (if stream
                                                 (logical-spool-reader-file-frame stream maximum (- bytes total))
                                                 (let* ((row (pop frames)) (event (and row (svref row 0))))
                                                   (unless (and row (= (svref row 1) (wal-crc32 event)))
                                                     (error "logical spool memory checksum mismatch"))
                                                   (copy-seq event))))))
                                   (when frame (incf index) (incf total (length frame)))
                                   (when stream (setf position (file-position stream)))
                                   (check)
                                   frame))
                             (setf done t))
                        (setf busy nil)
                        (unless done (setf failed t (logical-spool-failed-p spool) t)))))))
         (sb-sys:without-interrupts
           (unwind-protect
                (multiple-value-prog1
                    (sb-sys:with-local-interrupts
                      (unless (and (typep count '(integer 0 *)) (typep bytes '(integer 0 *))
                                   (<= count bytes))
                        (error "invalid logical spool reader metadata"))
                      (when stream
                        (unless (file-position stream 0) (error "cannot seek logical spool")))
                      (check)
                      (unless stream (setf frames (logical-spool-reader-memory spool maximum)))
                      (multiple-value-prog1 (funcall function #'next) (check)))
                  (setf complete t))
             (setf active nil)
             (unless complete (setf (logical-spool-failed-p spool) t)))))))))

(defun logical-spool-events-in-order (spool)
  "Materialize verified events for callers that explicitly require a list."
  (let ((events '()))
    (logical-spool-map-events spool (lambda (event) (push event events)))
    (nreverse events)))

(defun %logical-spool-map-event-blocks (spool start-function block-function end-function
                                        &key (block-size 65536))
  "Validate events and visit bounded byte ranges without constructing an event vector.
BLOCK-FUNCTION must consume its byte range before returning; file buffers are reused."
  (when (or (logical-spool-failed-p spool) (not (logical-spool-sealed-p spool))
            (logical-spool-closed-p spool) (not (and (integerp block-size) (plusp block-size))))
    (error "logical spool is not readable"))
  (let ((complete nil) (stream (logical-spool-stream spool)))
    (unwind-protect
         (progn
           (if (null stream)
               (dolist (event (reverse (logical-spool-events spool)))
                 (funcall start-function (length event))
                 (loop for start from 0 below (length event) by block-size
                       for end = (min (length event) (+ start block-size))
                       do (funcall block-function event start end))
                 (funcall end-function))
               (let ((buffer (make-array block-size :element-type '(unsigned-byte 8)))
                     (total 0))
                 (unless (file-position stream 0) (error "cannot seek logical spool"))
                 (dotimes (index (logical-spool-count spool))
                   (let* ((length (logical-spool-read-u32 stream))
                          (expected (logical-spool-read-u32 stream))
                          (crc #xffffffff))
                     (unless (and (plusp length) (<= (+ total length) (logical-spool-bytes spool)))
                       (error "invalid logical spool event length"))
                     (funcall start-function length)
                     (loop for remaining = length then (- remaining n)
                           while (plusp remaining)
                           for n = (min remaining block-size)
                           do (unless (= (read-sequence buffer stream :end n) n)
                                (error "truncated logical spool event"))
                              (loop for i below n for byte = (aref buffer i)
                                    do (setf crc (logxor (ash crc -8)
                                                         (aref *wal-crc32-table*
                                                               (logand (logxor crc byte) #xff)))))
                              (funcall block-function buffer 0 n))
                     (unless (= (logxor crc #xffffffff) expected)
                       (error "logical spool checksum mismatch"))
                     (incf total length)
                     (funcall end-function)))
                 (unless (and (= total (logical-spool-bytes spool)) (null (read-byte stream nil nil)))
                   (error "invalid logical spool contents"))))
           (setf complete t))
      (unless complete (setf (logical-spool-failed-p spool) t))))
  (values))

(defun logical-spool-map-event-blocks (spool start-function block-function end-function
                                       &key (block-size 65536))
  (call-with-logical-spool-visit
   spool
   (lambda ()
     (logical-spool-require-single-storage spool)
     (%logical-spool-map-event-blocks spool start-function block-function end-function
                                      :block-size block-size))))
