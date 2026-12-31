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
        ((:int2 :int4 :int8) (princ-to-string value))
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
  (funcall sink (ldb (byte 8 8) value))
  (funcall sink (ldb (byte 8 0) value)))

(defun pgoutput-emit-u32 (sink value)
  (unless (typep value '(unsigned-byte 32)) (error "pgoutput u32 is out of range"))
  (loop for shift in '(24 16 8 0) do (funcall sink (ldb (byte 8 shift) value))))

(defun pgoutput-string-utf8-size (string)
  "Count UTF-8 bytes in bounded chunks, checking interrupts per chunk.
Invalid scalars fall back to the encoder and retain its error behavior."
  (loop for start from 0 below (length string) by 4096
        for end = (min (length string) (+ start 4096))
        do (check-for-interrupts)
        sum (or (and (stringp string) (%string-span-utf8-size string start end))
                (length (sb-ext:string-to-octets string :external-format :utf-8
                                                        :start start :end end)))))

(defun pgoutput-emit-string (sink string)
  (loop for start from 0 below (length string) by 4096
        for end = (min (length string) (+ start 4096))
        do (funcall sink (sb-ext:string-to-octets string :external-format :utf-8 :start start :end end)))
  (values))

(defun pgoutput-emit-event-slice (sink slice type)
  (unless (eq type (logical-event-slice-type slice))
    (error "logical event slice type mismatch"))
  (let ((length (logical-event-slice-length slice)))
    (if (eq type :bytea)
        (let ((digits #(48 49 50 51 52 53 54 55 56 57 97 98 99 100 101 102)))
          (pgoutput-emit-u32 sink (+ 2 (* 2 length)))
          (funcall sink 92)
          (funcall sink 120)
          (logical-event-slice-visit
           slice
           (lambda (bytes)
             (let ((hex (make-array (* 2 (length bytes)) :element-type '(unsigned-byte 8))))
               (loop for byte across bytes for offset from 0 by 2
                     do (setf (aref hex offset) (aref digits (ash byte -4))
                              (aref hex (1+ offset)) (aref digits (logand byte 15))))
               (funcall sink hex)))))
        (progn
          (pgoutput-emit-u32 sink length)
          (logical-event-slice-visit slice sink))))
  (values))

(defun pgoutput-emit-text-value (sink value type)
  "Write one pgoutput text field without constructing its full encoded text."
  (when (logical-event-slice-p value)
    (return-from pgoutput-emit-text-value (pgoutput-emit-event-slice sink value type)))
  (case type
    (:bytea
     (check-type value (vector (unsigned-byte 8)))
     (let ((length (+ 2 (* 2 (length value))))
           (digits #(48 49 50 51 52 53 54 55 56 57 97 98 99 100 101 102))
           (buffer (make-array 65536 :element-type '(unsigned-byte 8))))
       (pgoutput-emit-u32 sink length)
       (funcall sink 92) (funcall sink 120)
       (loop for start from 0 below (length value) by 32768
             for end = (min (length value) (+ start 32768))
             do (loop for i from start below end for offset from 0 by 2
                      for byte = (aref value i)
                      do (setf (aref buffer offset) (aref digits (ash byte -4))
                               (aref buffer (1+ offset)) (aref digits (logand byte 15))))
                (funcall sink (subseq buffer 0 (* 2 (- end start)))))))
    (:jsonb (write-length-prefixed-jsonb value sink #'pgoutput-emit-u32))
    (otherwise
     (let ((text (pgoutput-value-text value type)))
       (unless (stringp text) (error "invalid pgoutput text value"))
       (pgoutput-emit-u32 sink (pgoutput-string-utf8-size text))
       (pgoutput-emit-string sink text))))
  (values))

(defvar *pgoutput-binary-bytea* nil
  "Emit bytea in pgoutput binary format for the negotiated stream.")

(defun pgoutput-emit-binary-bytea (sink value)
  "Emit a bytea length and raw octets from a value or scoped event slice."
  (if (logical-event-slice-p value)
      (progn
        (unless (eq (logical-event-slice-type value) :bytea)
          (error "logical event slice type mismatch"))
        (pgoutput-emit-u32 sink (logical-event-slice-length value))
        (logical-event-slice-visit value sink))
      (progn
        (check-type value (vector (unsigned-byte 8)))
        (pgoutput-emit-u32 sink (length value))
        (loop for start from 0 below (length value) by 65536
              do (funcall sink (subseq value start (min (length value) (+ start 65536)))))))
  (values))

(defun pgoutput-emit-tuple (sink columns values &optional key-attnums unchanged-allowed-p)
  (unless (= (length values) (length columns))
    (error "logical row image no longer matches its relation schema"))
  (pgoutput-emit-u16 sink (length columns))
  (dolist (column columns)
    (let* ((attnum (getf column :attnum))
           (value (if (or (null key-attnums) (member attnum key-attnums))
                      (aref values (1- attnum)) +null+)))
      (cond ((eq value +logical-unchanged-toast+)
             (unless unchanged-allowed-p (error "invalid unchanged TOAST marker in pgoutput tuple"))
             (funcall sink (char-code #\u)))
            ((eq value +null+) (funcall sink (char-code #\n)))
            ((and *pgoutput-binary-bytea* (eq (getf column :type) :bytea))
             (funcall sink (char-code #\b))
             (pgoutput-emit-binary-bytea sink value))
            (t (funcall sink (char-code #\t))
               (pgoutput-emit-text-value sink value (getf column :type))))))
  (values))

(defun pgoutput-emit-row-change (change sink)
  "Emit a pgoutput row in the stream's negotiated format."
  (logical-validate-unchanged-toast change)
  (let ((keys (logical-change-key-attnums change))
        (columns (logical-change-columns change)))
    (case (logical-change-kind change)
      (:insert
       (funcall sink (char-code #\I))
       (pgoutput-emit-u32 sink (logical-change-relation-oid change))
       (funcall sink (char-code #\N))
       (pgoutput-emit-tuple sink columns (logical-change-new-values change)))
      (:update
       (funcall sink (char-code #\U))
       (pgoutput-emit-u32 sink (logical-change-relation-oid change))
       (when (logical-change-old-values change)
         (funcall sink (char-code (if keys #\K #\O)))
         (pgoutput-emit-tuple sink columns (logical-change-old-values change) keys))
       (funcall sink (char-code #\N))
       (pgoutput-emit-tuple sink columns (logical-change-new-values change) nil t))
      (:delete
       (funcall sink (char-code #\D))
       (pgoutput-emit-u32 sink (logical-change-relation-oid change))
       (funcall sink (char-code (if keys #\K #\O)))
       (pgoutput-emit-tuple sink columns (logical-change-old-values change) keys))
      (otherwise (error "unsupported logical change kind"))))
  (values))

(defun pgoutput-row-change-size (change)
  "Validate and measure the row before its frame header is emitted."
  (let ((size 0))
    (pgoutput-emit-row-change
     change (lambda (part) (incf size (if (integerp part) 1 (length part)))))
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
