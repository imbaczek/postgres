;;;; Append and stage primary page records.

(in-package #:pg)

(defun wal-stage-primary-page-event (spool event start end crc transaction-p compress-p)
  "Keep local validation and apply independent of the wire encoding.
Transactions validate the staged pages before commit and again on apply.
A maintenance preflight can also cache a checksum of the private event
when a separate WAL encoding has no matching raw record CRC."
  (wal-set-u32 event 0 +wal-version+)
  (wal-set-u64 event 4 end)
  (logical-spool-append spool event
                        :resident-prefix-bytes (and transaction-p *wal-transaction-spool-memory-bytes*))
  (unless compress-p
    (wal-note-resident-page-preflight spool event start end crc)))

(defun wal-primary-append-pages (keys spool &key transaction-p receipt-source compress-p receipt-observer
                                              claim-write reuse-pool allow-certified-gaps-p)
  "Append and stage bounded WAL page records in sorted key order."
  (let* ((buffers (and transaction-p (wal-transaction-buffers-under-lock)))
         (reuse-pool (if buffers (wal-transaction-buffers-events buffers) reuse-pool))
         (buffer nil)
         (compression-buffer nil)
         (gap-scratch nil)
         (scan-gaps-p (and allow-certified-gaps-p *wal-certified-page-gaps-p*
                           (not compress-p) (not receipt-observer)))
         (prefix +wal-primary-page-spool-prefix-size+))
    (map-wal-primary-page-key-chunks
     keys
     (lambda (chunk image-bytes)
       (unless (and claim-write (wal-append-claim-record claim-write chunk spool))
         (let* ((gap-savings (if scan-gaps-p (wal-page-gap-savings chunk) 0))
                (gap-p (plusp gap-savings))
                (image-bytes (- image-bytes gap-savings)))
           (multiple-value-bind (event start lsn event-end)
               (if compress-p
                   (progn
                     (setf buffer (wal-encode-primary-page-images chunk image-bytes nil prefix buffer))
                     (multiple-value-bind (packed start lsn work-buffer packed-end)
                         (wal-encode-lz4-primary-page-record buffer prefix compression-buffer receipt-source)
                       (setf compression-buffer work-buffer)
                       (values packed start lsn packed-end)))
                   (let* ((length (+ +wal-header-size+ 4 image-bytes))
                          (start (wal-next-record-start length))
                          (lsn (+ start length)))
                     (values (wal-encode-primary-page-images
                              chunk image-bytes lsn prefix
                              (if (and reuse-pool (not (logical-spool-stream spool)))
                                  (wal-take-recycled-page-event reuse-pool (+ prefix 4 image-bytes))
                                  buffer)
                              (when gap-p (or gap-scratch (setf gap-scratch (make-page)))))
                             start lsn)))
             (multiple-value-bind (end crc)
                 (wal-append-record +wal-record-pages+ 0 event prefix (or event-end (length event)) t)
               (unless (= lsn end)
                 (error "WAL page-image LSN changed while appending"))
               (when claim-write
                 (wal-note-claim-anchor claim-write chunk start end event))
               (when receipt-observer
                 (funcall receipt-observer chunk start end
                          (unless compress-p
                            (let ((fingerprints nil))
                              (wal-map-stamped-primary-page-spans
                               event prefix
                               (lambda (start end) (push (wal-crc32 event start end) fingerprints)))
                              (nreverse fingerprints)))))
               (cond
                 (receipt-source
                  (logical-spool-append spool (wal-encode-primary-page-receipt start end crc)))
                 (t
                  (wal-stage-primary-page-event spool event start end crc transaction-p compress-p))))
             (when (and (not compress-p) (or receipt-source (logical-spool-stream spool)))
               (setf buffer event))))))
     transaction-p))
  (values))
