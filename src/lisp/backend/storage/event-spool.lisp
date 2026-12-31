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
    (let ((header (make-array 8 :element-type '(unsigned-byte 8))))
      (declare (dynamic-extent header))
      (wal-set-u32 header 0 size)
      (wal-set-u32 header 4 checksum)
      (write-sequence header stream)))
  (values))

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

(defun logical-spool-playback-order (spool)
  "Writers push onto EVENTS. Sealing freezes the playback order once,
without reversing links that may still belong to a transaction savepoint."
  (let ((events (logical-spool-events spool)))
    (if (or (logical-spool-sealed-p spool) (null (cdr events))) events (reverse events))))

(defun logical-spool-checkpoint-order (spool events)
  "Savepoints always use write order. Convert on both capture and restore
when the spool is sealed, even if the savepoint predates sealing."
  (if (and (logical-spool-sealed-p spool) (cdr events)) (reverse events) events))

(defun logical-spool-ensure-file (spool)
  "Move buffered events to a transaction-owned file if needed."
  (enter-query-temp-owner (logical-spool-owner spool))
  (logical-spool-require-single-storage spool)
  (unless (logical-spool-stream spool)
    (logical-spool-open-file spool)
    (dolist (prior (logical-spool-playback-order spool))
      (logical-spool-write-event spool prior))
    (setf (logical-spool-events spool) nil))
  (values))

(defun logical-spool-check-writable (spool)
  (enter-query-temp-owner (logical-spool-owner spool))
  (when (or (logical-spool-sealed-p spool) (logical-spool-closed-p spool)
            (logical-spool-failed-p spool))
    (error "logical spool is not writable")))

(defmacro with-spool-failure-guard ((spool) &body body)
  "Reject further use after any partial write or interrupted visit.
Place argument checks before the guard when rejection leaves the spool usable.
An error handler alone would miss THROW and nonlocal returns from callbacks."
  (let ((owner (gensym "SPOOL")) (done (gensym "DONE")))
    `(let ((,owner ,spool) (,done nil))
       (unwind-protect
            (multiple-value-prog1 (progn ,@body) (setf ,done t))
         (unless ,done (setf (logical-spool-failed-p ,owner) t))))))

(defun logical-spool-append (spool event &key resident-prefix-bytes)
  "Take ownership of a fresh EVENT, spilling once the memory limit is reached.
After a successful append, the caller may reuse EVENT if SPOOL has a disk stream.
RESIDENT-PREFIX-BYTES gives transaction page spools their own memory limit.
Keep that prefix on overflow for ordered visits by LOGICAL-SPOOL-MAP-EVENTS.
Other readers and checkpoints require a wholly resident or wholly spilled spool."
  (logical-spool-check-writable spool)
  (unless (and (typep event '(vector (unsigned-byte 8))) (plusp (length event)))
    (error "invalid logical spool event"))
  (with-spool-failure-guard (spool)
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
       (incf (logical-spool-count spool)))))
  (values))

(defstruct logical-spool-checkpoint
  spool events spilled-p bytes count)

(defun capture-logical-spool-checkpoint (spool)
  (when spool
    (logical-spool-require-single-storage spool)
    (make-logical-spool-checkpoint :spool spool
                                   :events (logical-spool-checkpoint-order spool (logical-spool-events spool))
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
             (logical-spool-events spool) (logical-spool-checkpoint-order spool (logical-spool-checkpoint-events checkpoint))
             (logical-spool-failed-p spool) nil)
       spool))))

(defun logical-spool-seal (spool)
  "Flush completed events before a caller enters the WAL critical section."
  (enter-query-temp-owner (logical-spool-owner spool))
  (when (or (logical-spool-closed-p spool) (logical-spool-failed-p spool))
    (error "logical spool cannot be sealed"))
  (unless (logical-spool-sealed-p spool)
    (with-spool-failure-guard (spool)
      (when (logical-spool-stream spool)
        (finish-output (logical-spool-stream spool)))
      (setf (logical-spool-events spool) (logical-spool-playback-order spool)
            (logical-spool-sealed-p spool) t)))
  (values))

(defun logical-spool-read-header (stream maximum)
  "Check a complete frame header before allocating or exposing its payload."
  (let ((header (make-array 8 :element-type '(unsigned-byte 8))))
    (declare (dynamic-extent header))
    (unless (= 8 (read-sequence header stream)) (error "truncated logical spool header"))
    (let ((size (wal-u32 header 0)))
      (unless (<= 1 size maximum) (error "invalid logical spool event length"))
      (values size (wal-u32 header 4)))))

(defun logical-spool-read-frame (stream maximum &optional reusable)
  "Verify one bounded frame. Reuse an exact-sized vector only for a caller
that borrows the payload until its next read."
  (multiple-value-bind (size checksum) (logical-spool-read-header stream maximum)
    (let ((frame (if (and reusable (= size (length reusable)))
                     reusable
                     (make-array size :element-type '(unsigned-byte 8)))))
      (unless (= size (read-sequence frame stream)) (error "truncated logical spool event"))
      (unless (= checksum (wal-crc32 frame)) (error "logical spool checksum mismatch"))
      frame)))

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

(defun logical-spool-check-readable (spool)
  "Reject premature visits before seeking or installing a failure guard."
  (when (logical-spool-failed-p spool) (error "logical spool has failed"))
  (unless (and (logical-spool-sealed-p spool) (not (logical-spool-closed-p spool)))
    (error "logical spool is not readable")))

(defun %logical-spool-map-events (spool function reuse-buffer-p)
  "Read and validate each event, retaining only one spilled event at a time."
  (let ((stream (logical-spool-stream spool))
        (checksums (logical-spool-prefix-checksums spool))
        (total 0) (remaining (logical-spool-count spool)) (buffer nil))
    ;; Only a transaction page spool can have both a resident prefix and a file.
    (dolist (event (logical-spool-events spool))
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
        (let ((event (logical-spool-read-frame stream (- (logical-spool-bytes spool) total) buffer)))
          (when reuse-buffer-p (setf buffer event))
          (incf total (length event))
          (funcall function event)))
      (when (read-byte stream nil nil) (error "invalid logical spool contents")))
    (unless (and (or stream (zerop remaining)) (= total (logical-spool-bytes spool)))
      (error "invalid logical spool contents")))
  (values))

(defun logical-spool-map-events (spool function &key reuse-buffer-p)
  "Visit verified events in order, rejecting further use after an incomplete visit.
With REUSE-BUFFER-P, FUNCTION must consume event bytes before returning."
  (call-with-logical-spool-visit
   spool
   (lambda ()
     (logical-spool-check-readable spool)
     (with-spool-failure-guard (spool)
       (%logical-spool-map-events spool function reuse-buffer-p))))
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
