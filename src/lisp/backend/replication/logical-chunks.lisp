;;;; Validate and advance ordered logical WAL chunks.

(in-package #:pg)

(defun wal-decode-logical-change-chunk (payload &optional raw-events-p)
  (let* ((cursor (make-logical-cursor :bytes payload))
         (index (logical-read-u32 cursor))
         (count (logical-read-u32 cursor))
         (event-count (logical-read-u32 cursor))
         (change-bytes 0)
         (changes '()) (events '()))
    (unless (and (plusp count) (< index count) (plusp event-count))
      (error "invalid logical WAL chunk header"))
    (loop repeat event-count
          for length = (logical-read-u32 cursor)
          for event = (progn
                        (unless (<= 1 length +max-logical-wal-event-bytes+)
                          (error "invalid logical WAL event length"))
                        (logical-read-octets cursor length))
          do (incf change-bytes length)
             (let* ((*logical-validation-only* (and raw-events-p t))
                    (change (logical-decode-change event)))
               (unless (eq :row (classify-logical-transaction-change change))
                 (error "transactional logical DDL requires fragment framing"))
               (push change changes))
             (when raw-events-p (push event events)))
    (unless (= (logical-cursor-offset cursor) (length payload))
      (error "logical WAL chunk has trailing bytes"))
    (values index count (nreverse changes) change-bytes (nreverse events))))

(defun wal-advance-logical-change-chunk
    (record expected-xid expected-count expected-index change-bytes &optional raw-events-p)
  "Validate one chunk and return its updated transaction progress."
  (multiple-value-bind (index count changes event-bytes events)
      (wal-decode-logical-change-chunk (wal-record-payload record) raw-events-p)
    (let ((xid (wal-record-xid record)))
      (unless (plusp xid)
        (error "logical row-change record has no transaction ID"))
      (unless expected-count
        (unless (and (null expected-xid)
                     (zerop expected-index)
                     (zerop change-bytes)
                     (zerop index))
          (error "logical WAL chunks do not start at index zero"))
        (setf expected-xid xid
              expected-count count))
      (unless (and (= xid expected-xid)
                   (= count expected-count)
                   (= index expected-index))
        (error "logical WAL chunks are out of order or change transaction"))
      (let ((next-index (1+ expected-index))
            (next-bytes (+ change-bytes event-bytes)))
        (values expected-xid expected-count next-index next-bytes changes events)))))
