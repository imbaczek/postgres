;;;; Owned, spillable sequences of checksummed frames for WAL and logical replication.

(in-package #:pg)

(defparameter *logical-capture-memory-bytes* (* 4 1024 1024))

(defstruct (logical-spool (:constructor %make-logical-spool))
  owner (events '()) prefix-checksums (bytes 0) (count 0) path stream sealed-p closed-p failed-p
  (visit-lock (sb-thread:make-mutex :name "logical spool visitor")) visiting-p)

(defun logical-spool-resource-size (spool)
  "Return the retained event bytes and record count for pressure accounting."
  (values (logical-spool-bytes spool) (logical-spool-count spool)))

(defun make-logical-spool ()
  "Create a private owner whose lifetime is the transaction, not a query scope.
A caller that transfers cleanup to a domain must adopt it before first use."
  (%make-logical-spool :owner (make-private-query-temp-scope-owner *query-temp-file-limit-bytes*)))

(defun call-with-logical-spool-owner (spool function)
  "Use the spool's private quota even when another backend takes responsibility."
  (let ((owner (logical-spool-owner spool)))
    (enter-query-temp-owner owner)
    (call-with-entered-query-temp-owner owner function)))

(defun logical-spool-write-header (spool size checksum)
  "Charge the complete frame before writing its length and checksum.
The charge remains with the file until cleanup confirms deletion, including
when a later write fails."
  (unless (<= 1 size #xffffffff) (error "invalid logical spool event length"))
  (let ((path (logical-spool-path spool)) (stream (logical-spool-stream spool)))
    (query-temp-check-space path (+ 8 size))
    (query-temp-account-space path (+ 8 size))
    (dolist (word (list size checksum))
      (dotimes (shift 4)
        (write-byte (logand (ash word (* -8 shift)) #xff) stream)))))

(defun logical-spool-write-event (spool event)
  "Write one length- and CRC-framed event, reserving quota before file I/O."
  (logical-spool-write-header spool (length event) (wal-crc32 event))
  (write-sequence event (logical-spool-stream spool)))

(defun logical-spool-require-single-storage (spool)
  "Check before exposing a file frame or recording a file position.
Transaction page spools alone can retain a prefix before the first file frame."
  (when (and (logical-spool-stream spool) (logical-spool-events spool))
    (error "transaction page spool requires ordered event visits")))

(defun logical-spool-open-file (spool)
  "Open an empty spill file under the current owner without moving resident events."
  (assert (null (logical-spool-stream spool)))
  (sb-sys:without-interrupts
    (multiple-value-bind (path stream) (open-query-temp-io)
      (setf (logical-spool-path spool) path
            (logical-spool-stream spool) stream))))

(defun logical-spool-ensure-file (spool)
  "Move buffered events to a transaction-owned file if needed."
  (enter-query-temp-owner (logical-spool-owner spool))
  (logical-spool-require-single-storage spool)
  (unless (logical-spool-stream spool)
    (logical-spool-open-file spool)
    (dolist (prior (reverse (logical-spool-events spool)))
      (logical-spool-write-event spool prior))
    (setf (logical-spool-events spool) nil))
  (values))

(defun logical-spool-append (spool event &key resident-prefix-bytes)
  "Take ownership of a fresh EVENT, spilling once the memory limit is reached.
After a successful append, the caller may reuse EVENT if SPOOL has a disk stream.
RESIDENT-PREFIX-BYTES gives transaction page spools their own memory limit.
Keep that prefix on overflow for ordered visits by LOGICAL-SPOOL-MAP-EVENTS.
Other readers and checkpoints require a wholly resident or wholly spilled spool."
  (enter-query-temp-owner (logical-spool-owner spool))
  (when (or (logical-spool-sealed-p spool) (logical-spool-closed-p spool)
            (logical-spool-failed-p spool))
    (error "logical spool is not writable"))
  (unless (and (typep event '(vector (unsigned-byte 8))) (plusp (length event)))
    (error "invalid logical spool event"))
  (let ((complete nil))
    (unwind-protect
         (progn
           (call-with-logical-spool-owner
            spool
            (lambda ()
              (when (and (null (logical-spool-stream spool))
                         (> (+ (logical-spool-bytes spool) (length event))
                            (or resident-prefix-bytes *logical-capture-memory-bytes*)))
                (if resident-prefix-bytes
                    (progn
                      ;; Snapshot the frame checksums at the same instant a
                      ;; full spill would have written them to the file.
                      (setf (logical-spool-prefix-checksums spool)
                            (nreverse (mapcar #'wal-crc32 (logical-spool-events spool))))
                      (logical-spool-open-file spool))
                    (logical-spool-ensure-file spool)))
              (if (logical-spool-stream spool)
                  (logical-spool-write-event spool event)
                  (push event (logical-spool-events spool)))
              (incf (logical-spool-bytes spool) (length event))
              (incf (logical-spool-count spool))))
           (setf complete t))
      (unless complete (setf (logical-spool-failed-p spool) t))))
  (values))

(defstruct logical-spool-checkpoint
  spool events spilled-p bytes count)

(defun capture-logical-spool-checkpoint (spool)
  (when spool
    (logical-spool-require-single-storage spool)
    (make-logical-spool-checkpoint :spool spool :events (logical-spool-events spool)
                                   :spilled-p (not (null (logical-spool-stream spool)))
                                   :bytes (logical-spool-bytes spool) :count (logical-spool-count spool))))

(defun rewind-spilled-logical-spool (spool checkpoint)
  "Keep the completed length/CRC frames in the checkpoint and release discarded quota."
  (logical-spool-require-single-storage spool)
  (call-with-logical-spool-owner
   spool
   (lambda ()
     (let* ((stream (logical-spool-stream spool))
            (path (logical-spool-path spool))
            (offset (+ (logical-spool-checkpoint-bytes checkpoint)
                       (* 8 (logical-spool-checkpoint-count checkpoint)))))
       (finish-output stream)
       (sb-posix:ftruncate (sb-sys:fd-stream-fd stream) offset)
       (unless (file-position stream offset)
         (error "cannot reposition the logical spool at its savepoint"))
       (when *query-temp-quota*
         (let* ((files (query-temp-quota-file-sizes *query-temp-quota*))
                (charged (gethash path files 0)))
           (decf (query-temp-quota-used-bytes *query-temp-quota*) (- charged offset))
           (setf (gethash path files) offset)))))))

(defun restore-logical-spool-checkpoint (spool checkpoint)
  "Rewind a transaction spool, which may have spilled after the checkpoint."
  (cond
    ((null checkpoint)
     (when spool (close-logical-spool spool))
     nil)
    (t
     (let ((bytes (logical-spool-checkpoint-bytes checkpoint))
           (count (logical-spool-checkpoint-count checkpoint)))
       (cond
         ((logical-spool-checkpoint-spilled-p checkpoint)
          (unless (eq spool (logical-spool-checkpoint-spool checkpoint))
            (error "logical spool savepoint lost its file owner"))
          (rewind-spilled-logical-spool spool checkpoint))
         ((or (null spool) (logical-spool-stream spool))
          (when spool (close-logical-spool spool))
          (setf spool (make-logical-spool))))
       (setf (logical-spool-bytes spool) bytes
             (logical-spool-count spool) count
             (logical-spool-events spool) (logical-spool-checkpoint-events checkpoint)
             (logical-spool-failed-p spool) nil)
       spool))))

(defun logical-spool-seal (spool)
  "Flush completed events before a caller enters the WAL critical section."
  (enter-query-temp-owner (logical-spool-owner spool))
  (when (or (logical-spool-closed-p spool) (logical-spool-failed-p spool))
    (error "logical spool cannot be sealed"))
  (unless (logical-spool-sealed-p spool)
    (let ((complete nil))
      (unwind-protect
           (progn
             (when (logical-spool-stream spool)
               (finish-output (logical-spool-stream spool)))
             (setf (logical-spool-sealed-p spool) t
                   complete t))
        (unless complete (setf (logical-spool-failed-p spool) t)))))
  (values))

(defun logical-spool-read-u32 (stream)
  (loop for shift below 4
        for byte = (read-byte stream nil nil)
        do (unless byte (error "truncated logical spool header"))
        sum (ash byte (* 8 shift))))

(defun call-with-logical-spool-visit (spool function)
  "Prevent another visitor from changing this spool's shared stream position."
  (enter-query-temp-owner (logical-spool-owner spool))
  (sb-sys:without-interrupts
    (sb-thread:with-mutex ((logical-spool-visit-lock spool))
      (when (logical-spool-visiting-p spool) (error "logical spool is already being visited"))
      (setf (logical-spool-visiting-p spool) t))
    (unwind-protect (sb-sys:with-local-interrupts (funcall function))
      (sb-thread:with-mutex ((logical-spool-visit-lock spool))
        (setf (logical-spool-visiting-p spool) nil)))))

(defun %logical-spool-map-events (spool function reuse-buffer-p)
  "Read and validate each event, retaining only one spilled event at a time."
  (unless (and (logical-spool-sealed-p spool) (not (logical-spool-closed-p spool)))
    (error "logical spool is not readable"))
  (let ((stream (logical-spool-stream spool))
        (checksums (logical-spool-prefix-checksums spool))
        (total 0) (remaining (logical-spool-count spool)) (buffer nil))
    ;; Only a transaction page spool can have both a resident prefix and a file.
    (dolist (event (reverse (logical-spool-events spool)))
      (incf total (length event))
      (unless (and (plusp remaining) (<= total (logical-spool-bytes spool)))
        (error "invalid resident spool contents"))
      (when (and stream (not (eql (pop checksums) (wal-crc32 event))))
        (error "logical spool checksum mismatch"))
      (decf remaining)
      (funcall function event))
    (when checksums (error "invalid resident spool contents"))
    (when stream
      (unless (file-position stream 0) (error "cannot seek logical spool"))
      (dotimes (index remaining)
        (let ((length (logical-spool-read-u32 stream))
              (checksum (logical-spool-read-u32 stream)))
          (unless (and (plusp length) (<= (+ total length) (logical-spool-bytes spool)))
            (error "invalid logical spool event length"))
          (let ((event (if (and buffer (= (length buffer) length))
                           buffer
                           (make-array length :element-type '(unsigned-byte 8)))))
            (when reuse-buffer-p (setf buffer event))
            (unless (= (read-sequence event stream) length)
              (error "truncated logical spool event"))
            (unless (= (wal-crc32 event) checksum)
              (error "logical spool checksum mismatch"))
            (incf total length)
            (funcall function event))))
      (when (read-byte stream nil nil) (error "invalid logical spool contents")))
    (unless (and (or stream (zerop remaining)) (= total (logical-spool-bytes spool)))
      (error "invalid logical spool contents")))
  (values))

(defun logical-spool-map-events (spool function &key reuse-buffer-p)
  "Visit verified events in order, permanently rejecting this spool after an error.
With REUSE-BUFFER-P, FUNCTION must consume event bytes before returning."
  (call-with-logical-spool-visit
   spool
   (lambda ()
     (when (logical-spool-failed-p spool) (error "logical spool has failed"))
     (let ((complete nil))
       (unwind-protect
            (progn (%logical-spool-map-events spool function reuse-buffer-p) (setf complete t))
         (unless complete (setf (logical-spool-failed-p spool) t))))))
  (values))

(defun close-logical-spool (spool)
  "Transfer cleanup ownership before forgetting any transaction resources."
  (call-with-logical-spool-visit
   spool
   (lambda ()
     (sb-sys:without-interrupts
       (unless (logical-spool-closed-p spool)
         (call-with-logical-spool-owner spool (lambda () (finish-query-temp-scope)))
         (setf (logical-spool-closed-p spool) t
               (logical-spool-events spool) nil
               (logical-spool-prefix-checksums spool) nil
               (logical-spool-stream spool) nil)))))
  (values))
