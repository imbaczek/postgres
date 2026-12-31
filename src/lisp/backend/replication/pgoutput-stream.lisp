;;;; Preflight and stream bounded pgoutput row frames.

(in-package #:pg)

(defun call-with-pgoutput-buffered-sink (expected receiver producer)
  "Deliver exactly EXPECTED bytes from PRODUCER in bounded, borrowed chunks.
RECEIVER consumes the indicated prefix before returning. A short final buffer
is handed over only after the producer has finished and the count matches."
  (unless (and (integerp expected) (<= 0 expected #x7fffffff))
    (error "invalid pgoutput output length"))
  (let ((buffer (make-array (min expected +logical-copy-chunk-size+)
                            :element-type '(unsigned-byte 8)))
        (used 0) (total 0))
    (declare (type fixnum used total))
    (labels ((flush-buffer ()
               (when (plusp used)
                 (funcall receiver buffer used)
                 (setf used 0)))
             (emit (part)
               (let ((length (if (integerp part) 1 (length part))))
                 (when (> (+ total length) expected)
                   (error "pgoutput row exceeded its measured size"))
                 (incf total length)
                 (when (and (plusp length) (= used +logical-copy-chunk-size+)) (flush-buffer))
                 (if (integerp part)
                     (progn
                       (setf (aref buffer used) part)
                       (incf used))
                     (loop with offset = 0
                           for take = (min (- length offset) (- (length buffer) used))
                           while (< offset length)
                           do (replace buffer part :start1 used :start2 offset :end2 (+ offset take))
                              (incf used take)
                              (incf offset take)
                              (when (= used +logical-copy-chunk-size+) (flush-buffer)))))))
      (declare (dynamic-extent #'emit))
      (funcall producer #'emit)
      (unless (= total expected) (error "pgoutput row differed from its measured size"))
      (flush-buffer)))
  (values))

(defun send-logical-row-xlog-data (stream wal-start wal-end change)
  "Send a single CopyData frame with a bounded row encoder."
  (let* ((size (pgoutput-row-change-size change))
         (envelope (pgoutput-xlog-envelope wal-start wal-end (postgres-current-timestamp)))
         (started nil) (complete nil))
    (when *logical-copy-frame-writer*
      (funcall *logical-copy-frame-writer* stream nil
               :payload-size (+ (length envelope) size)
               :producer (lambda (sink)
                           (funcall sink envelope)
                           (pgoutput-emit-row-change change sink)))
      (return-from send-logical-row-xlog-data (values)))
    (unwind-protect
         (progn
           (setf started t)
           (write-byte (char-code #\d) stream)
           (write-sequence (u32-to-bytes (+ 4 (length envelope) size)) stream)
           (write-sequence envelope stream)
           (call-with-pgoutput-buffered-sink
            size (lambda (buffer length) (write-sequence buffer stream :end length))
            (lambda (sink) (pgoutput-emit-row-change change sink)))
           (force-output stream)
           (setf complete t))
      (when (and started (not complete))
        (ignore-errors (close stream :abort t)))))
  (values))
