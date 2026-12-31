;;;; Run the subscription and receive replication frames for both modes.

(in-package #:pg)

(defun logical-read-stream-operation (runtime source)
  "Read one complete replication frame before applying its decoded operation."
  (let ((stream (pg-client-stream source)) (complete nil)
                                           (*logical-wire-field-owner* (make-logical-wire-field-owner)))
    (unwind-protect
         (let* ((type (read-byte stream nil nil))
                (header (make-logical-wire-cursor :stream stream :remaining 4))
                (length (logical-wire-uint header 4)))
           (unless (<= 4 length +max-query-message-size+)
             (error "invalid replication frame length"))
           (when (eql type (char-code #\E))
             (let ((cursor (make-logical-wire-cursor :stream stream :remaining (- length 4))))
               (error (pg-client-error-from-payload
                       (logical-wire-octets cursor (logical-wire-cursor-remaining cursor))))))
           (unless (and type (= type (char-code #\d)))
             (error "unexpected CopyBoth frontend response ~s" (and type (code-char type))))
           (let* ((cursor (make-logical-wire-cursor :stream stream :remaining (- length 4)))
                  (kind (code-char (logical-wire-byte cursor)))
                  (operation
                    (case kind
                      (#\w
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
             (unless (zerop (logical-wire-cursor-remaining cursor))
               (error "replication frame has trailing bytes"))
             (setf complete t)
             (if (char= (first operation) #\k)
                 (logical-progress-keepalive runtime (second operation))
                 (logical-pgoutput-apply-operation runtime operation))))
      (sb-sys:without-interrupts
        (unwind-protect
             (close-logical-wire-field-owner *logical-wire-field-owner*)
          (unless complete (pg-client-close source)))))))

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

(defun logical-run-stream (options target marker)
  (with-pg-client (source (logical-startup-replication-client options))
    (let ((runtime
            (make-logical-subscription-runtime
             :options options :target target :current-lsn marker)))
      (setf (logical-subscription-runtime-source-client runtime) source)
      (when (eq (logical-subscription-options-mode options) :standard)
        (logical-standard-validate-resume-slot options marker))
      (if (eq (logical-subscription-options-mode options) :standard)
          (pg-client-start-replication source (logical-standard-start-command options marker))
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
            (setf (logical-subscription-runtime-transactional-ddl-p runtime) transactional-ddl-p)))
      ;; The first feedback is the copy boundary or the target's durable
      ;; restart marker; walsender.c validates it before entering its loop.
      (pg-client-send-standby-status source marker)
      (format *error-output* "pg-lisp-subscribe: streaming from ~a~%"
              (wal-format-lsn marker))
      (finish-output *error-output*)
      (loop
        (logical-read-stream-operation runtime source))
      (values))))
