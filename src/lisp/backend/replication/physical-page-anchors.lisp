;;;; Sources of full page images for compact physical redo.
(in-package #:pg)

(defun physical-make-retained-anchors (store)
  "Return a batch scanner and an exact page reader below the receive floor.
A standby can publish a restartpoint before the upstream checkpoint moves.
Its selected root still covers that interval. Keep only the most recent
validated extent, which can include earlier bytes outside its logical range."
  (let* ((root (or (physical-store-retained-root store)
                   (error "physical page predecessor has no retained WAL")))
         (directory (physical-store-retained-directory store))
         (identity (physical-store-retained-identity store))
         (history (physical-store-retained-history store))
         (entries (getf (physical-retained-inventory-read-index directory root identity history) :entries))
         (cached nil) (bytes nil))
    (physical-store-check-retained-coverage store entries)
    (labels ((entry-for (start)
               (or (member-if (lambda (entry) (> (getf (third entry) :end) start)) entries)
                   (error "missing retained WAL extent for page predecessor")))
             (load-entry (entry)
               (unless (eq cached entry)
                 (let ((image (physical-retained-object-read directory :extent (first entry)
                                                             +physical-retained-image-limit+)))
                   (multiple-value-bind (metadata payload) (physical-retained-extent-decode image)
                     (unless (and (= (length image) (second entry)) (equal (third entry) metadata))
                       (error "retained WAL page extent differs from its inventory"))
                     (setf cached entry bytes payload))))
               bytes)
             (scan (visit start)
               (let ((decoder (make-physical-wal-decoder :start-lsn start)))
                 (dolist (entry (entry-for start))
                   (let* ((metadata (third entry))
                          (origin (* (getf metadata :segment) +wal-segment-size+))
                          (cursor (max start origin (getf metadata :start)))
                          (length (- (getf metadata :end) cursor))
                          (view (make-array length :element-type '(unsigned-byte 8)
                                                   :displaced-to (load-entry entry)
                                                   :displaced-index-offset (- cursor origin))))
                     (physical-wal-decode-input decoder cursor view
                                                :on-record (lambda (record raw)
                                                             (declare (ignore raw))
                                                             (when (eq :stop (funcall visit record))
                                                               (return-from scan nil))))))))
             (read-page (start end crc buffer)
               ;; The batch scan already proved START is a record boundary.
               (let* ((entry (car (entry-for start)))
                      (metadata (third entry))
                      (offset (- start (* (getf metadata :segment) +wal-segment-size+)))
                      (length (- end start)))
                 (unless (and (<= (getf metadata :start) start end (getf metadata :end))
                              (<= 0 offset (+ offset length) (length (load-entry entry))))
                   (error "page record outside its retained WAL extent"))
                 (let ((record (if (and buffer (= length (length buffer))) buffer
                                   (make-array length :element-type '(unsigned-byte 8)))))
                   (replace record bytes :start2 offset)
                   (wal-verify-page-receipt record start end crc)))))
      (values (wal-make-anchor-batch-scanner (physical-store-base-lsn store) #'scan) #'read-page))))

(defun physical-make-received-anchor-scanner (store limit-function)
  "Rescan a batch within the already validated receive prefix.
Use the normal receive decoder and selected-history file routing, without
hashing the entire prefix or opening older segments once per predecessor."
  (wal-make-anchor-batch-scanner
   (physical-store-floor-lsn store)
   (lambda (visit start)
     (block scan
       (flet ((record (record raw)
                (declare (ignore raw))
                (when (eq :stop (funcall visit record))
                  (return-from scan nil))))
         (loop with decoder = (make-physical-wal-decoder :start-lsn start)
               with limit = (funcall limit-function)
               for cursor = start then (physical-store-history-read-chunk store decoder cursor limit #'record)
               while (< cursor limit)))))))

(defun physical-make-page-anchor-reader (store timeline history limit-function
                                         &optional (policy (getf *physical-recovery-state* :timeline-policy)))
  "Require an earlier complete batch on the selected source timeline.
The outer traversal holds the store mutex or an equivalent stable copy
and protects the corresponding root. The floor is a terminal boundary,
so a predecessor batch lies wholly on one side of it."
  (let ((floor (physical-store-floor-lsn store))
        (selection (physical-store-selection store))
        (root (physical-store-retained-root store))
        (scan-received (physical-make-received-anchor-scanner store limit-function))
        (scan-retained nil) (read-retained nil))
    (labels ((scan (visitor batch-start)
               (flet ((visit (record)
                        (when (> (wal-record-end record) (funcall limit-function))
                          (return-from scan nil))
                        (unless (eq :permitted (physical-recovery-policy-record-disposition store record policy))
                          (error "WAL page predecessor crosses physical replay policy"))
                        (physical-policy-check-record-owner (wal-record-start record) (wal-record-end record)
                                                            timeline history)
                        (funcall visitor record)))
                 (if (< batch-start floor)
                     (progn
                       (unless scan-retained
                         (multiple-value-setq (scan-retained read-retained) (physical-make-retained-anchors store)))
                       (funcall scan-retained #'visit batch-start))
                     (funcall scan-received #'visit batch-start))))
             (read-page (start end crc buffer)
               (physical-policy-check-record-owner start end timeline history)
               (if (< start floor)
                   (funcall read-retained start end crc buffer)
                   (with-open-file (stream (physical-store-segment-path
                                            store (floor start +wal-segment-size+) timeline)
                                           :element-type '(unsigned-byte 8))
                     (wal-read-primary-page-receipt stream start end crc buffer)))))
      (let ((reader (wal-make-completed-page-anchor-reader #'scan :read-exact-record #'read-page
                                                                  :replay-limit limit-function)))
        (lambda (batch-start start end node fork block)
          (unless (and (eq store *physical-receive-store*)
                       (= floor (physical-store-floor-lsn store))
                       (eql root (physical-store-retained-root store))
                       (eq selection (physical-store-selection store))
                       (= timeline (physical-recovery-replay-timeline))
                       (<= (physical-store-base-lsn store) batch-start)
                       (< batch-start start end)
                       (<= end (funcall limit-function) (physical-store-flushed-lsn store)))
            (error "WAL page predecessor is outside authorized physical replay"))
          (funcall reader batch-start start end node fork block))))))
