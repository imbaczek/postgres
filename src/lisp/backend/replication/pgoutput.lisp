;;;; pgoutput v1 relation, tuple and transaction encoders.

(in-package #:pg)

(defparameter +logical-replication-types+
  '(:bool :uuid :int2 :int4 :int8 :varchar :text :bytea :json :jsonb :numeric :float4 :float8
    :date :time :timestamp :timestamptz :interval :timetz :bytea-array :json-array :jsonb-array
    :bool-array :int2-array :int4-array :int8-array :text-array :varchar-array :uuid-array)
  "SQL types supported by the pgoutput row encoder.")

(defun pgoutput-type-oid (type)
  (unless (member type +logical-replication-types+)
    (error "unsupported pgoutput type ~a" type))
  (type-oid type))

(defun pgoutput-commit-fields (transaction protocol)
  "Return the final LSN and timestamp advertised by both Begin and Commit.
Standard pgoutput reports the commit record start and source timestamp. The
private protocol uses the end of the record and a zero timestamp."
  (ecase protocol
    (:standard (values (logical-transaction-commit-record-lsn transaction)
                       (logical-transaction-commit-timestamp transaction)))
    (:native (values (logical-transaction-commit-lsn transaction) 0))))

(defun pgoutput-build-begin (transaction protocol)
  "Encode the fixed fields in logicalrep_write_begin order."
  (multiple-value-bind (lsn timestamp) (pgoutput-commit-fields transaction protocol)
    (let ((payload (make-array 21 :element-type '(unsigned-byte 8))))
      (setf (aref payload 0) (char-code #\B))
      (store-wire-u64 payload 1 (checked-replication-u64 lsn))
      (store-wire-u64 payload 9 (ldb (byte 64 0) timestamp))
      (store-wire-u32 payload 17 (ldb (byte 32 0) (logical-transaction-xid transaction)))
      payload)))

(defun pgoutput-build-commit (transaction protocol)
  "Encode the flags, commit position, transaction end and timestamp."
  (multiple-value-bind (lsn timestamp) (pgoutput-commit-fields transaction protocol)
    (let ((payload (make-array 26 :element-type '(unsigned-byte 8))))
      (setf (aref payload 0) (char-code #\C)
            (aref payload 1) 0)
      (store-wire-u64 payload 2 (checked-replication-u64 lsn))
      (store-wire-u64 payload 10 (checked-replication-u64 (logical-transaction-commit-lsn transaction)))
      (store-wire-u64 payload 18 (ldb (byte 64 0) timestamp))
      payload)))

(defun pgoutput-build-relation (change)
  ;; pgoutput.c sends Relation before row changes; KEY flags follow the selected
  ;; unique replica identity captured with each immutable WAL row image.
  (let ((payload (make-payload))
        (columns (logical-change-columns change))
        (key-attnums (logical-change-key-attnums change)))
    (payload-push-byte payload (char-code #\R))
    (payload-push-u32 payload (logical-change-relation-oid change))
    (payload-push-cstring payload "public")
    (payload-push-cstring payload (logical-change-relation-name change))
    (payload-push-byte payload (char-code #\d))
    (payload-push-u16 payload (length columns))
    (dolist (column columns)
      (payload-push-byte
       payload (if (member (getf column :attnum) key-attnums :test #'=) 1 0))
      (payload-push-cstring payload (getf column :name))
      (payload-push-u32 payload (pgoutput-type-oid (getf column :type)))
      (payload-push-u32 payload (logand (getf column :typmod) #xFFFFFFFF)))
    payload))

(defun pgoutput-value-text (value type)
  "Format pgoutput text values; bytea uses lowercase hex, and NULL has no text."
  (if (eq value +null+)
      nil
      (case type
        ((:int2 :int4 :int8) (format nil "~d" value))
        ((:varchar :text :json) value)
        (:bytea (sql-bytea-output value))
        (:jsonb (sql-jsonb-output value))
        ((:bytea-array :json-array :jsonb-array :bool-array :int2-array :int4-array :int8-array
                       :text-array :varchar-array :uuid-array) (sql-array-output value))
        (:numeric (sql-numeric-output value))
        (:date (sql-date-output value))
        (:time (sql-time-output value))
        (:interval (sql-interval-output value))
        (:bool (if value "t" "f"))
        (:uuid (sql-uuid-output value))
        (:timetz (sql-timetz-output value))
        (:timestamp (sql-timestamp-output value nil))
        (:timestamptz (sql-timestamp-output value t))
        ((:float4 :float8) (sql-float-output value type))
        (otherwise (error "unsupported pgoutput value type ~a" type)))))

(defun pgoutput-emit-u16 (sink value)
  (unless (typep value '(unsigned-byte 16)) (error "pgoutput u16 is out of range"))
  (when sink
    (funcall sink (ldb (byte 8 8) value))
    (funcall sink (ldb (byte 8 0) value)))
  2)

(defun pgoutput-emit-u32 (sink value)
  (unless (typep value '(unsigned-byte 32)) (error "pgoutput u32 is out of range"))
  (when sink
    (funcall sink (ldb (byte 8 24) value))
    (funcall sink (ldb (byte 8 16) value))
    (funcall sink (ldb (byte 8 8) value))
    (funcall sink (ldb (byte 8 0) value)))
  4)

(defun pgoutput-emit-string (sink string)
  (loop for start from 0 below (length string) by 4096
        for end = (min (length string) (+ start 4096))
        do (funcall sink (sb-ext:string-to-octets string :external-format :utf-8 :start start :end end)))
  (values))

(defun pgoutput-emit-bytea-hex (sink bytes)
  "Emit owned blocks of at most 64 KiB, excluding the field's hex prefix."
  (declare (type (vector (unsigned-byte 8)) bytes))
  (loop for start fixnum from 0 below (length bytes) by 32768
        for end fixnum = (min (length bytes) (+ start 32768))
        for hex = (make-array (* 2 (- end start)) :element-type '(unsigned-byte 8))
        do (fill-sql-bytea-hex-span bytes start end hex 0)
           (funcall sink hex)))

(defun pgoutput-emit-bytea (sink value binary-p)
  "Write a length and a resident or leased bytea. Return the payload size.
A sizing pass must visit every leased block to validate its checksum."
  (let* ((slice-p (logical-event-slice-p value))
         (length (if slice-p
                     (progn
                       (unless (eq (logical-event-slice-type value) :bytea)
                         (error "logical event slice type mismatch"))
                       (logical-event-slice-length value))
                     (progn (check-type value (vector (unsigned-byte 8))) (length value))))
         (size (if binary-p length (+ 2 (* 2 length)))))
    (pgoutput-emit-u32 sink size)
    (when (and sink (not binary-p))
      (funcall sink (char-code #\\))
      (funcall sink (char-code #\x)))
    (cond (slice-p
           (logical-event-slice-visit
            value (cond ((null sink) #'identity)
                        (binary-p sink)
                        (t (lambda (bytes) (pgoutput-emit-bytea-hex sink bytes))))))
          ((null sink))
          (binary-p
           (loop for start from 0 below length by 65536
                 do (funcall sink (subseq value start (min length (+ start 65536))))))
          (t (pgoutput-emit-bytea-hex sink value)))
    size))

(defun pgoutput-emit-text-value (sink value type &optional reject-nul-p)
  "Write one length-prefixed text field and return its payload length.
NIL SINK skips conversion to bytes. Admission rejects NULs before Bind."
  (cond ((eq type :bytea) (pgoutput-emit-bytea sink value nil))
        ((logical-event-slice-p value)
         (unless (eq type (logical-event-slice-type value))
           (error "logical event slice type mismatch"))
         (let ((size (logical-event-slice-length value)))
           (pgoutput-emit-u32 sink size)
           (logical-event-slice-visit value (or sink #'identity))
           size))
        ((member type '(:int2 :int4 :int8))
         (check-for-interrupts)
         (let ((size (wire-integer-size value)))
           (pgoutput-emit-u32 sink size)
           (when sink
             (let ((bytes (make-array size :element-type '(unsigned-byte 8))))
               (store-wire-integer value bytes size)
               (funcall sink bytes)))
           size))
        ((eq type :jsonb) (write-length-prefixed-jsonb value sink #'pgoutput-emit-u32))
        (t
         (let ((text (pgoutput-value-text value type)))
           (unless (stringp text) (error "invalid pgoutput text value"))
           (when (and reject-nul-p (find (code-char 0) text))
             (error "logical value contains a zero byte"))
           (let ((size (interruptible-utf8-size text)))
             (pgoutput-emit-u32 sink size)
             (when sink (pgoutput-emit-string sink text))
             size)))))

(defvar *pgoutput-binary-bytea* nil
  "Emit bytea in pgoutput binary format for the negotiated stream.")

(defun pgoutput-emit-tuple (sink columns values &optional key-attnums unchanged-allowed-p)
  "Visit each column in wire order. Every column has a one-byte marker.
Only non-null, changed fields also carry a four-byte length and payload."
  (declare (type (or null vector) values) (type list columns)
           (optimize (speed 3) (safety 1)))
  (unless (= (length values) (length columns))
    (error "logical row image no longer matches its relation schema"))
  (let ((size (pgoutput-emit-u16 sink (length columns))))
    (declare (type fixnum size))
    (dolist (column columns size)
      (let* ((attnum (the fixnum (getf column :attnum)))
             (type (getf column :type))
             (value (if (or (null key-attnums) (member attnum key-attnums))
                        (aref values (1- attnum)) +null+)))
        (incf size)
        (cond ((eq value +logical-unchanged-toast+)
               (unless unchanged-allowed-p (error "invalid unchanged TOAST marker in pgoutput tuple"))
               (when sink (funcall sink (char-code #\u))))
              ((eq value +null+) (when sink (funcall sink (char-code #\n))))
              ((and *pgoutput-binary-bytea* (eq type :bytea))
               (when sink (funcall sink (char-code #\b)))
               (incf size (the fixnum (+ 4 (pgoutput-emit-bytea sink value t)))))
              (t
               (when sink (funcall sink (char-code #\t)))
               (incf size (the fixnum (+ 4 (pgoutput-emit-text-value sink value type))))))))))

(defun pgoutput-emit-row-change (change sink)
  "Emit and measure a negotiated row. With NIL SINK only validate and count."
  (logical-validate-unchanged-toast change)
  (let* ((keys (logical-change-key-attnums change))
         (columns (logical-change-columns change))
         (kind (logical-change-kind change))
         (old (logical-change-old-values change))
         (tag (case kind
                (:insert #\I) (:update #\U) (:delete #\D)
                (otherwise (error "unsupported logical change kind")))))
    (when sink (funcall sink (char-code tag)))
    (let ((size (1+ (pgoutput-emit-u32 sink (logical-change-relation-oid change)))))
      (when (or (eq kind :delete) (and (eq kind :update) old))
        (when sink (funcall sink (char-code (if keys #\K #\O))))
        (incf size (1+ (pgoutput-emit-tuple sink columns old keys))))
      (unless (eq kind :delete)
        (when sink (funcall sink (char-code #\N)))
        (incf size (1+ (pgoutput-emit-tuple sink columns (logical-change-new-values change)
                                            nil (eq kind :update)))))
      size)))

(defun pgoutput-row-change-size (change)
  "Validate and measure the row before its frame header is emitted."
  (let ((size (pgoutput-emit-row-change change nil)))
    (unless (<= (+ 4 25 size) #x7fffffff)
      (error "pgoutput row frame exceeds the protocol length limit"))
    size))

(defun pgoutput-message-prefix (change)
  (case (logical-change-kind change)
    (:truncate "pg_lisp/truncate")
    (:transaction-ddl "pg_lisp/transaction-ddl")
    (:ddl "pg_lisp/ddl")
    (:sequence-state "pg_lisp/sequence-state")
    (:progress "pg_lisp/progress")
    (otherwise (error "logical change kind has no Message prefix"))))

(defun pgoutput-build-truncate (relation-oids)
  "Encode a plain nonstreamed TRUNCATE as logicalrep_write_truncate does."
  (let ((payload (make-payload)))
    (payload-push-byte payload (char-code #\T))
    (payload-push-u32 payload (length relation-oids))
    (payload-push-byte payload 0) ; neither CASCADE nor RESTART IDENTITY
    (dolist (oid relation-oids)
      (payload-push-u32 payload oid))
    payload))

(defun pgoutput-build-message (change transaction)
  ;; pgoutput_message() passes InvalidTransactionId outside streamed blocks.
  ;; An ordinary transactional Message has flags first, even with protocol v2.
  ;; See src/backend/replication/logical/proto.c:logicalrep_write_message.
  (let* ((payload (make-payload))
         (transactional-p (plusp (logical-transaction-xid transaction)))
         (content (string->bytes (logical-change-event-payload change)))
         (prefix (pgoutput-message-prefix change)))
    (payload-push-byte payload (char-code #\M))
    (payload-push-byte payload (if transactional-p 1 0))
    (replication-push-u64 payload (logical-transaction-commit-lsn transaction))
    (payload-push-cstring payload prefix)
    (payload-push-u32 payload (length content))
    (payload-push payload content)))

(defun pgoutput-build-safe-progress-message (lsn)
  "Encode a publisher-verified scan frontier as a nontransactional Message.

This private prefix distinguishes scanned-safe progress from the standard
keepalive's WAL-end field, which may include changes not yet applied."
  (pgoutput-build-message
   (make-logical-change :kind :progress :event-payload "")
   (make-logical-transaction :xid 0 :commit-lsn lsn)))
