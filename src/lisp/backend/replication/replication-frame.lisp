;;;; Replication status input, CopyBoth and XLogData frames.

(in-package #:pg)

(defvar *logical-copy-frame-writer* nil)

(define-condition logical-stream-disconnect (error) ())

(defconstant +logical-copy-chunk-size+ 65536)

(declaim (inline checked-replication-u64))

(defun checked-replication-u64 (value)
  (unless (typep value '(unsigned-byte 64))
    (error "replication protocol integer is out of range: ~a" value))
  value)

(defun replication-push-u64 (payload value)
  (payload-push-u64 payload (checked-replication-u64 value)))

(defun replication-push-i64 (payload value)
  (replication-push-u64 payload (logand value #xFFFFFFFFFFFFFFFF)))

(defun replication-read-u64 (bytes offset)
  (unless (<= (+ offset 8) (length bytes))
    (ereport-fatal "08P01" "truncated logical replication protocol value"))
  (bytes-to-u64 bytes offset))

(defun replication-read-i64 (bytes offset)
  (signed-word-value (replication-read-u64 bytes offset) 64))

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

(defun replication-xlog-data (wal-start wal-end timestamp &optional payload)
  "Encode one XLogData message or just its 25-byte prefix for a streamed row."
  (let ((data (make-array (+ 25 (length payload)) :element-type '(unsigned-byte 8))))
    (setf (aref data 0) (char-code #\w))
    (store-wire-u64 data 1 (checked-replication-u64 wal-start))
    (store-wire-u64 data 9 (checked-replication-u64 wal-end))
    (store-wire-u64 data 17 (ldb (byte 64 0) timestamp))
    (when payload (replace data payload :start1 25))
    data))

(defun replication-keepalive (wal-end timestamp request-reply)
  "Build the same primary keepalive for both physical and logical senders."
  (let ((data (make-array 18 :element-type '(unsigned-byte 8))))
    (setf (aref data 0) (char-code #\k))
    (store-wire-u64 data 1 (checked-replication-u64 wal-end))
    (store-wire-u64 data 9 (ldb (byte 64 0) timestamp))
    (setf (aref data 17) (if request-reply 1 0))
    data))

(defun send-replication-xlog-data (stream wal-start wal-end data)
  (send-replication-copy-data
   stream (replication-xlog-data wal-start wal-end (postgres-current-timestamp) data)))

(defun send-replication-keepalive (stream wal-end)
  (send-replication-copy-data
   stream (replication-keepalive wal-end (postgres-current-timestamp) t)))
