;;;; Run the subscription and receive replication frames for both modes.

(in-package #:pg)

(defun logical-read-copy-data (runtime cursor)
  (let ((kind (code-char (logical-wire-byte cursor))))
    (case kind
      (#\w
       ;; WAL start, end and send timestamp precede the encoded operation.
       (logical-wire-uint cursor 8)
       (logical-wire-uint cursor 8)
       (logical-wire-uint cursor 8)
       (logical-wire-operation runtime cursor))
      (#\k
       (let ((wal-end (logical-wire-uint cursor 8)))
         (logical-wire-uint cursor 8)
         (logical-wire-byte cursor)
         (list #\k wal-end)))
      (otherwise (error "unexpected replication CopyData message ~s" kind)))))

(defun logical-read-stream-operation (runtime source)
  "Apply only a complete frame. Keep the field owner live through apply."
  (let ((*logical-wire-field-owner* (make-logical-wire-field-owner)))
    (unwind-protect
         (let ((operation
                 (with-pg-client-input-frame (type cursor source)
                   (case type
                     (#\E (error (pg-client-error-from-payload
                                  (logical-wire-octets cursor (logical-wire-cursor-remaining cursor)))))
                     (#\d (logical-read-copy-data runtime cursor))
                     (otherwise (error "unexpected CopyBoth frontend response ~s" type))))))
           (when (and (logical-subscription-runtime-publication-monitor runtime)
                      (member (first operation) '(#\C #\k)))
             (logical-standard-check-live-publication runtime))
           (if (char= (first operation) #\k)
               (logical-progress-keepalive runtime (second operation))
               (logical-pgoutput-apply-operation runtime operation)))
      (close-logical-wire-field-owner *logical-wire-field-owner*))))

(defun logical-read-native-slot-plugin (options)
  "Select START capabilities from the publisher's durable slot identity."
  (with-pg-client (source (logical-startup-source-client options))
    (let* ((rows (pg-client-query
                  source (format nil "SELECT plugin FROM pg_catalog.pg_replication_slots WHERE slot_name = ~a"
                                 (logical-sql-literal (logical-subscription-options-slot-name options)))))
           (plugin (and (= (length rows) 1) (aref (first rows) 0))))
      (unless (wal-native-slot-plugin-p plugin)
        (error "publisher has no matching native logical slot"))
      plugin)))

(defun logical-consume-stream (runtime source marker)
  ;; The first feedback is the copy boundary or the target's durable
  ;; restart marker. walsender.c validates it before entering its loop.
  (pg-client-send-standby-status source marker)
  (format *error-output* "pg-lisp-subscribe: streaming from ~a~%"
          (wal-format-lsn marker))
  (finish-output *error-output*)
  (loop (logical-read-stream-operation runtime source)))

(defun logical-run-stream (options target marker)
  (with-pg-client (source (logical-startup-replication-client options))
    (let ((runtime
            (make-logical-subscription-runtime
             :options options :target target :source-client source :current-lsn marker)))
      (if (eq (logical-subscription-options-mode options) :standard)
          (with-pg-client (monitor (logical-startup-source-client options))
            (logical-standard-validate-resume-slot options marker monitor)
            (setf (logical-subscription-runtime-publication-monitor runtime) monitor)
            (pg-client-start-replication source (logical-standard-start-command options marker))
            (logical-consume-stream runtime source marker))
          (let ((transactional-ddl-p
                  (wal-transactional-ddl-slot-plugin-p (logical-read-native-slot-plugin options))))
            (when transactional-ddl-p (logical-require-transactional-ddl target))
            (pg-client-start-replication
             source
             (format nil "START_REPLICATION SLOT ~a LOGICAL ~a (proto_version '2'~a~a)"
                     (logical-subscription-options-slot-name options)
                     (wal-format-lsn marker)
                     (if (logical-subscription-options-binary-bytea-p options)
                         ", binary_bytea 'true'" "")
                     (if transactional-ddl-p ", transactional_ddl 'true'" "")))
            (setf (logical-subscription-runtime-transactional-ddl-p runtime) transactional-ddl-p)
            (logical-consume-stream runtime source marker))))))
