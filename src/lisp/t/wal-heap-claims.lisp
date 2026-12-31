;;;; Inspect a real published heap page without depending on the home file.
(in-package #:pg)

(defun test-last-page-wal (node target &optional (start 0))
  "Report the last durable record covering a page in this private server.
Pass NIL for the current checkpoint on a promoted timeline."
  (sb-thread:with-mutex (*wal-lock*)
    (let ((kind nil) (end 0))
      (wal-scan
       (lambda (record)
         (when (and (wal-page-record-p record)
                    (loop for (relation block fork) in (wal-record-page-locations record)
                            thereis (and (= node relation) (= target block) (eq :main fork))))
           (setf end (wal-record-end record)
                 kind (ecase (wal-record-type record)
                        (#.+wal-record-heap-claims+ :claim)
                        (#.+wal-record-page-inserts+ :insert)
                        (#.+wal-record-vacuum-pages+ :vacuum)
                        (#.+wal-record-pages+ :full)))))
       start :end-lsn *wal-durable-lsn*)
      (format t "~&PAGE-WAL=~a END=~d~%" kind end))))

(defun test-insert-batch-wal ()
  "Scan just the indexed-integer fixture. Replay edits from the latest
full record and count a rebase only if neither page hit the growth cap
and a later edit actually used the new packed image."
  (let ((full 0) (edits 0) (rebases 0) (pending nil)
                 (base nil) (images nil))
    (labels ((small-growth-p (old new)
               (let ((a (wal-page-image-page old)) (b (wal-page-image-page new)))
                 (and (= (wal-page-image-relfilenode old) (wal-page-image-relfilenode new))
                      (= (wal-page-image-block old) (wal-page-image-block new))
                      (<= 1 (+ (- (page-lower b) (page-lower a)) (- (page-upper a) (page-upper b)))
                          +wal-insert-growth-limit+))))
             (reader (batch start end node fork block)
               (declare (ignore batch))
               (assert (and (= start (wal-record-start base)) (= end (wal-record-end base))))
               (find-if (lambda (image)
                          (and (= node (wal-page-image-relfilenode image))
                               (eq fork (wal-page-image-fork image))
                               (= block (wal-page-image-block image))))
                        images))
             (visit (record)
               (case (wal-record-type record)
                 (#.+wal-record-pages+
                  (let* ((bytes (wal-record-payload record))
                         (next (wal-decode-page-images bytes (wal-record-end record))))
                    (incf full)
                    (setf pending (and (plusp edits)
                                       (= 2 (length next) (length images))
                                       (logtest +wal-page-image-gap-flag+ (wal-u32 bytes 8))
                                       (every #'small-growth-p images next))
                          base record images next)))
                 (#.+wal-record-page-inserts+
                  (assert (= 2 (length (wal-read-row-edits record #'reader))))
                  (incf edits)
                  (when pending (incf rebases) (setf pending nil))))))
      (sb-thread:with-mutex (*wal-lock*)
        (wal-scan #'visit nil :end-lsn *wal-durable-lsn*))
      (format t "~&BATCH-WAL=~d,~d,~d~%" full edits rebases))))

(defun test-damage-insert-append (mode)
  "Alter a separate wire buffer after packing but before the record CRC.
The primary's raw pages remain valid, so a spool check alone cannot catch this."
  ;; Fast shutdown may only log that WAL has been poisoned. Capture the
  ;; original error in the SQL backend before it leaves the WAL fence.
  (sb-int:encapsulate
   'wal-append-insert-pages 'test-report-insert-error
   (lambda (next &rest args)
     (handler-bind ((error (lambda (condition)
                             (format *error-output* "~&INSERT validation: ~a~%" condition)
                             (finish-output *error-output*))))
       (apply next args))))
  (sb-int:encapsulate
   'wal-append-record 'test-damage-insert
   (lambda (next type xid bytes &rest args)
     (when (= type (ecase mode ((:full :xid) +wal-record-pages+) (:edit +wal-record-page-inserts+)))
       (let ((at (+ +wal-header-size+
                    (ecase mode
                      ((:full :xid)
                       (assert (logtest +wal-page-image-gap-flag+ (wal-u32 bytes (+ +wal-header-size+ 8))))
                       (let* ((gap-offset (+ 4 12))
                              (gap (wal-u16 bytes (+ +wal-header-size+ gap-offset 2))))
                         (if (eq mode :xid)
                             (+ gap-offset 4 (- +blcksz+ gap) 4)
                             gap-offset)))
                      (:edit (+ +wal-claim-record-header+ 36))))))
         (setf (aref bytes at) (logxor 1 (aref bytes at)))))
     (apply next type xid bytes args))))
