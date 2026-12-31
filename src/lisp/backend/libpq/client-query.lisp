;;;; Consume PostgreSQL responses and drive query and replication exchanges.

(in-package #:pg)

(defun pg-client-read-column-description (payload)
  (when (< (length payload) 2)
    (error "truncated RowDescription count"))
  (with-wire-octets (bytes payload)
    (declare (inline bytes-to-u16 bytes-to-u32 read-wire-cstring))
    (let ((position 2)
          (count (bytes-to-u16 bytes 0))
          (columns '()))
      (declare (type fixnum position))
      (dotimes (i count)
        (multiple-value-bind (name next) (read-wire-cstring bytes position :compact-ascii-p t)
          ;; table, attribute, type, length, typmod, format
          (setf position (+ next 18))
          (when (> position (length bytes))
            (error "truncated RowDescription column"))
          (let ((type-oid (bytes-to-u32 bytes (+ next 6)))
                (typmod (signed-word-value (bytes-to-u32 bytes (+ next 12)) 32))
                (format (bytes-to-u16 bytes (+ next 16))))
            (unless (or (= format 0) (and (= format 1) (= type-oid 17)))
              (error "unsupported RowDescription format"))
            (push (make-pg-client-column :name name :type-oid type-oid
                                         :typmod typmod :format format)
                  columns))))
      (unless (= position (length bytes))
        (error "RowDescription has trailing bytes"))
      (nreverse columns))))

(defun pg-client-read-frame-header (cursor)
  "Set the cursor's remaining budget to the declared payload length."
  (let ((type (read-byte (logical-wire-cursor-stream cursor) nil nil)))
    (unless type (error "PostgreSQL connection ended during a message"))
    (let ((length (logical-wire-uint cursor 4)))
      (unless (<= 4 length +max-query-message-size+)
        (error "invalid PostgreSQL message length"))
      (setf (logical-wire-cursor-remaining cursor) (- length 4)))
    (code-char type)))

(defmacro with-pg-client-input-frame ((type cursor client) &body body)
  "Decode exactly one backend message. CURSOR is borrowed until BODY returns."
  (let ((stream (gensym "STREAM-")))
    `(with-pg-client-io (,stream ,client)
       (let* ((,cursor (make-logical-wire-cursor :stream ,stream :remaining 4))
              (,type (pg-client-read-frame-header ,cursor)))
         (declare (dynamic-extent ,cursor))
         (multiple-value-prog1 (progn ,@body)
           (unless (zerop (logical-wire-cursor-remaining ,cursor))
             (error "PostgreSQL frame has trailing bytes")))))))

(defun pg-client-decode-data-row (cursor columns owner)
  "Decode a buffered or streamed DataRow. Only OWNER may retain spilled values."
  (let ((count (logical-wire-uint cursor 2)))
    (unless (= count (length columns))
      (error "DataRow width does not match RowDescription"))
    (let ((row (make-array count)))
      (loop for index from 0 for column in columns
            for size = (logical-wire-uint cursor 4)
            do (setf (aref row index)
                     (cond ((= size #xffffffff) nil)
                           ((> size (logical-wire-cursor-remaining cursor))
                            (error "truncated DataRow value"))
                           ((= (pg-client-column-format column) 1)
                            (logical-wire-received-binary-bytea cursor size owner))
                           (t (logical-wire-received-field cursor size owner)))))
      row)))

(defun pg-client-read-data-row (payload columns)
  (let ((cursor (make-logical-wire-cursor :bytes payload :remaining (length payload))))
    (declare (dynamic-extent cursor))
    (prog1 (pg-client-decode-data-row cursor columns nil)
      (unless (zerop (logical-wire-cursor-remaining cursor))
        (error "DataRow has trailing bytes")))))

(defun pg-client-streamed-query-frame (client columns &optional field-owner)
  "Read a complete query frame, decoding DataRow fields without a frame copy."
  (with-pg-client-input-frame (type cursor client)
    (if (char= type #\D)
        (progn
          (unless columns (error "DataRow arrived without RowDescription"))
          (values type (pg-client-decode-data-row cursor columns field-owner) t))
        (values type (logical-wire-octets cursor (logical-wire-cursor-remaining cursor)) nil))))

(defun pg-client-query (client query &key on-row on-row-with-owner field-budget)
  "Send one simple query and return ROWS, COLUMNS, and the completion tag.

ON-ROW receives each streamed row. ON-ROW-WITH-OWNER receives a row, columns,
and its temporary field owner; returning :RETAIN transfers that owner's lifetime
to the callback. Otherwise the owner expires as soon as the callback returns."
  (when (and on-row on-row-with-owner)
    (error "only one row callback may be supplied"))
  (cond ((pg-client-bound-query-p query) (pg-client-send-bound-query client query))
        ((pg-client-query-plan-p query) (pg-client-send-query-plan client query))
        (t (pg-client-send-query client query)))
  (let ((columns nil) (rows '()) (tag nil) (server-error nil))
    (loop
      (let ((owner (and on-row-with-owner (if field-budget
                                              (make-logical-wire-field-owner :budget field-budget)
                                              (make-logical-wire-field-owner))))
            (transferred nil))
        (sb-sys:without-interrupts
          (unwind-protect
               (sb-sys:with-local-interrupts
                 (multiple-value-bind (type payload decoded-p)
                     (if (or on-row on-row-with-owner)
                         (pg-client-streamed-query-frame client columns owner)
                         (pg-client-frame (pg-client-stream client)))
                   (case type
                     (#\T (setf columns (pg-client-read-column-description payload)))
                     (#\D
                      (unless columns (error "DataRow arrived without RowDescription"))
                      (let ((row (if decoded-p payload (pg-client-read-data-row payload columns))))
                        (cond
                          (on-row-with-owner
                           (when (eq :retain (funcall on-row-with-owner row columns owner))
                             (setf transferred t)))
                          (on-row (funcall on-row row columns))
                          (t (push row rows)))))
                     (#\C
                      (multiple-value-bind (value end) (read-wire-cstring payload 0)
                        (declare (ignore end))
                        (setf tag value)))
                     (#\E (setf server-error (pg-client-error-from-payload payload)))
                     ((#\N #\S #\1 #\2 #\3) nil)
                     (#\Z
                      (when server-error (error server-error))
                      (return-from pg-client-query (values (nreverse rows) columns tag)))
                     (otherwise (error "unexpected simple-query response ~s" type)))))
            (unless transferred (close-logical-wire-field-owner owner))))))))

(defun pg-client-start-replication (client query)
  (pg-client-send-query client query)
  (loop
    (multiple-value-bind (type payload) (pg-client-frame (pg-client-stream client))
      (case type
        (#\W
         (unless (equalp payload #(0 0 0))
           (error "unsupported CopyBothResponse format"))
         (return))
        (#\E (error (pg-client-error-from-payload payload)))
        (#\N nil)
        (#\Z (error "replication command ended without CopyBothResponse"))
        (otherwise (error "unexpected replication startup response ~s" type))))))

(defun pg-client-replication-frame (client)
  (pg-client-frame (pg-client-stream client)))

(defun pg-client-push-u64 (payload value)
  (unless (typep value '(unsigned-byte 64))
    (error "PostgreSQL client LSN is out of range"))
  (payload-push-u64 payload value))

(defun pg-client-send-standby-status (client lsn)
  (let ((payload (make-payload)))
    (payload-push-byte payload (char-code #\r))
    (pg-client-push-u64 payload lsn)
    (pg-client-push-u64 payload lsn)
    (pg-client-push-u64 payload lsn)
    (pg-client-push-u64 payload 0)
    (payload-push-byte payload 0)
    (write-message (pg-client-stream client) #\d payload)))
