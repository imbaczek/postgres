;;;; Replication status input, CopyBoth and XLogData frames.

(in-package #:pg)

(defvar *logical-copy-frame-writer* nil)

(define-condition logical-stream-disconnect (error) ())

(defconstant +logical-copy-chunk-size+ 65536)

(defun replication-push-u64 (payload value)
  (unless (and (integerp value) (<= 0 value #xFFFFFFFFFFFFFFFF))
    (error "replication protocol integer is out of range: ~a" value))
  (loop for shift downfrom 56 to 0 by 8
        do (payload-push-byte payload (logand (ash value (- shift)) #xFF)))
  payload)

(defun replication-push-i64 (payload value)
  (replication-push-u64 payload (logand value #xFFFFFFFFFFFFFFFF)))

(defun replication-read-u64 (bytes offset)
  (unless (<= (+ offset 8) (length bytes))
    (ereport-fatal "08P01" "truncated logical replication protocol value"))
  (loop with value = 0
        for position from offset below (+ offset 8)
        do (setf value (logior (ash value 8) (aref bytes position)))
        finally (return value)))

(defun replication-read-i64 (bytes offset)
  (let ((value (replication-read-u64 bytes offset)))
    (if (logbitp 63 value) (- value (ash 1 64)) value)))

(defun replication-standby-status (stream &optional allow-copy-done feedback-handler (read-frame #'read-message-frame))
  "Read a standby status or NIL at EOF. With ALLOW-COPY-DONE, return NIL and T
for an empty CopyDone and signal EOF for an empty Terminate. When supplied,
FEEDBACK-HANDLER receives the data and catalog horizons of each interleaved
feedback message after READ-FRAME returns. Reserved XIDs become NIL."
  (loop
    (multiple-value-bind (type length-bytes payload) (funcall read-frame stream)
      (declare (ignore length-bytes))
      (cond
        ((null type) (return nil))
        ((and allow-copy-done (= type (char-code #\c))
              (typep payload '(vector (unsigned-byte 8))) (zerop (length payload)))
         (return (values nil t)))
        ((and allow-copy-done (= type (char-code #\X))
              (typep payload '(vector (unsigned-byte 8))) (zerop (length payload)))
         (error 'end-of-file :stream stream))
        ((and (= type (char-code #\d)) (= (length payload) 34)
              (= (aref payload 0) (char-code #\r)))
         (return (list :write (replication-read-u64 payload 1)
                       :flush (replication-read-u64 payload 9)
                       :apply (replication-read-u64 payload 17)
                       :reply-time (replication-read-i64 payload 25))))
        ((and feedback-handler (= type (char-code #\d)) (= (length payload) 25)
              (= (aref payload 0) (char-code #\h)))
         (flet ((horizon (offset)
                  (let* ((words (replication-read-u64 payload offset))
                         (xid (ldb (byte 32 32) words))
                         (epoch (ldb (byte 32 0) words)))
                    (when (>= xid 3)
                      (logior (ash epoch 32) xid)))))
           (funcall feedback-handler (horizon 9) (horizon 17))))
        (t
         (ereport-fatal "08P01" "expected a standby status update in CopyBoth mode"))))))

(defun send-copy-both-response (stream)
  ;; CopyBothResponse: text format and zero result columns.
  (write-message stream #\W #(0 0 0)))

(defun send-replication-copy-data (stream payload)
  (if *logical-copy-frame-writer*
      (funcall *logical-copy-frame-writer* stream payload)
      (write-message stream #\d payload)))

(defun pgoutput-xlog-envelope (wal-start wal-end timestamp)
  (let ((data (make-payload)))
    (payload-push-byte data (char-code #\w))
    (replication-push-u64 data wal-start)
    (replication-push-u64 data wal-end)
    (replication-push-i64 data timestamp)
    data))

(defun send-logical-xlog-data (stream wal-start wal-end plugin-data)
  (let ((payload (make-payload)))
    (payload-push-byte payload (char-code #\w))
    (replication-push-u64 payload wal-start)
    (replication-push-u64 payload wal-end)
    (replication-push-i64 payload (postgres-current-timestamp))
    (payload-push payload plugin-data)
    (send-replication-copy-data stream payload)))

(defun send-logical-keepalive (stream wal-end)
  (let ((payload (make-payload)))
    (payload-push-byte payload (char-code #\k))
    (replication-push-u64 payload wal-end)
    (replication-push-i64 payload (postgres-current-timestamp))
    (payload-push-byte payload 1)
    (send-replication-copy-data stream payload)))
