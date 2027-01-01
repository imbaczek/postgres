;;;; Client COPY stream framing, shared by text and binary codecs.

(in-package #:pg)

(defun copy-write-frame (stream type payload &key (flush t))
  "A partially transmitted COPY frame must close rather than interleave an error."
  (let ((complete nil))
    (unwind-protect
         (prog1 (write-message stream type payload :flush flush) (setf complete t))
      (unless complete (ignore-errors (close stream :abort t))))))

(defun send-copy-response (stream direction column-count &optional binary-p)
  (let ((payload (make-payload)) (format (if binary-p 1 0)))
    (payload-push-byte payload format)
    (payload-push-u16 payload column-count)
    (dotimes (index column-count) (payload-push-u16 payload format))
    (copy-write-frame stream direction payload)))

(defun send-copy-command-complete (stream count)
  (send-command-complete stream "COPY" count))

(defun read-copy-in-frame (stream)
  "Return the next payload, including an empty one, or NIL only at CopyDone."
  (loop
    (check-for-interrupts)
    (multiple-value-bind (type length payload) (read-message-frame stream)
      (unless type (ereport-fatal "08006" "connection ended during COPY"))
      (validate-frontend-frame type length payload)
      (case (code-char type)
        (#\d (return payload))
        (#\c
         (unless (zerop (length payload)) (malformed-protocol-message "CopyDone has a payload"))
         (return nil))
        (#\f
         (let ((end (position 0 payload)))
           (unless end (ereport "08P01" "invalid string in message"))
           (ereport "57014" "COPY from stdin failed: ~a"
                    (decode-extended-parameter-text payload 0 end))))
        (#\X (ereport-fatal "08006" "connection terminated during COPY"))
        ((#\H #\S) nil)
        (otherwise (malformed-protocol-message "unexpected frontend message during COPY"))))))
