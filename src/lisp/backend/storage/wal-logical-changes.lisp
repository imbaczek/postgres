;;;; Preflight, frame and append bounded WAL records from a sealed event spool.

(in-package #:pg)

(defconstant +max-logical-transaction-bytes+ (* 64 1024 1024))
(defconstant +max-logical-apply-headroom-bytes+ (* 1024 1024))
(defconstant +max-logical-wal-transaction-bytes+
  (+ +max-logical-transaction-bytes+ +max-logical-apply-headroom-bytes+))

;; These bounds apply to one encoded event; transaction spools are quota controlled.
(defconstant +max-logical-event-bytes+ (* 128 1024 1024))

(defconstant +max-logical-wal-event-bytes+ (+ +max-logical-event-bytes+ +max-logical-apply-headroom-bytes+))

(defconstant +logical-change-chunk-header-size+ 12)

(defconstant +logical-fragment-tag+ #xffffffff)

(defvar *logical-spool-test-after-wal-record* nil)

(defconstant +logical-chunk-data-start+ (+ +wal-header-size+ +logical-change-chunk-header-size+))

(defconstant +logical-fragment-data-start+ (+ +wal-header-size+ +logical-fragment-header-size+))

(defstruct logical-wal-plan spool mode count capacity)

(defun logical-check-wal-record-count (count)
  "Reject a count that cannot be represented before publishing any WAL."
  (unless (<= 1 count #xffffffff) (error "invalid logical WAL chunk count"))
  count)

(defun logical-preflight-spool (spool &key force-fragments)
  "Validate SPOOL before publication. Size one reusable record including its WAL header.
Rows can share a chunk. DDL and events larger than a chunk use fragment framing
for the entire transaction, including any rows before the first large event."
  (logical-spool-seal spool)
  (let ((chunk-end +logical-chunk-data-start+) (largest-chunk 0) (chunks 0)
                                               (fragment-limit (- +wal-segment-size+ +logical-fragment-data-start+))
                                               (largest-event 0) (fragments 0) (fragment-p force-fragments))
    (logical-spool-map-event-blocks
     spool
     (lambda (size)
       (unless (<= 1 size +max-logical-wal-event-bytes+)
         (error "logical event exceeds its WAL change limit"))
       (incf fragments (ceiling size fragment-limit))
       (setf largest-event (max size largest-event))
       (let ((entry (+ 4 size)))
         (when (> (+ +logical-chunk-data-start+ entry) +wal-segment-size+)
           (setf fragment-p t))
         (unless fragment-p
           (when (or (zerop chunks) (> (+ chunk-end entry) +wal-segment-size+))
             (incf chunks)
             (setf chunk-end +logical-chunk-data-start+))
           (incf chunk-end entry)
           (setf largest-chunk (max largest-chunk chunk-end)))))
     (lambda (buffer start end) (declare (ignore buffer start end)))
     (lambda ()))
    (make-logical-wal-plan
     :spool spool :mode (if fragment-p :fragment :chunk)
     :count (logical-check-wal-record-count (if fragment-p fragments chunks))
     :capacity (if fragment-p
                   (+ +logical-fragment-data-start+ (min largest-event fragment-limit))
                   largest-chunk))))

(defun logical-map-chunk-records (spool record count emit)
  "Pack verified events into RECORD. Only complete events count toward the header."
  (declare (type (simple-array (unsigned-byte 8) (*)) record)
           (type (unsigned-byte 32) count) (type function emit))
  (let ((index 0) (events 0) (used +logical-chunk-data-start+) (end 0))
    (declare (type fixnum index events used end))
    (flet ((flush-chunk ()
             (unless (and (plusp events) (< index count))
               (error "logical WAL spool plan changed during commit"))
             (wal-set-u32 record +wal-header-size+ index)
             (wal-set-u32 record (+ +wal-header-size+ 4) count)
             (wal-set-u32 record (+ +wal-header-size+ 8) events)
             (funcall emit record used)
             (incf index)
             (setf events 0 used +logical-chunk-data-start+)))
      (logical-spool-map-event-blocks
       spool
       (lambda (size)
         (when (> (+ used 4 size) +wal-segment-size+) (flush-chunk))
         (unless (and (plusp size) (<= (+ used 4 size) (length record)))
           (error "logical WAL spool plan changed during commit"))
         (wal-set-u32 record used size)
         (incf used 4)
         (setf end (+ used size)))
       (lambda (buffer start stop)
         (replace record buffer :start1 used :start2 start :end2 stop)
         (incf used (- stop start)))
       (lambda ()
         (unless (= used end) (error "incomplete logical WAL event"))
         (incf events)))
      (flush-chunk))
    index))

(defun logical-map-fragment-records (spool record count emit)
  "Emit full pieces of an event and hold its last piece until the checksum passes."
  (declare (type (simple-array (unsigned-byte 8) (*)) record)
           (type (unsigned-byte 32) count) (type function emit))
  (let ((index 0) (total 0) (offset 0) (used +logical-fragment-data-start+))
    (declare (type fixnum index total offset used))
    (flet ((flush-fragment ()
             (let ((size (- used +logical-fragment-data-start+)))
               (unless (and (< index count) (plusp size) (<= (+ offset size) total))
                 (error "logical WAL spool plan changed during commit"))
               (wal-set-u32 record +wal-header-size+ +logical-fragment-tag+)
               (wal-set-u32 record (+ +wal-header-size+ 4) index)
               (wal-set-u32 record (+ +wal-header-size+ 8) count)
               (wal-set-u32 record (+ +wal-header-size+ 12) total)
               (wal-set-u32 record (+ +wal-header-size+ 16) offset)
               (wal-set-u32 record (+ +wal-header-size+ 20) size)
               (funcall emit record used)
               (incf index)
               (when *logical-spool-test-after-wal-record*
                 (funcall *logical-spool-test-after-wal-record* spool index))
               (incf offset size)
               (setf used +logical-fragment-data-start+))))
      (logical-spool-map-event-blocks
       spool
       (lambda (size)
         (unless (and (<= 1 size +max-logical-wal-event-bytes+)
                      (<= (min +wal-segment-size+ (+ +logical-fragment-data-start+ size))
                          (length record)))
           (error "logical WAL spool plan changed during commit"))
         (setf total size offset 0))
       (lambda (buffer start end)
         (declare (type fixnum start end))
         (loop while (< start end)
               do (when (= used +wal-segment-size+) (flush-fragment))
                  (let ((n (min (- end start) (- +wal-segment-size+ used))))
                    (replace record buffer :start1 used :start2 start :end2 (+ start n))
                    (incf used n)
                    (incf start n))))
       (lambda ()
         (unless (= (+ offset (- used +logical-fragment-data-start+)) total)
           (error "incomplete logical WAL fragment"))
         (flush-fragment))))
    index))

(defun map-logical-wal-records (plan emit)
  "Lend EMIT one record and its used length, with the WAL header reserved.
The spool walker validates every file frame again during this second pass."
  (let* ((spool (logical-wal-plan-spool plan))
         (count (logical-wal-plan-count plan))
         (record (make-array (logical-wal-plan-capacity plan) :element-type '(unsigned-byte 8)))
         (written (ecase (logical-wal-plan-mode plan)
                    (:fragment (logical-map-fragment-records spool record count emit))
                    (:chunk (logical-map-chunk-records spool record count emit)))))
    (unless (= written count) (error "logical WAL spool plan changed during commit")))
  (values))

(defun wal-append-logical-changes (xid plan)
  "Publish a preflighted spool. Any second-pass failure aborts WAL publication."
  (unless (and (integerp xid) (plusp xid))
    (error "logical row changes require a transaction ID"))
  (map-logical-wal-records
   plan
   (lambda (record end)
     (wal-append-record +wal-record-logical-changes+ xid record +wal-header-size+ end t))))
