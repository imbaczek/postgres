;;;; Write nonblocking COPY frames while polling sender feedback.

(in-package #:pg)

(defun standard-send-socket-chunk (socket bytes size)
  (sb-bsd-sockets:socket-send socket bytes size :dontwait t :nosignal t))

(defun standard-write-octets (state part length poll finish-p)
  "Send LENGTH live bytes, polling before each chunk and on every blocked write.
SOCKET-SEND takes a count and no offset. Borrow a prefix directly and reuse
one bounded scratch vector when a displacement or a short write leaves a suffix."
  (declare (type standard-stream state) (type (vector (unsigned-byte 8)) part)
           (type fixnum length))
  (let ((socket (standard-stream-socket state))
        (scratch nil))
    (flet ((poll-replies ()
             (funcall poll state)
             (when (and (standard-stream-stop-reason state)
                        (not (standard-stream-raw-partial-p state)) (not finish-p))
               (return-from standard-write-octets nil))))
      (sb-kernel:with-array-data ((bytes part) (start 0) (end length))
        (declare (type (simple-array (unsigned-byte 8) (*)) bytes))
        (loop with offset = start
              while (< offset end)
              do (poll-replies)
                 (let ((size (min +logical-copy-chunk-size+ (- end offset))))
                   (unless (zerop offset)
                     (unless scratch
                       (setf scratch (make-array size :element-type '(unsigned-byte 8))))
                     (replace scratch bytes :start2 offset :end2 (+ offset size)))
                   (loop
                     (sb-sys:without-interrupts
                       (let ((count (standard-send-socket-chunk socket (or scratch bytes) size)))
                         (when (and count (plusp count))
                           (setf (standard-stream-raw-partial-p state) t)
                           (incf offset count)
                           (return))))
                     (poll-replies)
                     (sb-sys:wait-until-fd-usable
                      (sb-bsd-sockets:socket-file-descriptor socket) :output 0.01 nil)))))))
  t)

(defun call-with-standard-frame-writer (state type size poll finish-p writer)
  "Send the header, then let WRITER synchronously submit borrowed byte spans.
A stop before the first byte suppresses an ordinary frame. After a successful
send we must either finish that frame or close the stream without appending
any more protocol messages."
  (unless (and (integerp size) (<= 0 size (- #x7fffffff 4)))
    (error "invalid streamed frame length"))
  (let ((header (make-array 5 :element-type '(unsigned-byte 8))))
    (setf (aref header 0) (char-code type))
    (store-wire-u32 header 1 (+ 4 size))
    (flet ((send-part (part length)
             (unless (standard-write-octets state part length poll finish-p)
               (return-from call-with-standard-frame-writer nil))))
      (declare (dynamic-extent #'send-part))
      (unwind-protect
           (progn
             (send-part header (length header))
             (funcall writer #'send-part)
             (setf (standard-stream-raw-partial-p state) nil
                   (standard-stream-last-send-time state) (get-internal-real-time))
             t)
        (when (standard-stream-raw-partial-p state)
          (ignore-errors (close (standard-stream-stream state) :abort t)))))))

(defun standard-write-frame (state type payload &key finish-copy shutdown-completion (poll #'standard-poll-feedback))
  "Write one bounded frame while consuming replies; never interleave frame bytes."
  (when shutdown-completion
    (unless (and (char= type #\C) (equalp payload #(67 79 80 89 32 48 0))
                 (eq :shutdown (standard-stream-stop-reason state)))
      (error "invalid logical shutdown completion frame")))
  (let ((size (length payload)))
    (flet ((submit (send)
             (when (plusp size)
               (funcall send payload size))))
      (declare (dynamic-extent #'submit))
      (call-with-standard-frame-writer
       state type size (if shutdown-completion #'standard-poll-shutdown-completion poll)
       (or finish-copy shutdown-completion) #'submit))))

(defun standard-finish-shutdown (state)
  "Send one COPY 0 completion after acknowledged shutdown and slot release.
Continue checking completion while writing, then close the connection."
  (let ((payload (make-payload)))
    (payload-push-cstring payload "COPY 0")
    (unwind-protect
         (standard-write-frame state #\C payload :shutdown-completion t)
      (ignore-errors (close (standard-stream-stream state) :abort t)))))

(defun standard-xlog-data (state payload &optional (end 0))
  (let ((data (make-payload)))
    (payload-push-byte data (char-code #\w))
    (replication-push-u64 data end)
    (replication-push-u64 data end)
    (replication-push-i64 data (postgres-current-timestamp))
    (payload-push data payload)
    (when (standard-write-frame state #\d data)
      (when (plusp end) (wal-sender-note-sent *wal-sender* end))
      t)))

(defun standard-write-streamed-frame (state type payload-size producer &key (poll #'standard-poll-feedback))
  "Frame a bounded row producer with the same feedback rules as an ordinary COPY message."
  (flet ((submit (send)
           (call-with-pgoutput-buffered-sink payload-size send producer)))
    (declare (dynamic-extent #'submit))
    (call-with-standard-frame-writer state type payload-size poll nil #'submit)))

(defun standard-xlog-row (state change &optional (end 0))
  "Send one pgoutput row as one XLogData frame, without a row-sized buffer."
  (let* ((size (pgoutput-row-change-size change))
         (envelope (pgoutput-xlog-envelope end end (postgres-current-timestamp))))
    (standard-write-streamed-frame
     state #\d (+ (length envelope) size)
     (lambda (sink)
       (funcall sink envelope)
       (pgoutput-emit-row-change change sink)))))

(defun standard-keepalive (state request-reply)
  (let ((payload (make-payload)))
    (payload-push-byte payload (char-code #\k))
    (replication-push-u64 payload (standard-stream-safe-frontier state))
    (replication-push-i64 payload (postgres-current-timestamp))
    (payload-push-byte payload (if request-reply 1 0))
    (when (standard-write-frame state #\d payload)
      (wal-sender-note-sent *wal-sender* (standard-stream-safe-frontier state))
      t)))

(defun standard-maybe-keepalive (state)
  (when (and (not (standard-stream-stop-reason state))
             (or (standard-stream-reply-p state)
                 (>= (- (get-internal-real-time)
                        (standard-stream-last-send-time state))
                     internal-time-units-per-second)))
    (let ((requested (not (standard-stream-reply-p state))))
      (setf (standard-stream-reply-p state) nil)
      (standard-keepalive state requested))))
