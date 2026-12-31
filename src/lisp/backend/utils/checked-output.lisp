;;;; Byte limits and streaming checksums for repeatable message encoders.

(in-package #:pg)

(defun make-checked-output-sink (limit &optional stream (overflow-message "encoded message exceeds its size limit"))
  "Return a sink and a metrics closure for bounded counting, CRC and optional output."
  (let ((size 0) (crc #xffffffff))
    (values
     (lambda (part)
       (let ((length (if (integerp part) 1 (length part))))
         (when (> (+ size length) limit)
           (ereport "54000" "~a" overflow-message))
         (incf size length)
         (flet ((step-byte (byte)
                  (setf crc (logxor (ash crc -8)
                                    (aref *wal-crc32-table* (logand (logxor crc byte) #xff))))))
           (if (integerp part)
               (progn (step-byte part) (when stream (write-byte part stream)))
               (progn (if (and (>= length 1024)
                               (typep part '(simple-array (unsigned-byte 8) (*))))
                          ;; WAL returns the final XOR. Keep the raw state
                          ;; for the next part of this stream.
                          (setf crc (logxor (wal-crc32 part 0 length crc) #xffffffff))
                          (loop for byte across part do (step-byte byte)))
                      (when stream (write-sequence part stream)))))))
     (lambda () (values size (logxor crc #xffffffff))))))

(defmacro with-checked-output ((emit sink limit) &body body)
  "Bind a local emitter that checks the byte limit before forwarding to SINK.
A NIL sink performs the same preflight. Return byte count and checksum."
  (let ((output (gensym "SINK-")) (accept (gensym "ACCEPT-")) (metrics (gensym "METRICS-")))
    `(let ((,output ,sink))
       (multiple-value-bind (,accept ,metrics) (make-checked-output-sink ,limit)
         (flet ((,emit (bytes)
                  (funcall ,accept bytes)
                  (when ,output (funcall ,output bytes))))
           ,@body)
         (funcall ,metrics)))))

(defun write-checked-utf8 (writer sink limit &optional (class 'utf8-output-stream))
  "Preflight or deliver a repeatable text writer through the same bounded sink."
  (let (size)
    (multiple-value-bind (count checksum)
        (with-checked-output (emit sink limit)
          (setf size (with-utf8-output (out #'emit :class class) (funcall writer out))))
      (unless (= count size) (error "UTF-8 byte count disagrees with output sink"))
      (values count checksum))))
