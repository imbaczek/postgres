;;;; Bounded sequential reads and block visits over sealed event spools.

(in-package #:pg)

;; Capture checksums and counts for the sealed in-memory frames before replay.

(defun logical-spool-reader-memory (spool maximum &key snapshot)
  "Check resident metadata before the first callback. A resumable reader also
needs per-event checksums to detect a changed frame between pulls."
  (declare (type (integer 1 4294967295) maximum))
  (let ((frames nil) (total 0) (remaining (logical-spool-events spool)))
    (declare (type (integer 0 *) total))
    (dotimes (index (logical-spool-count spool))
      (unless (consp remaining) (error "invalid logical spool memory event count"))
      (let ((event (pop remaining)))
        (unless (and (typep event '(vector (unsigned-byte 8))) (<= 1 (length event) maximum))
          (error "invalid bounded logical spool event"))
        (incf total (length event))
        (when snapshot (push (vector event (wal-crc32 event)) frames))))
    (unless (and (null remaining) (= total (logical-spool-bytes spool)))
      (error "invalid logical spool memory contents"))
    (if snapshot (nreverse frames) (logical-spool-events spool))))

;; Bound each allocation by both the frame limit and the remaining spool bytes.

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
                                                 (logical-spool-read-frame stream (min maximum (- bytes total)))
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
                      (unless stream (setf frames (logical-spool-reader-memory spool maximum :snapshot t)))
                      (multiple-value-prog1 (funcall function #'next) (check)))
                  (setf complete t))
             (setf active nil)
             (unless complete (setf (logical-spool-failed-p spool) t)))))))))

(defun logical-spool-events-in-order (spool)
  "Materialize verified events for callers that explicitly require a list."
  (let ((events '()))
    (logical-spool-map-events spool (lambda (event) (push event events)))
    (nreverse events)))

(defun logical-spool-read-payload (stream buffer size expected block-function)
  "Validate one file frame with bounded scratch. Block visits precede the
checksum decision, so only the end callback may publish the complete frame."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type (integer 1 4294967295) size)
           (type (unsigned-byte 32) expected))
  (let ((checksum 0))
    (declare (type (unsigned-byte 32) checksum))
    (loop for left = size then (- left n)
          while (plusp left)
          for n = (min left (length buffer))
          do (unless (= (read-sequence buffer stream :end n) n)
               (error "truncated logical spool event"))
             (setf checksum (wal-crc32 buffer 0 n (logxor checksum #xffffffff)))
             (when block-function (funcall block-function buffer 0 n)))
    (unless (= checksum expected) (error "logical spool checksum mismatch"))))

(defun logical-spool-map-file-frames (spool stream block-size begin block-function finish)
  "Visit sealed file frames, including a final check for trailing bytes.
FINISH receives the validated length and checksum at the end of the frame."
  (let ((buffer (make-array block-size :element-type '(unsigned-byte 8)))
        (total 0))
    (unless (file-position stream 0) (error "cannot seek logical spool"))
    (dotimes (index (logical-spool-count spool))
      (multiple-value-bind (size checksum)
          (logical-spool-read-header stream (- (logical-spool-bytes spool) total))
        (funcall begin size)
        (logical-spool-read-payload stream buffer size checksum block-function)
        (incf total size)
        (funcall finish size checksum)))
    (unless (and (= total (logical-spool-bytes spool)) (null (read-byte stream nil nil)))
      (error "invalid logical spool contents"))))

(defun call-with-logical-spool-frames (spool memory file)
  "Visit one sealed storage source. An incomplete visit invalidates the spool."
  (call-with-logical-spool-visit
   spool
   (lambda ()
     (logical-spool-require-single-storage spool)
     (when (or (logical-spool-failed-p spool) (not (logical-spool-sealed-p spool))
               (logical-spool-closed-p spool))
       (error "logical spool is not readable"))
     (with-spool-failure-guard (spool)
       (let ((stream (logical-spool-stream spool)))
         (if stream
             (funcall file stream)
             (funcall memory (logical-spool-reader-memory spool #xffffffff)))))))
  (values))

(defun logical-spool-map-event-blocks (spool start-function block-function end-function
                                       &key (block-size 65536))
  "Visit each event as borrowed blocks. END-FUNCTION follows validation.
A file block is overwritten on the next read."
  (unless (and (integerp block-size) (plusp block-size))
    (error "invalid logical spool block size"))
  (flet ((memory (events)
           (dolist (event events)
             (declare (type (vector (unsigned-byte 8)) event))
             (let ((size (length event)))
               (funcall start-function size)
               (loop for start from 0 below size by block-size
                     do (funcall block-function event start (min size (+ start block-size))))
               (funcall end-function))))
         (file (stream)
           (logical-spool-map-file-frames
            spool stream block-size start-function block-function
            (lambda (size checksum)
              (declare (ignore size checksum))
              (funcall end-function)))))
    (declare (dynamic-extent #'memory #'file))
    (call-with-logical-spool-frames spool #'memory #'file)))
