;;;; Primary receipts, page preflight and spool iteration.

(in-package #:pg)

(defmacro with-wal-primary-page-spool ((spool &optional publication) &body body)
  "Close an abandoned SPOOL before a terminal attempt; retain attempted transaction owners."
  (let ((owner (or publication (gensym "PAGE-PUBLICATION-"))))
    `(call-with-wal-primary-page-spool
      (lambda (,spool ,owner)
        (declare (ignorable ,owner))
        ,@body))))

(defconstant +wal-primary-page-spool-prefix-size+ +wal-header-size+
  "Reserve the WAL header first, then reuse its bytes for spool version and end LSN.")

(defun wal-verify-page-receipt (bytes start end crc)
  "Match a complete page record to an address from a verified batch."
  (unless (and (= (- end start) (length bytes))
               (>= (length bytes) (+ +wal-header-size+ 4))
               (wal-record-header-valid-p bytes (wal-u16 bytes 4) start)
               (= (wal-u16 bytes 6) +wal-record-pages+)
               (= (length bytes) (wal-u32 bytes 8))
               (zerop (wal-u64 bytes 20))
               (= crc (wal-u32 bytes 28) (wal-record-crc32 bytes)))
    (wal-invalid-input "WAL page receipt mismatch at ~d" start))
  bytes)

(defun wal-read-primary-page-receipt (stream start end crc &optional buffer)
  "Read one local page record bound by its verified address and checksum.
The caller supplies append or completed-batch evidence, selects the
segment in that WAL scope, and keeps it retained. This reader never
repairs or truncates a segment."
  (let ((length (- end start))
        (offset (mod start +wal-segment-size+)))
    (unless (and (<= 0 start)
                 (<= (+ +wal-header-size+ 4) length (- +wal-segment-size+ offset)))
      (wal-invalid-input "invalid bounds for primary WAL page receipt at ~d" start))
    (let ((bytes (if (and buffer (= (length buffer) length))
                     buffer
                     (make-array length :element-type '(unsigned-byte 8)))))
      (unless (and (file-position stream offset)
                   (= (read-sequence bytes stream) length))
        (wal-invalid-input "short read of primary WAL page receipt at ~d" start))
      (wal-verify-page-receipt bytes start end crc))))

(defconstant +wal-primary-page-receipt-size+ 20)
(defconstant +wal-max-primary-page-receipts+ 8)

(defstruct wal-primary-receipt-source
  (incarnation nil :read-only t)
  (timeline nil :read-only t)
  (namespace nil :read-only t))

(defun wal-maintenance-receipt-source (keys)
  "Use local WAL for bounded batches that would spill their page images."
  (declare (special *logical-capture-memory-bytes*))
  ;; Normal maintenance batches smaller than half a record use the spool
  ;; without a second sizing walk.
  (when (nthcdr 256 keys)
    (let ((records 0)
          (bytes 0))
      (map-wal-primary-page-key-chunks
       keys (lambda (chunk image-bytes)
              (declare (ignore chunk))
              (incf records)
              (incf bytes (+ +wal-primary-page-spool-prefix-size+ 4 image-bytes))))
      (when (and (<= records +wal-max-primary-page-receipts+)
                 (> bytes *logical-capture-memory-bytes*))
        (make-wal-primary-receipt-source :incarnation *wal-storage-incarnation*
                                         :timeline *wal-insert-timeline*
                                         :namespace *wal-segment-namespace*)))))

(defun wal-encode-primary-page-receipt (start end crc)
  (let ((receipt (make-array +wal-primary-page-receipt-size+
                             :element-type '(unsigned-byte 8))))
    (wal-set-u64 receipt 0 start)
    (wal-set-u64 receipt 8 end)
    (wal-set-u32 receipt 16 crc)
    receipt))

(defun wal-map-stamped-primary-page-spans (event prefix function)
  "Visit the raw stamped page spans in a freshly encoded primary event."
  (loop with offset = (+ prefix 4)
        repeat (wal-u32 event prefix)
        for start = (+ offset 12)
        for end = (+ start +blcksz+)
        do (funcall function start end)
           (setf offset (+ end 4 (* 8 (logand (wal-u32 event end) #x3fffffff)))))
  (values))

(defvar *wal-maintenance-page-event-pool* nil
  "Retired page record vectors available to the owning pressure-limited vacuum scan.")

(defun wal-take-recycled-page-event (pool length)
  "Remove an exact-size vector before handing it to the encoder."
  (let ((event (find length (cdr pool) :key #'length)))
    (when event
      (setf (cdr pool) (delete event (cdr pool) :test #'eq :count 1))
      (decf (car pool) length))
    event))

(defstruct wal-resident-page-preflight
  start end crc locations validated-p retained-p)

(defun wal-recycle-page-events (pool events &key preflights transaction-p)
  "Retain up to 8 MiB of transaction records or 4 MiB of maintenance records.
Smaller transaction records get more slots within the same byte budget.
Exclude buffers still held by a maintenance preflight."
  (let* ((budget (if transaction-p (* +wal-transaction-buffer-pages+ +blcksz+) (* 4 1024 1024)))
         (limit (if transaction-p
                    (ceiling budget (* +blcksz+ +wal-transaction-images-per-record+))
                    8)))
    (dolist (event events)
      (let ((length (length event)))
        (when (and (<= +blcksz+ length budget) (let ((proof (when preflights (gethash event preflights))))
                                                 (not (and proof (wal-resident-page-preflight-retained-p proof)))))
          (loop while (or (> (+ (car pool) length) budget)
                          (>= (length (cdr pool)) limit))
                do (decf (car pool) (length (car (last (cdr pool)))))
                   (setf (cdr pool) (nbutlast (cdr pool))))
          (incf (car pool) length)
          (push event (cdr pool)))))))

(defvar *wal-resident-page-preflights* nil
  "The synchronous maintenance spool and its bounded table of validated events.")

(defconstant +wal-max-resident-page-preflights+ 8)
(defconstant +wal-min-resident-page-preflight-bytes+ (* 8 +blcksz+)
  "Minimum resident payload where one bulk CRC offsets keeping the validated locations.")

(defun wal-note-resident-page-preflight (spool event start end crc)
  (when (eq spool (car *wal-resident-page-preflights*))
    (let ((entries (cdr *wal-resident-page-preflights*)))
      (cond ((logical-spool-stream spool) (clrhash entries))
            ((and (>= (- (length event) +wal-primary-page-spool-prefix-size+)
                      +wal-min-resident-page-preflight-bytes+)
                  (< (hash-table-count entries) +wal-max-resident-page-preflights+))
             (setf (gethash event entries)
                   (make-wal-resident-page-preflight :start start :end end :crc (or crc (wal-crc32 event)))))))))

(defun wal-check-resident-page-preflight (event proof lsn)
  "Verify the appended record or the full image staged for compact redo.
The latter has no full-image record header. Its checksum covers the entire
private spool event, including its version and stamped record end."
  (let* ((start (wal-resident-page-preflight-start proof))
         (prefix +wal-primary-page-spool-prefix-size+)
         (length (+ +wal-header-size+ (- (length event) prefix)))
         (crc (if start
                  (wal-u32 (wal-encode-record-header +wal-record-pages+ 0 start length event prefix) 28)
                  (wal-crc32 event))))
    (unless (and (= lsn (wal-resident-page-preflight-end proof))
                 (= crc (wal-resident-page-preflight-crc proof)))
      (error "validated primary WAL page record changed before apply"))))
