;;;; Scoped reader spools, event inspection and transaction replay.

(in-package #:pg)

(defstruct logical-reader-state
  database-oid batch-open-p xid chunk-count next-chunk fragment-batch
  (change-bytes 0) (changes '()) (transactions '()) spool catalog-p row-p catalog-prefix)

(defvar *logical-reader-spool-scope* nil)

(defun call-with-logical-reader-spools (function)
  "Own all slot-reader spools until FUNCTION returns or unwinds."
  (let ((*logical-reader-spool-scope* (list nil)))
    (unwind-protect (funcall function)
      (dolist (spool (car *logical-reader-spool-scope*))
        (close-logical-spool spool)))))

(defun logical-reader-owned-spool (state)
  (unless *logical-reader-spool-scope* (error "logical reader has no spool scope"))
  (or (logical-reader-state-spool state)
      (sb-sys:without-interrupts
        (let* ((*query-temp-file-limit-bytes* nil)
               (spool (make-logical-spool)))
          (setf (logical-reader-state-spool state) spool)
          (push spool (car *logical-reader-spool-scope*))
          spool))))

(defun logical-reader-store-validated-event (state change event)
  "Store original bytes after validating their complete decoded metadata."
  (when (= (logical-change-database-oid change) (logical-reader-state-database-oid state))
    (logical-spool-append (logical-reader-owned-spool state) event))
  (values))

(defun logical-reader-store-fragment-cursor (state cursor expected-crc)
  "Validate a completed event, then retain its original framed bytes when selected."
  (let ((size (logical-cursor-limit cursor)))
    (unless (zerop (logical-cursor-offset cursor))
      (error "logical fragment reader requires a rewound event"))
    (let ((*logical-validation-only* t))
      (multiple-value-bind (change schema-contract-p) (logical-decode-change-from-cursor cursor)
        (let ((kind (classify-logical-transaction-change change schema-contract-p)))
          (when (logical-cursor-stream cursor)
            (unless (file-position (logical-cursor-stream cursor) 0)
              (error "cannot rewind logical event spool")))
          (setf (logical-cursor-offset cursor) 0)
          (multiple-value-bind (sink metrics) (logical-encoding-sink size)
            (loop while (< (logical-cursor-offset cursor) size)
                  do (funcall sink (logical-read-octets cursor
                                                        (min 65536 (- size (logical-cursor-offset cursor))))))
            (multiple-value-bind (count checksum) (funcall metrics)
              (unless (and (= count size) (= checksum expected-crc))
                (error "logical event checksum mismatch"))))
          (setf (logical-reader-state-row-p state) t)
          (when (= (logical-change-database-oid change) (logical-reader-state-database-oid state))
            (when (logical-cursor-stream cursor)
              (unless (file-position (logical-cursor-stream cursor) 0)
                (error "cannot rewind logical event spool")))
            (setf (logical-cursor-offset cursor) 0)
            (logical-spool-append-cursor (logical-reader-owned-spool state) cursor expected-crc))
          kind)))))

(defun logical-reader-store-change (state change)
  (if *logical-reader-spool-scope*
      (when (= (logical-change-database-oid change) (logical-reader-state-database-oid state))
        (logical-spool-append-change (logical-reader-owned-spool state)
                                     change +max-logical-wal-event-bytes+))
      (progn
        (when (> (logical-reader-state-change-bytes state) +max-unscoped-logical-materialization-bytes+)
          (error "unscoped logical reader exceeds its materialization limit"))
        (setf (logical-reader-state-changes state)
              (nconc (logical-reader-state-changes state) (list change)))))
  (values))

(defun logical-transaction-map-changes (transaction function &key slices)
  "Visit each committed change while its owning reader scope is active."
  (if (logical-transaction-spool transaction)
      (logical-spool-map-event-cursors
       (logical-transaction-spool transaction)
       (lambda (cursor)
         (let* ((*logical-validation-only* nil)
                (lease (and slices (make-logical-event-lease
                                    :cursor cursor
                                    :start (if (logical-cursor-stream cursor)
                                               (file-position (logical-cursor-stream cursor))
                                               0))))
                (*logical-event-lease* lease))
           (declare (special *logical-validation-only*))
           (unwind-protect
                (let ((change (logical-decode-change-from-cursor cursor)))
                  (when lease
                    (logical-event-slice-visit
                     (make-logical-event-slice :lease lease :offset 0
                                               :length (logical-cursor-limit cursor)
                                               :checksum (logical-cursor-expected-crc cursor))
                     (lambda (bytes) (declare (ignore bytes)))))
                  (funcall function change))
             (when lease (setf (logical-event-lease-active-p lease) nil))))))
      (dolist (change (logical-transaction-changes transaction))
        (funcall function change)))
  (values))

(defun logical-transaction-map-send-changes (transaction function)
  (logical-transaction-map-changes transaction function :slices t))
