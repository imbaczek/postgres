;;;; Transaction-owned storage for encoded logical events.
(in-package #:pg)

(defparameter *logical-capture-memory-bytes* (* 4 1024 1024))

(defvar *logical-spool-test-after-measure* nil)

(defvar *logical-spool-test-after-wal-record* nil)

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
  "Rebind the temporary-file machinery to SPOOL's persistent cleanup owner."
  (enter-query-temp-owner (logical-spool-owner spool))
  (let* ((owner (logical-spool-owner spool))
         (*query-temp-cleanup-owner* owner)
         (*query-temp-file-scope-active-p* t)
         (*query-temp-quota* (query-temp-cleanup-owner-quota owner))
         (*query-temp-directory* (query-temp-cleanup-owner-temporary-directory owner))
         (*query-temp-scope-directory* (query-temp-cleanup-owner-directory owner))
         (*query-temp-files* nil))
    (unwind-protect (funcall function)
      (setf (query-temp-cleanup-owner-directory owner) *query-temp-scope-directory*))))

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

(defun logical-encoding-sink (limit &optional stream)
  "Return a sink and a metrics closure for bounded counting, CRC and optional output."
  (let ((size 0) (crc #xffffffff))
    (values
     (lambda (part)
       (let ((length (if (integerp part) 1 (length part))))
         (when (> (+ size length) limit)
           (ereport "54000" "logical change stream transaction exceeds the 64 MiB limit"))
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

(defun logical-spool-append-cursor (spool cursor expected-crc)
  "Copy a validated, rewound event into SPOOL without materializing its bytes."
  (enter-query-temp-owner (logical-spool-owner spool))
  (when (or (logical-spool-sealed-p spool) (logical-spool-closed-p spool)
            (logical-spool-failed-p spool))
    (error "logical spool is not writable"))
  (let ((size (logical-cursor-limit cursor)) (complete nil))
    (unless (and (zerop (logical-cursor-offset cursor)) (<= 1 size #xffffffff))
      (error "invalid logical event cursor"))
    (unwind-protect
         (progn
           (multiple-value-bind (sink metrics) (logical-encoding-sink size)
             (loop while (< (logical-cursor-offset cursor) size)
                   do (funcall sink (logical-read-octets cursor
                                                         (min 65536 (- size (logical-cursor-offset cursor))))))
             (multiple-value-bind (count checksum) (funcall metrics)
               (unless (and (= count size) (= checksum expected-crc)) (error "logical event checksum mismatch"))
               (when (logical-cursor-stream cursor)
                 (unless (file-position (logical-cursor-stream cursor) 0)
                   (error "cannot rewind logical event spool")))
               (setf (logical-cursor-offset cursor) 0)
               (call-with-logical-spool-owner
                spool
                (lambda ()
                  (logical-spool-ensure-file spool)
                  (let ((stream (logical-spool-stream spool)))
                    (logical-spool-write-header spool size checksum)
                    (multiple-value-bind (writer written) (logical-encoding-sink size stream)
                      (loop while (< (logical-cursor-offset cursor) size)
                            do (funcall writer (logical-read-octets cursor
                                                                    (min 65536 (- size (logical-cursor-offset cursor))))))
                      (multiple-value-bind (actual actual-checksum) (funcall written)
                        (unless (and (= actual size) (= actual-checksum checksum))
                          (error "logical event changed during transfer"))))
                    (incf (logical-spool-bytes spool) size)
                    (incf (logical-spool-count spool)))))))
           (setf complete t))
      (unless complete (setf (logical-spool-failed-p spool) t))))
  (values))

(defun logical-spool-append-change (spool change remaining &key after-measure)
  "Encode CHANGE into SPOOL without retaining a large encoded event vector."
  (enter-query-temp-owner (logical-spool-owner spool))
  (when (or (logical-spool-sealed-p spool) (logical-spool-closed-p spool)
            (logical-spool-failed-p spool))
    (error "logical spool is not writable"))
  (let ((complete nil))
    (unwind-protect
         (multiple-value-bind (counter metrics) (logical-encoding-sink remaining)
           (logical-encode-change change counter)
           (multiple-value-bind (size checksum) (funcall metrics)
             (unless (<= 1 size #xffffffff) (error "invalid logical spool event length"))
             (when after-measure (funcall after-measure size))
             (when *logical-spool-test-after-measure*
               (funcall *logical-spool-test-after-measure* change))
             (if (and (null (logical-spool-stream spool))
                      (<= (+ (logical-spool-bytes spool) size) *logical-capture-memory-bytes*))
                 (let ((event (logical-encode-change change)))
                   (unless (and (= (length event) size) (= (wal-crc32 event) checksum))
                     (error "logical event changed during encoding"))
                   (logical-spool-append spool event))
                 (call-with-logical-spool-owner
                  spool
                  (lambda ()
                    (logical-spool-ensure-file spool)
                    (let ((stream (logical-spool-stream spool)))
                      (logical-spool-write-header spool size checksum)
                      (multiple-value-bind (writer written) (logical-encoding-sink size stream)
                        (logical-encode-change change writer)
                        (multiple-value-bind (actual-size actual-checksum) (funcall written)
                          (unless (and (= actual-size size) (= actual-checksum checksum))
                            (error "logical event changed during encoding"))))
                      (incf (logical-spool-bytes spool) size)
                      (incf (logical-spool-count spool))))))
             (setf complete t)
             size))
      (unless complete (setf (logical-spool-failed-p spool) t)))))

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

;; Capture checksums and counts for the sealed in-memory frames before replay.

(defun logical-spool-reader-memory (spool maximum)
  (let ((frames nil) (total 0) (remaining (logical-spool-events spool)))
    (dotimes (index (logical-spool-count spool))
      (unless (consp remaining) (error "invalid logical spool memory event count"))
      (let ((event (pop remaining)))
        (unless (and (typep event '(vector (unsigned-byte 8))) (<= 1 (length event) maximum))
          (error "invalid bounded logical spool event"))
        (incf total (length event))
        (push (vector event (wal-crc32 event)) frames)))
    (unless (and (null remaining) (= total (logical-spool-bytes spool)))
      (error "invalid logical spool memory contents"))
    frames))

;; Bound each allocation by both the frame limit and the remaining spool bytes.

(defun logical-spool-reader-file-frame (stream maximum remaining)
  (let ((size (logical-spool-read-u32 stream))
        (checksum (logical-spool-read-u32 stream)))
    (unless (<= 1 size (min maximum remaining))
      (error "logical spool frame exceeds its bounded reader"))
    (let ((frame (make-array size :element-type '(unsigned-byte 8))))
      (unless (= size (read-sequence frame stream)) (error "truncated logical spool event"))
      (unless (= checksum (wal-crc32 frame)) (error "logical spool checksum mismatch"))
      frame)))

;; NEXT belongs to this thread and callback only.  Reading through EOF checks
;; the final count and extent.  A failed read or incomplete callback poisons
;; the spool; cleanup revokes NEXT, including after partial consumption.

(defun call-with-logical-spool-reader (spool maximum function)
  (unless (and (typep maximum '(integer 1 4294967295)) (functionp function))
    (error "logical spool reader requires a bounded frame size and callback"))
  (call-with-logical-spool-visit
   spool
   (lambda ()
     (logical-spool-require-single-storage spool)
     (let ((active t) (busy nil) (failed nil) (complete nil)
                      (thread sb-thread:*current-thread*)
                      (owner (logical-spool-owner spool)) (stream (logical-spool-stream spool))
                      (head (logical-spool-events spool)) (count (logical-spool-count spool))
                      (bytes (logical-spool-bytes spool)) (frames nil)
                      (index 0) (total 0) (position 0))
       (labels ((check ()
                  (unless (and (not failed) (not (logical-spool-failed-p spool))
                               (logical-spool-sealed-p spool) (not (logical-spool-closed-p spool))
                               (eq owner (logical-spool-owner spool)) (eq stream (logical-spool-stream spool))
                               (eq head (logical-spool-events spool)) (= count (logical-spool-count spool))
                               (= bytes (logical-spool-bytes spool))
                               (or (null stream) (eql position (file-position stream))))
                    (error "logical spool reader lost its sealed source")))
                (next ()
                  (unless (and active (eq thread sb-thread:*current-thread*))
                    (error "logical spool reader ended or changed thread"))
                  (when busy
                    (setf failed t (logical-spool-failed-p spool) t)
                    (error "logical spool reader is already reading"))
                  (sb-sys:without-interrupts
                    (let ((done nil))
                      (setf busy t)
                      (unwind-protect
                           (multiple-value-prog1
                               (sb-sys:with-local-interrupts
                                 (check)
                                 (let ((frame
                                         (if (= index count)
                                             (progn
                                               (unless (and (= total bytes)
                                                            (if stream (null (read-byte stream nil nil)) (null frames)))
                                                 (error "invalid logical spool trailing contents"))
                                               nil)
                                             (if stream
                                                 (logical-spool-reader-file-frame stream maximum (- bytes total))
                                                 (let* ((row (pop frames)) (event (and row (svref row 0))))
                                                   (unless (and row (= (svref row 1) (wal-crc32 event)))
                                                     (error "logical spool memory checksum mismatch"))
                                                   (copy-seq event))))))
                                   (when frame (incf index) (incf total (length frame)))
                                   (when stream (setf position (file-position stream)))
                                   (check)
                                   frame))
                             (setf done t))
                        (setf busy nil)
                        (unless done (setf failed t (logical-spool-failed-p spool) t)))))))
         (sb-sys:without-interrupts
           (unwind-protect
                (multiple-value-prog1
                    (sb-sys:with-local-interrupts
                      (unless (and (typep count '(integer 0 *)) (typep bytes '(integer 0 *))
                                   (<= count bytes))
                        (error "invalid logical spool reader metadata"))
                      (when stream
                        (unless (file-position stream 0) (error "cannot seek logical spool")))
                      (check)
                      (unless stream (setf frames (logical-spool-reader-memory spool maximum)))
                      (multiple-value-prog1 (funcall function #'next) (check)))
                  (setf complete t))
             (setf active nil)
             (unless complete (setf (logical-spool-failed-p spool) t)))))))))

(defun logical-spool-map-event-cursors (spool function)
  "Visit CRC-verified bounded cursors; each cursor expires when FUNCTION returns."
  (call-with-logical-spool-visit
   spool
   (lambda ()
     (logical-spool-require-single-storage spool)
     (when (or (logical-spool-failed-p spool) (not (logical-spool-sealed-p spool))
               (logical-spool-closed-p spool))
       (error "logical spool is not readable"))
     (let ((complete nil) (stream (logical-spool-stream spool)))
       (unwind-protect
            (progn
              (labels ((visit (cursor length &optional expected-position)
                         (unwind-protect
                              (progn
                                (funcall function cursor)
                                (unless (and (= (logical-cursor-offset cursor) length)
                                             (or (null expected-position)
                                                 (eql (file-position stream) expected-position)))
                                  (error "logical spool cursor did not consume its event")))
                           ;; A callback must not retain a live cursor into the next frame.
                           (setf (logical-cursor-stream cursor) nil
                                 (logical-cursor-bytes cursor) #()
                                 (logical-cursor-size cursor) nil
                                 (logical-cursor-offset cursor) 0))))
                (if (null stream)
                    (let ((events (reverse (logical-spool-events spool))))
                      (unless (and (= (length events) (logical-spool-count spool))
                                   (every (lambda (event)
                                            (and (typep event '(vector (unsigned-byte 8)))
                                                 (plusp (length event))))
                                          events)
                                   (= (loop for event in events sum (length event))
                                      (logical-spool-bytes spool)))
                        (error "invalid logical spool contents"))
                      (dolist (event events)
                        (visit (make-logical-cursor :bytes event :expected-crc (wal-crc32 event)) (length event))))
                    (let ((total 0)
                          (buffer (make-array 65536 :element-type '(unsigned-byte 8))))
                      (unless (file-position stream 0) (error "cannot seek logical spool"))
                      (dotimes (index (logical-spool-count spool))
                        (let* ((length (logical-spool-read-u32 stream))
                               (expected (logical-spool-read-u32 stream))
                               (start (file-position stream))
                               (crc #xffffffff))
                          (unless (and (integerp start) (plusp length)
                                       (<= (+ total length) (logical-spool-bytes spool)))
                            (error "invalid logical spool event length"))
                          (loop for remaining = length then (- remaining n)
                                while (plusp remaining)
                                for n = (min remaining (length buffer))
                                do (unless (= (read-sequence buffer stream :end n) n)
                                     (error "truncated logical spool event"))
                                   (loop for i below n for byte = (aref buffer i)
                                         do (setf crc (logxor (ash crc -8)
                                                              (aref *wal-crc32-table*
                                                                    (logand (logxor crc byte) #xff))))))
                          (unless (= (logxor crc #xffffffff) expected)
                            (error "logical spool checksum mismatch"))
                          (unless (file-position stream start) (error "cannot seek logical spool event"))
                          (visit (make-logical-cursor :stream stream :size length :expected-crc expected)
                                 length (+ start length))
                          (incf total length)))
                      (unless (and (= total (logical-spool-bytes spool))
                                   (null (read-byte stream nil nil)))
                        (error "invalid logical spool contents")))))
              (setf complete t))
         (unless complete (setf (logical-spool-failed-p spool) t))))))
  (values))

(defun logical-spool-events-in-order (spool)
  "Materialize verified events for callers that explicitly require a list."
  (let ((events '()))
    (logical-spool-map-events spool (lambda (event) (push event events)))
    (nreverse events)))

(defun %logical-spool-map-event-blocks (spool start-function block-function end-function
                                        &key (block-size 65536))
  "Validate events and visit bounded byte ranges without constructing an event vector.
BLOCK-FUNCTION must consume its byte range before returning; file buffers are reused."
  (when (or (logical-spool-failed-p spool) (not (logical-spool-sealed-p spool))
            (logical-spool-closed-p spool) (not (and (integerp block-size) (plusp block-size))))
    (error "logical spool is not readable"))
  (let ((complete nil) (stream (logical-spool-stream spool)))
    (unwind-protect
         (progn
           (if (null stream)
               (dolist (event (reverse (logical-spool-events spool)))
                 (funcall start-function (length event))
                 (loop for start from 0 below (length event) by block-size
                       for end = (min (length event) (+ start block-size))
                       do (funcall block-function event start end))
                 (funcall end-function))
               (let ((buffer (make-array block-size :element-type '(unsigned-byte 8)))
                     (total 0))
                 (unless (file-position stream 0) (error "cannot seek logical spool"))
                 (dotimes (index (logical-spool-count spool))
                   (let* ((length (logical-spool-read-u32 stream))
                          (expected (logical-spool-read-u32 stream))
                          (crc #xffffffff))
                     (unless (and (plusp length) (<= (+ total length) (logical-spool-bytes spool)))
                       (error "invalid logical spool event length"))
                     (funcall start-function length)
                     (loop for remaining = length then (- remaining n)
                           while (plusp remaining)
                           for n = (min remaining block-size)
                           do (unless (= (read-sequence buffer stream :end n) n)
                                (error "truncated logical spool event"))
                              (loop for i below n for byte = (aref buffer i)
                                    do (setf crc (logxor (ash crc -8)
                                                         (aref *wal-crc32-table*
                                                               (logand (logxor crc byte) #xff)))))
                              (funcall block-function buffer 0 n))
                     (unless (= (logxor crc #xffffffff) expected)
                       (error "logical spool checksum mismatch"))
                     (incf total length)
                     (funcall end-function)))
                 (unless (and (= total (logical-spool-bytes spool)) (null (read-byte stream nil nil)))
                   (error "invalid logical spool contents"))))
           (setf complete t))
      (unless complete (setf (logical-spool-failed-p spool) t))))
  (values))

(defun logical-spool-map-event-blocks (spool start-function block-function end-function
                                       &key (block-size 65536))
  (call-with-logical-spool-visit
   spool
   (lambda ()
     (logical-spool-require-single-storage spool)
     (%logical-spool-map-event-blocks spool start-function block-function end-function
                                      :block-size block-size))))

(defstruct logical-spool-wal-plan spool mode count)

(defun logical-check-wal-record-count (count)
  "Reject a count that cannot be represented before publishing any WAL."
  (unless (<= 1 count #xffffffff) (error "invalid logical WAL chunk count"))
  count)

(defun logical-preflight-spool (spool &key force-fragments)
  "Validate SPOOL and plan bounded WAL records before publishing a batch."
  (logical-spool-seal spool)
  (let ((payload-limit (- +wal-segment-size+ +wal-header-size+
                          +logical-change-chunk-header-size+))
        (fragment-limit (- +wal-segment-size+ +wal-header-size+
                           +logical-fragment-header-size+))
        (chunk-bytes 0) (chunks 0) (fragments 0) (fragment-p force-fragments))
    (logical-spool-map-event-blocks
     spool
     (lambda (size)
       (unless (<= 1 size +max-logical-wal-event-bytes+)
         (error "logical event exceeds its WAL change limit"))
       (let ((entry (+ 4 size)))
         (incf fragments (ceiling size fragment-limit))
         (when (> entry payload-limit) (setf fragment-p t))
         (when (and (plusp chunk-bytes) (> (+ chunk-bytes entry) payload-limit))
           (incf chunks)
           (setf chunk-bytes 0))
         (incf chunk-bytes entry)))
     (lambda (buffer start end) (declare (ignore buffer start end)))
     (lambda ()))
    (when (plusp chunk-bytes) (incf chunks))
    (let ((count (if fragment-p fragments chunks)))
      (logical-check-wal-record-count count)
      (make-logical-spool-wal-plan :spool spool
                                   :mode (if fragment-p :fragment :legacy)
                                   :count count))))

(defun logical-append-spool-wal (xid plan)
  "Append a preflighted spool with bounded event and WAL record buffers.
A second read failure is a WAL critical-section failure, like other WAL I/O."
  (let ((spool (logical-spool-wal-plan-spool plan))
        (count (logical-spool-wal-plan-count plan))
        (index 0))
    (ecase (logical-spool-wal-plan-mode plan)
      (:fragment
       (let ((limit (- +wal-segment-size+ +wal-header-size+ +logical-fragment-header-size+))
             (total 0) (offset 0) (used 0) (fragment nil))
         (logical-spool-map-event-blocks
          spool
          (lambda (size) (setf total size offset 0 used 0 fragment nil))
          (lambda (buffer start end)
            (loop while (< start end)
                  do (unless fragment
                       (setf fragment (make-array (min limit (- total offset))
                                                  :element-type '(unsigned-byte 8))
                             used 0))
                     (let ((n (min (- end start) (- (length fragment) used))))
                       (replace fragment buffer :start1 used :start2 start :end2 (+ start n))
                       (incf used n)
                       (incf start n))
                     ;; Keep the final fragment private until the walker has
                     ;; validated the complete event's checksum.
                     (when (and (= used (length fragment)) (< (+ offset used) total))
                       (wal-append-record +wal-record-logical-changes+ xid
                                          (logical-encode-fragment-bytes index count total offset fragment))
                       (incf index)
                       (when *logical-spool-test-after-wal-record*
                         (funcall *logical-spool-test-after-wal-record* spool index))
                       (incf offset used)
                       (setf fragment nil))))
          (lambda ()
            (unless (and fragment (= used (length fragment)) (= (+ offset used) total))
              (error "incomplete logical WAL fragment"))
            (wal-append-record +wal-record-logical-changes+ xid
                               (logical-encode-fragment-bytes index count total offset fragment))
            (incf index)
            (when *logical-spool-test-after-wal-record*
              (funcall *logical-spool-test-after-wal-record* spool index))))))
      (:legacy
       (let ((limit (- +wal-segment-size+ +wal-header-size+ +logical-change-chunk-header-size+))
             (bytes 0) (events '()) (current nil) (offset 0))
         (flet ((flush-chunk ()
                  (when events
                    (wal-append-record +wal-record-logical-changes+ xid
                                       (logical-encode-chunk index count (nreverse events)))
                    (incf index)
                    (setf events nil bytes 0))))
           (logical-spool-map-event-blocks
            spool
            (lambda (size)
              (let ((entry (+ 4 size)))
                (when (> entry limit) (error "logical WAL spool plan changed during commit"))
                (when (and events (> (+ bytes entry) limit)) (flush-chunk))
                (incf bytes entry)
                (setf current (make-array size :element-type '(unsigned-byte 8)) offset 0)))
            (lambda (buffer start end)
              (replace current buffer :start1 offset :start2 start :end2 end)
              (incf offset (- end start)))
            (lambda ()
              (unless (= offset (length current)) (error "incomplete logical WAL event"))
              (push current events)
              (setf current nil)))
           (flush-chunk)))))
    (unless (= index count) (error "logical WAL spool plan changed during commit")))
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

(defstruct (logical-recovery-assembler
            (:constructor make-logical-recovery-assembler (limit)))
  limit (bytes 0) total (received 0) buffer spool (crc #xffffffff))

(defun logical-close-recovery-assembler (assembler)
  "Release an incomplete replay or logical-slot event and its file owner."
  (when (logical-recovery-assembler-spool assembler)
    (close-logical-spool (logical-recovery-assembler-spool assembler))
    (setf (logical-recovery-assembler-spool assembler) nil))
  (setf (logical-recovery-assembler-buffer assembler) nil
        (logical-recovery-assembler-total assembler) nil
        (logical-recovery-assembler-received assembler) 0
        (logical-recovery-assembler-crc assembler) #xffffffff)
  (values))

(defun logical-recovery-assembler-append (assembler total offset bytes &key materialize on-complete)
  "Assemble an event, spilling when large; decode it if MATERIALIZE is true."
  (let ((size (length bytes)))
    (unless (and (typep bytes '(vector (unsigned-byte 8)))
                 (integerp total) (plusp total) (integerp offset) (not (minusp offset))
                 (plusp size) (<= (+ offset size) total))
      (error "invalid logical WAL fragment bounds"))
    (if (logical-recovery-assembler-total assembler)
        (unless (and (= total (logical-recovery-assembler-total assembler))
                     (= offset (logical-recovery-assembler-received assembler)))
          (error "logical WAL fragments are out of order"))
        (progn
          (unless (zerop offset) (error "logical WAL event does not start at offset zero"))
          (when (> total
                   (logical-recovery-assembler-limit assembler))
            (error "logical WAL event exceeds its change limit"))
          (setf (logical-recovery-assembler-total assembler) total)
          (incf (logical-recovery-assembler-bytes assembler) total)
          (if (<= total *logical-capture-memory-bytes*)
              (setf (logical-recovery-assembler-buffer assembler)
                    (make-array total :element-type '(unsigned-byte 8)))
              ;; Replay and slot reads must not inherit a SQL query's temp quota.
              (sb-sys:without-interrupts
                (let ((*query-temp-file-limit-bytes* nil))
                  (setf (logical-recovery-assembler-spool assembler) (make-logical-spool)))))))
    (if (logical-recovery-assembler-spool assembler)
        (let ((spool (logical-recovery-assembler-spool assembler)))
          (call-with-logical-spool-owner
           spool (lambda ()
                   (logical-spool-ensure-file spool)
                   (query-temp-account-space (logical-spool-path spool) size)
                   (write-sequence bytes (logical-spool-stream spool)))))
        (replace (logical-recovery-assembler-buffer assembler) bytes :start1 offset))
    (loop for byte across bytes
          do (setf (logical-recovery-assembler-crc assembler)
                   (logxor (ash (logical-recovery-assembler-crc assembler) -8)
                           (aref *wal-crc32-table*
                                 (logand (logxor (logical-recovery-assembler-crc assembler) byte) #xff)))))
    (incf (logical-recovery-assembler-received assembler) size)
    (when (= (logical-recovery-assembler-received assembler) total)
      (return-from logical-recovery-assembler-append
        (unwind-protect
             (let ((cursor
                     (if (logical-recovery-assembler-spool assembler)
                         (let* ((spool (logical-recovery-assembler-spool assembler))
                                (stream (logical-spool-stream spool)))
                           (finish-output stream)
                           (unless (file-position stream 0) (error "cannot seek logical event spool"))
                           (make-logical-cursor :stream stream :size total))
                         (make-logical-cursor :bytes (logical-recovery-assembler-buffer assembler)))))
               (cond (on-complete
                      (funcall on-complete cursor (logxor (logical-recovery-assembler-crc assembler) #xffffffff)))
                     (materialize
                      (let ((*logical-validation-only* nil))
                        (logical-decode-change-from-cursor cursor)))
                     (t (logical-validate-change-from-cursor cursor))))
          (logical-close-recovery-assembler assembler)))))
  (values))

(defun logical-recovery-assembler-finish (assembler)
  (when (logical-recovery-assembler-total assembler)
    (error "logical WAL transaction ends within an event"))
  (values))
