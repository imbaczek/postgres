;;;; Read sender feedback and coordinate shutdown during native logical COPY.

(in-package #:pg)

(defun logical-stream-poll (state)
  "Observe stopping and check slot ownership while logical output is in flight."
  (wal-sender-shutdown-observe)
  (with-live-operation
    (standard-stream-check state :check-timeout nil)))

(defun logical-stream-read-status (stream state)
  "Read feedback with shutdown polling, retaining an incomplete input frame."
  (unless state
    (return-from logical-stream-read-status (replication-standby-status stream)))
  (let ((status nil))
    (loop
      (logical-stream-poll state)
      (when (with-live-operation
              (standard-read-feedback-frame
               state :allow-copy-done nil
               :accept-feedback
               (lambda (reader payload)
                 (declare (ignore reader))
                 (unless (= (aref payload 0) (char-code #\r))
                   (ereport-fatal "08P01" "expected a standby status update in CopyBoth mode"))
                 (setf status
                       (list :write (replication-read-u64 payload 1)
                             :flush (replication-read-u64 payload 9)
                             :apply (replication-read-u64 payload 17)
                             :reply-time (replication-read-i64 payload 25))))))
        (return status))
      (when (eq :disconnect (standard-stream-stop-reason state))
        (return nil))
      (sb-sys:wait-until-fd-usable
       (sb-bsd-sockets:socket-file-descriptor (standard-stream-socket state))
       :input 0.05 nil))))

(defun call-with-logical-stream-io (stream slot function)
  "Use interruptible framed socket output for the lifetime of a logical stream."
  (unless (and *backend* (backend-socket *backend*))
    (return-from call-with-logical-stream-io (funcall function nil)))
  (let* ((state (make-standard-stream
                 :stream stream :socket (backend-socket *backend*)
                 :slot-name (wal-replication-slot-name slot) :slot-object slot))
         (*logical-copy-frame-writer*
           (lambda (output payload &key payload-size producer)
             (unless (eq stream output)
               (error "logical stream writer received another connection"))
             (handler-case
                 (unless (if producer
                             (standard-write-streamed-frame
                              state #\d payload-size producer :poll #'logical-stream-poll)
                             (standard-write-frame state #\d payload :poll #'logical-stream-poll))
                   (error 'logical-stream-disconnect))
               (sb-bsd-sockets:socket-error () (error 'logical-stream-disconnect))
               (stream-error () (error 'logical-stream-disconnect))))))
    (finish-output stream)
    (funcall function state)))

(defun logical-stream-acknowledge-shutdown (state scanned)
  "Record shutdown as the stop reason once the logical drain is acknowledged."
  (when (and state
             (wal-sender-acknowledge-logical-shutdown
              (standard-stream-slot-object state) scanned
              :partial (standard-stream-raw-partial-p state)))
    (setf (standard-stream-stop-reason state) :shutdown)
    t))
