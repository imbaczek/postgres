;;;; Record placement, segment rotation, append and durable flush positions.

(in-package #:pg)

(defun wal-record-start-after (cursor length)
  "Plan native rotation without changing insertion state."
  (unless (and (typep cursor '(unsigned-byte 64))
               (integerp length) (<= 1 length +wal-segment-size+))
    (error "invalid native WAL record position or length"))
  (multiple-value-bind (segment offset) (wal-segment-and-offset cursor)
    (if (> (+ offset length) +wal-segment-size+)
        (* (1+ segment) +wal-segment-size+) cursor)))

(defun wal-next-record-start (length)
  (wal-record-start-after *wal-end-lsn* length))

(defun wal-note-primary-archive-rotation (next-segment)
  (when (and (plusp *wal-end-lsn*) (startup-primary-wal-archive-enabled-p))
    (let ((previous (floor (1- *wal-end-lsn*) +wal-segment-size+)))
      (when (< previous next-segment)
        (handler-case (wal-record-primary-archive-rotation previous *wal-end-lsn*)
          (error (condition)
            (warn "could not record archive proof for WAL segment ~a: ~a" previous condition)))))))

(defun wal-open-output (segment)
  (unless (eql segment *wal-output-segment*)
    (when *wal-output-stream*
      ;; Rotation can happen in the middle of a commit batch. Make every
      ;; previous segment and its directory entry durable before opening a
      ;; later segment. The final segment is flushed once the batch's
      ;; commit/catalog record has been appended.
      (wal-sync-output-bytes *wal-output-stream* *wal-new-segments*)
      (wal-note-explicit-write)
      (setf *wal-new-segments* nil)
      (close *wal-output-stream*)
      (setf *wal-output-stream* nil))
    (wal-note-primary-archive-rotation segment)
    (let* ((path (wal-segment-path segment))
           (newp (not (probe-file path))))
      (setf *wal-output-stream*
            (open path :direction :output
                       :element-type '(unsigned-byte 8)
                       :if-exists :append :if-does-not-exist :create)
            *wal-output-segment* segment)
      (when newp (pushnew segment *wal-new-segments* :test #'eql))))
  *wal-output-stream*)

(defun wal-append-record (type xid payload &optional (payload-start 0) (payload-end (length payload))
                                             owned-prefix-p prefix)
  "OWNED-PREFIX-P grants the encoder the header-sized prefix of PAYLOAD until append returns.
Alternatively, PREFIX supplies the initial payload bytes before the borrowed slice."
  (declare (ftype function call-with-backend-io-wait))
  (pg.wal-publication:wal-check-publication-append)
  (wal-require-ordinary-record-type type)
  (wal-check-healthy)
  (handler-case
      (let* ((length (+ +wal-header-size+ (length prefix) (- payload-end payload-start)))
             (start (wal-next-record-start length))
             (segment (floor start +wal-segment-size+))
             (offset (mod start +wal-segment-size+))
             (split-p (or prefix
                          (and (not owned-prefix-p)
                               (= type +wal-record-pages+)
                               (>= length (* 8 +blcksz+)))))
             (record (cond (owned-prefix-p
                            (assert (and (null prefix) (= payload-start +wal-header-size+)))
                            (wal-seal-record payload type xid start length))
                           (split-p
                            (wal-encode-record-header type xid start length payload payload-start payload-end prefix))
                           (t (wal-encode-record type xid start payload payload-start payload-end))))
             (stream (wal-open-output segment)))
        (unless (= (or (file-position stream) offset) offset)
          (error "WAL segment ~a is not positioned at offset ~a" segment offset))
        (call-with-backend-io-wait
         :wal-write
         (lambda ()
           (write-sequence record stream :end (if split-p (length record) length))
           (when split-p
             (write-sequence payload stream :start payload-start :end payload-end))))
        (setf *wal-end-lsn* (+ start length))
        (charge-statement-resource statement-resource-usage-wal-records)
        (note-storage-event :wal-bytes length)
        (charge-statement-resource statement-resource-usage-wal-bytes length)
        (values *wal-end-lsn* (wal-u32 record 28)))
    (error (condition)
      (signal-wal-publication-failure condition))))

(declaim (ftype function notify-primary-wal-writer-async-under-lock))

(defun wal-writer-position-end-under-lock (position)
  "Return the current-epoch end LSN, or zero for an absent or stale position."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (if (and position
           (eq *wal-storage-incarnation* (wal-writer-position-incarnation position))
           (eql *wal-insert-timeline* (wal-writer-position-timeline position)))
      (progn
        (unless (<= (wal-writer-position-end position) *wal-end-lsn*)
          (wal-invalid-input "writer position is past inserted WAL"))
        (wal-writer-position-end position))
      0))

(defun wal-explicit-written-lsn ()
  "Return the explicit write frontier, at least as far as durable WAL."
  (max *wal-durable-lsn*
       (wal-writer-position-end-under-lock *wal-explicit-write-frontier*)))

(defun wal-current-written-lsn-under-lock ()
  "Observe WAL passed to the kernel, including writes from a full stream buffer."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((completed (wal-explicit-written-lsn)))
    (if *wal-output-stream*
        (let ((offset (sb-posix:lseek (sb-sys:fd-stream-fd *wal-output-stream*)
                                      0 sb-posix:seek-cur)))
          (if (plusp offset)
              (min *wal-end-lsn*
                   (max completed (+ (* *wal-output-segment* +wal-segment-size+) offset)))
              completed))
        completed)))

(defun wal-async-flush-lsn ()
  (wal-writer-position-end-under-lock *wal-async-flush-frontier*))

(defun wal-request-async-flush-under-lock (end)
  "Advance the current epoch's async flush request and check whether to wake the writer."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (unless (and (typep end '(unsigned-byte 64)) (<= end *wal-end-lsn*))
    (wal-invalid-input "async flush request is past inserted WAL"))
  (when (> end (wal-async-flush-lsn))
    (setf *wal-async-flush-frontier*
          (make-wal-writer-position *wal-storage-incarnation* *wal-insert-timeline* end))
    (notify-primary-wal-writer-async-under-lock end))
  (values))

(defun wal-note-explicit-write ()
  (setf *wal-explicit-write-frontier*
        (make-wal-writer-position
         *wal-storage-incarnation* *wal-insert-timeline* *wal-end-lsn*))
  (values))

(defun wal-write-core ()
  "Finish output through the current inserted end without claiming durability.
The whole stream is completed, which can exceed the selected background request."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (unless *wal-output-stream*
    (wal-invalid-input "background WAL write has no output stream"))
  (finish-output *wal-output-stream*)
  (wal-note-explicit-write))

(defun wal-flush-core ()
  "Sync WAL bytes and names, then durable control; caller supplies failure fences.
The sync covers the whole current inserted stream, possibly beyond the request."
  (wal-sync-output-bytes *wal-output-stream* *wal-new-segments*)
  (wal-note-explicit-write)
  (setf *wal-new-segments* '())
  (wal-test-pause :after-wal-bytes-flush)
  (wal-save-durable-lsn *wal-end-lsn*)
  (values))

(defun wal-flush ()
  (wal-check-healthy)
  (handler-case (wal-flush-core)
    (error (condition) (signal-wal-publication-failure condition))))

(defun wal-append-batch-start ()
  (let ((start (wal-next-record-start +wal-header-size+)))
    (wal-append-record +wal-record-batch-start+ 0
                       (make-array 0 :element-type '(unsigned-byte 8)))
    start))
