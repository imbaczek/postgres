;;;; Logical change cursors, WAL framing and recovery assembly.
(in-package #:pg)

(defvar *logical-spool-test-after-measure* nil)

(defvar *logical-spool-test-after-wal-record* nil)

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
