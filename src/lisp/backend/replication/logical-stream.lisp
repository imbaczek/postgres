;;;; logical.lisp -- transactional row-change records and slot reads.

(in-package #:pg)

(defconstant +max-logical-transaction-bytes+ (* 64 1024 1024))
(defconstant +max-logical-apply-headroom-bytes+ (* 1024 1024))
(defconstant +max-logical-wal-transaction-bytes+
  (+ +max-logical-transaction-bytes+ +max-logical-apply-headroom-bytes+))

;; These bounds apply to one encoded event; transaction spools are quota controlled.
(defconstant +max-logical-event-bytes+ (* 128 1024 1024))

(defconstant +max-logical-wal-event-bytes+ (+ +max-logical-event-bytes+ +max-logical-apply-headroom-bytes+))

(defconstant +max-unscoped-logical-materialization-bytes+ +max-logical-wal-transaction-bytes+)

(defconstant +max-logical-read-transactions+ 128)
(defconstant +max-logical-read-bytes+ (* 8 1024 1024))
(defconstant +max-logical-read-scan-bytes+ (* 16 1024 1024))
(defconstant +logical-change-chunk-header-size+ 12)

(declaim (ftype function call-with-logical-replication-slot))

(defvar *wal-logical-slot-read-progress* nil)

(defvar *wal-logical-slot-read-continuation* nil)

(defconstant +logical-unchanged-toast+ :logical-unchanged-toast
  "Internal row-codec marker for an unchanged external non-key value.")

(define-condition logical-transport-frame-overflow (simple-error) ())

(defstruct logical-change
  kind database-oid relation-oid relation-name columns key-attnums
  old-values new-values event-payload (publication-selection :unknown))

(defstruct logical-transaction
  xid commit-lsn commit-record-lsn commit-timestamp changes spool)

(defstruct logical-cursor
  "Bounded logical event reader over octets or a positioned binary stream.
Discard the cursor after a read error; the stream may have advanced."
  bytes stream size (offset 0) expected-crc)

(defstruct logical-event-lease cursor start (active-p t) (visiting-p nil))

(defstruct logical-event-slice lease offset length type checksum)

(defvar *logical-event-lease* nil)

(defun logical-event-slice-visit (slice function &key (check-crc t))
  "Visit a slice in bounded blocks while its event callback owns the cursor."
  (let* ((lease (logical-event-slice-lease slice))
         (cursor (logical-event-lease-cursor lease))
         (stream (logical-cursor-stream cursor))
         (offset (logical-event-slice-offset slice))
         (length (logical-event-slice-length slice))
         (saved (and stream (file-position stream)))
         (crc #xffffffff))
    (unless (and (logical-event-lease-active-p lease) (not (logical-event-lease-visiting-p lease))
                 (<= (+ offset length) (logical-cursor-limit cursor)))
      (error "logical event slice is expired or busy"))
    (sb-sys:without-interrupts
      (setf (logical-event-lease-visiting-p lease) t)
      (unwind-protect
           (sb-sys:with-local-interrupts
             (progn
               (when stream
                 (unless (and saved (file-position stream (+ (logical-event-lease-start lease) offset)))
                   (error "cannot seek logical event slice")))
               (loop for position from offset below (+ offset length) by 65536
                     for count = (min 65536 (- (+ offset length) position))
                     for bytes = (if stream
                                     (let ((buffer (make-array count :element-type '(unsigned-byte 8))))
                                       (unless (= (read-sequence buffer stream) count)
                                         (error "truncated logical event slice"))
                                       buffer)
                                     (subseq (logical-cursor-bytes cursor) position (+ position count)))
                     do (loop for byte across bytes
                              do (setf crc (logxor (ash crc -8)
                                                   (aref *wal-crc32-table*
                                                         (logand (logxor crc byte) #xff)))))
                        (funcall function bytes))
               (let ((checksum (logxor crc #xffffffff)))
                 (when (and check-crc (/= checksum (logical-event-slice-checksum slice)))
                   (error "logical event slice checksum mismatch"))
                 checksum)))
        (unwind-protect
             (when (and stream saved)
               (unless (file-position stream saved) (error "cannot restore logical event position")))
          (setf (logical-event-lease-visiting-p lease) nil))))))

(defun logical-make-event-slice (cursor length type)
  (let* ((offset (logical-cursor-offset cursor))
         (slice (make-logical-event-slice :lease *logical-event-lease*
                                          :offset offset :length length :type type)))
    (logical-cursor-require cursor length)
    (setf (logical-event-slice-checksum slice)
          (logical-event-slice-visit slice (lambda (bytes) (declare (ignore bytes))) :check-crc nil))
    (if (member type '(:text :varchar :json))
        (logical-validate-utf8 cursor length)
        (logical-skip-value-octets cursor length))
    (logical-event-slice-visit slice (lambda (bytes) (declare (ignore bytes))))
    slice))

(defstruct logical-reader-state
  database-oid batch-open-p xid chunk-count next-chunk fragment-batch
  (change-bytes 0) (changes '()) (transactions '()) spool catalog-p row-p catalog-prefix)

(defvar *logical-reader-spool-scope* nil)

(declaim (notinline logical-spool-bytes))

(declaim (special *query-temp-file-limit-bytes*))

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

(declaim (special *logical-validation-only*))

(defun classify-logical-transaction-change (change &optional schema-contract-p)
  "Report staged DDL, accepting only operations that may share an XID."
  (case (logical-change-kind change)
    ((:insert :update :delete :truncate) :row)
    (:transaction-ddl (if schema-contract-p :schema-contract :transaction-ddl))
    (otherwise (error "catalog event appears in a transactional row-change record"))))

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

(declaim (notinline logical-fragment-assembler-bytes logical-fragment-batch-p
                    logical-fragment-batch-xid logical-fragment-batch-count
                    logical-fragment-batch-next logical-fragment-batch-assembler))

(declaim (notinline logical-recovery-assembler-bytes))

(declaim (notinline logical-fragment-batch-validate-only))

(defmacro define-logical-type-codes (&rest entries)
  "Generate inverse codecs from one declaration of persistent schema type codes."
  (let ((types (mapcar #'first entries))
        (codes (mapcar #'second entries)))
    (unless (and (every #'keywordp types)
                 (every (lambda (code) (typep code '(integer 1 255))) codes)
                 (= (length entries) (length (remove-duplicates types)) (length (remove-duplicates codes))))
      (error "logical column type codes must have unique names and nonzero octets")))
  `(progn
     (defun logical-type-code (type)
       (case type
         ,@entries
         (otherwise (error "logical replication does not support type ~a" type))))
     (defun logical-type-from-code (code)
       (case code
         ,@(loop for (type code) in entries collect `(,code ,type))
         (otherwise (error "invalid logical column type code ~a" code))))))

(define-logical-type-codes
    (:int4 1) (:int8 2) (:varchar 3) (:numeric 4) (:int2 5)
  (:float4 6) (:float8 7) (:date 8) (:time 9) (:timestamp 10)
  (:timestamptz 11) (:interval 12) (:timetz 13) (:text 14) (:bytea 15)
  (:json 16) (:jsonb 17) (:bytea-array 18) (:json-array 19) (:jsonb-array 20)
  (:bool 21) (:uuid 22) (:bool-array 23) (:int2-array 24) (:int4-array 25)
  (:int8-array 26) (:text-array 27) (:varchar-array 28) (:uuid-array 29))

(defun logical-kind-code (kind)
  (case kind
    (:insert 1)
    (:update 2)
    (:delete 3)
    (:truncate 4)
    (:ddl 5)
    (:sequence-state 6)
    (:transaction-ddl 7)
    (otherwise (error "invalid logical row change kind ~a" kind))))

(defun logical-kind-from-code (code)
  (case code
    (1 :insert)
    (2 :update)
    (3 :delete)
    (4 :truncate)
    (5 :ddl)
    (6 :sequence-state)
    (7 :transaction-ddl)
    (otherwise (error "invalid logical row change code ~a" code))))

(defun logical-write-u8 (buffer value)
  (unless (and (integerp value) (<= 0 value #xFF))
    (error "logical WAL byte is out of range: ~a" value))
  (if (functionp buffer)
      (funcall buffer value)
      (vector-push-extend value buffer)))

(defun logical-write-u16 (buffer value)
  (unless (and (integerp value) (<= 0 value #xFFFF))
    (error "logical WAL 16-bit value is out of range: ~a" value))
  (dotimes (shift 2)
    (logical-write-u8 buffer (logand (ash value (* -8 shift)) #xFF))))

(defun logical-write-u32 (buffer value)
  (unless (and (integerp value) (<= 0 value #xFFFFFFFF))
    (error "logical WAL 32-bit value is out of range: ~a" value))
  (dotimes (shift 4)
    (logical-write-u8 buffer (logand (ash value (* -8 shift)) #xFF))))

(defun logical-write-u64 (buffer value)
  (unless (and (integerp value) (<= 0 value #xFFFFFFFFFFFFFFFF))
    (error "logical WAL 64-bit value is out of range: ~a" value))
  (dotimes (shift 8)
    (logical-write-u8 buffer (logand (ash value (* -8 shift)) #xFF))))

(defun logical-write-octets (buffer octets)
  (if (functionp buffer)
      (funcall buffer octets)
      (loop for byte across octets do (vector-push-extend byte buffer)))
  buffer)

(defun logical-write-string-u32 (buffer string)
  "Encode UTF-8 in bounded blocks, retaining the existing u32 byte length."
  (let ((size (loop for start from 0 below (length string) by 4096
                    for end = (min (length string) (+ start 4096))
                    sum (length (sb-ext:string-to-octets string :external-format :utf-8
                                                                :start start :end end)))))
    (logical-write-u32 buffer size)
    (loop for start from 0 below (length string) by 4096
          for end = (min (length string) (+ start 4096))
          do (logical-write-octets buffer
                                   (sb-ext:string-to-octets string :external-format :utf-8
                                                                   :start start :end end)))))

(defclass logical-utf8-output-stream (sb-gray:fundamental-character-output-stream)
  ((buffer :initarg :buffer :reader logical-utf8-buffer)
   (characters :initform (make-array 4096 :element-type 'character :fill-pointer 0)
               :reader logical-utf8-characters)
   (size :initform 0 :accessor logical-utf8-size)))

(defun logical-emit-utf8-span (stream string start end)
  "Count a bounded UTF-8 block after the sink accepts it."
  (let ((octets (sb-ext:string-to-octets string :start start :end end :external-format :utf-8))
        (buffer (logical-utf8-buffer stream)))
    (when buffer
      (logical-write-octets buffer octets))
    (incf (logical-utf8-size stream) (length octets))))

(defun logical-flush-utf8-output (stream)
  (let ((characters (logical-utf8-characters stream)))
    (unless (zerop (length characters))
      (logical-emit-utf8-span stream characters 0 (length characters))
      (setf (fill-pointer characters) 0))))

(defmethod sb-gray:stream-write-char ((stream logical-utf8-output-stream) character)
  (let ((characters (logical-utf8-characters stream)))
    (vector-push character characters)
    (when (= (length characters) (array-total-size characters))
      (logical-flush-utf8-output stream)))
  character)

(defmethod sb-gray:stream-write-string ((stream logical-utf8-output-stream) string
                                        &optional (start 0) end)
  ;; Subclasses can validate characters or check limits in STREAM-WRITE-CHAR.
  (unless (eq (class-of stream) (load-time-value (find-class 'logical-utf8-output-stream)))
    (return-from sb-gray:stream-write-string (call-next-method)))
  (let* ((end (or end (length string)))
         (characters (logical-utf8-characters stream))
         (capacity (array-total-size characters)))
    (loop while (< start end)
          do (let* ((used (fill-pointer characters))
                    (count (min (- capacity used) (- end start)))
                    (next (+ start count)))
               (if (and (zerop used) (= count capacity))
                   (logical-emit-utf8-span stream string start next)
                   (let ((filled (+ used count)))
                     (setf (fill-pointer characters) filled)
                     (replace characters string :start1 used :start2 start :end2 next)
                     (when (= filled capacity)
                       (logical-flush-utf8-output stream))))
               (setf start next))))
  string)

(defun logical-write-jsonb-u32 (buffer value)
  "Count canonical UTF-8 bytes, then emit them in bounded blocks."
  (let ((counter (make-instance 'logical-utf8-output-stream :buffer nil)))
    (sql-jsonb-write value counter)
    (logical-flush-utf8-output counter)
    (logical-write-u32 buffer (logical-utf8-size counter))
    (let ((writer (make-instance 'logical-utf8-output-stream :buffer buffer)))
      (sql-jsonb-write value writer)
      (logical-flush-utf8-output writer))))

(defun logical-array-value-tag (type)
  "Keep the existing array tags. New types share a tag and validate the payload OID."
  (case type
    (:bytea-array 19)
    (:json-array 20)
    (:jsonb-array 21)
    (otherwise (when (heap-varlena-array-element-type type) 24))))

(defun logical-write-value (buffer type value)
  "Encode a value; text, varchar and json share UTF-8 tag 3. Their schema codes
remain distinct. Bytea uses tag 15 followed by a u32 length and raw octets."
  (cond
    ((eq value +logical-unchanged-toast+) (logical-write-u8 buffer 18))
    ((eq value +null+)
     (logical-write-u8 buffer 0))
    ((eq type :uuid)
     (logical-write-u8 buffer 23)
     (logical-write-octets buffer (sql-uuid-bytes value)))
    ((eq type :bool)
     (logical-write-u8 buffer 22)
     (logical-write-u8 buffer (if value 1 0)))
    ((eq type :timetz)
     (logical-write-u8 buffer 13)
     (logical-write-u64 buffer (logand (sql-timetz-microseconds value) #xffffffffffffffff))
     (logical-write-u32 buffer (logand (sql-timetz-zone-west value) #xffffffff)))
    ((eq type :interval)
     (logical-write-u8 buffer 12)
     (logical-write-u32 buffer (logand (sql-interval-months value) #xffffffff))
     (logical-write-u32 buffer (logand (sql-interval-days value) #xffffffff))
     (logical-write-u64 buffer (logand (sql-interval-microseconds value) #xffffffffffffffff)))
    ((member type '(:timestamp :timestamptz))
     (logical-write-u8 buffer (if (eq type :timestamp) 10 11))
     (logical-write-u64 buffer (logand value #xffffffffffffffff)))
    ((eq type :time)
     (logical-write-u8 buffer 9)
     (logical-write-u64 buffer (logand value #xffffffffffffffff)))
    ((eq type :date)
     (logical-write-u8 buffer 8)
     (logical-write-u32 buffer (logand value #xffffffff)))
    ((eq type :float4)
     (logical-write-u8 buffer 6)
     (logical-write-u32 buffer (sql-float-bits value type)))
    ((eq type :float8)
     (logical-write-u8 buffer 7)
     (logical-write-u64 buffer (sql-float-bits value type)))
    ((eq type :int2)
     (unless (and (integerp value) (<= -32768 value 32767))
       (error "invalid int2 logical row value ~s" value))
     (logical-write-u8 buffer 5)
     (logical-write-u16 buffer (logand value #xffff)))
    ((eq type :int4)
     (unless (and (integerp value) (<= +int4-min+ value +int4-max+))
       (error "invalid int4 logical row value ~s" value))
     (logical-write-u8 buffer 1)
     (logical-write-u32 buffer (logand value #xFFFFFFFF)))
    ((eq type :int8)
     (unless (and (integerp value) (<= +int8-min+ value +int8-max+))
       (error "invalid int8 logical row value ~s" value))
     (logical-write-u8 buffer 2)
     (logical-write-u64 buffer (logand value #xFFFFFFFFFFFFFFFF)))
    ((eq type :numeric)
     (unless (sql-numeric-p value) (error "invalid numeric logical row value ~s" value))
     (logical-write-u8 buffer 4)
     (logical-write-string-u32 buffer (sql-numeric-output value)))
    ((heap-varlena-array-element-type type)
     (let ((payload (sql-varlena-array-encode value (heap-varlena-array-element-type type))))
       (logical-write-u8 buffer (logical-array-value-tag type))
       (logical-write-u32 buffer (length payload))
       (logical-write-octets buffer payload)))
    ((eq type :jsonb)
     (unless (sql-jsonb-p value) (error "invalid jsonb logical row value"))
     (logical-write-u8 buffer 17)
     (logical-write-jsonb-u32 buffer value))
    ((eq type :inet)
     (let ((payload (heap-encode-inet-payload value)))
       (logical-write-u8 buffer 25)
       (logical-write-u8 buffer (length payload))
       (logical-write-octets buffer payload)))
    ((eq type :bytea)
     (check-type value (vector (unsigned-byte 8)))
     (logical-write-u8 buffer 15)
     (logical-write-u32 buffer (length value))
     (logical-write-octets buffer value))
    ((member type '(:varchar :text :json))
     (unless (stringp value)
       (error "invalid varchar logical row value ~s" value))
     (logical-write-u8 buffer 3)
     (logical-write-string-u32 buffer value))
    (t (error "logical replication does not support type ~a" type))))

(defun logical-write-row (buffer columns values)
  (unless (and values (= (length columns) (length values)))
    (error "logical row width does not match its relation description"))
  (loop for column in columns
        for value across values
        do (logical-write-value buffer (getf column :type) value)))

(defun logical-identity-index-usable-p (index table)
  (let ((attnums (pg-index-columns index)))
    (and (null (pg-index-predicate index))
         (pg-index-valid-p index)
         (pg-index-unique-p index)
         attnums
         (every (lambda (attnum)
                  (<= 1 attnum (length (pg-class-columns table))))
                attnums)
         (or (pg-index-primary-p index)
             (pg-index-nulls-not-distinct-p index)
             (every (lambda (attnum)
                      (pg-column-notnull
                       (aref (pg-class-columns table) (1- attnum))))
                    attnums)))))

(defun logical-table-replica-identity (table &optional (indexes (table-indexes table)))
  "Choose the primary or otherwise unambiguous unique index for pgoutput K."
  (let* ((primary (find-if (lambda (index)
                             (and (pg-index-primary-p index)
                                  (logical-identity-index-usable-p index table)))
                           indexes))
         (index (or primary
                    (find-if (lambda (candidate)
                               (logical-identity-index-usable-p candidate table))
                             indexes))))
    (and index (copy-list (pg-index-columns index)))))

(defun logical-capture-publications (tables kind)
  "Freeze selection at the successful mutation's writer-lock linearization point."
  (unless (sb-thread:holding-mutex-p *write-lock*)
    (error "historic publication capture requires the writer lock"))
  (unless (member kind '(:insert :update :delete :truncate))
    (error "unsupported historic publication operation"))
  (sb-thread:with-mutex (*catalog-mutex*)
    (loop for table in tables
          collect
          (list :relation-oid (pg-class-oid table)
                :publications
                (sort
                 (loop for publication being the hash-values of (database-publications (current-database))
                       for entry = (publication-table-entry publication (pg-class-name table))
                       when (and entry (member kind (pg-publication-publish-actions publication)))
                         collect (list :name (copy-seq (pg-publication-name publication))
                                       :oid (pg-publication-oid publication)
                                       :generation (or (pg-publication-generation publication) 0)
                                       :unsupported (not (null (getf entry :filter)))))
                 #'string< :key (lambda (entry) (getf entry :name)))))))

(defun logical-publication-entry-valid-p (entry)
  (and (logical-plist-has-exact-keys-p entry '(:name :oid :generation :unsupported))
       (let ((name (getf entry :name)) (oid (getf entry :oid)) (generation (getf entry :generation)))
         (and (stringp name) (not (find (code-char 0) name))
              (<= 1 (length (string->bytes name)) 63)
              (integerp oid) (< 0 oid #x100000000)
              (integerp generation) (<= 0 generation #xffffffffffffffff)
              (member (getf entry :unsupported) '(nil t))))))

(defun logical-validate-publication-selection (selection)
  (unless (and (listp selection) (<= (length selection) #xffff))
    (error "invalid historic publication selection"))
  (let ((oids nil))
    (dolist (relation selection)
      (unless (logical-plist-has-exact-keys-p relation '(:relation-oid :publications))
        (error "invalid historic publication relation"))
      (let ((oid (getf relation :relation-oid)) (publications (getf relation :publications)))
        (unless (and (integerp oid) (< 0 oid #x100000000) (not (member oid oids))
                     (listp publications) (<= (length publications) #xffff)
                     (every #'logical-publication-entry-valid-p publications)
                     (= (length publications)
                        (length (remove-duplicates publications :key (lambda (entry) (getf entry :name))
                                                                :test #'equal)))
                     (= (length publications)
                        (length (remove-duplicates publications :key (lambda (entry) (getf entry :oid))))))
          (error "invalid or duplicate historic publication metadata"))
        (push oid oids))))
  selection)

(defun logical-write-publication-selection (buffer selection)
  (logical-validate-publication-selection selection)
  (logical-write-u16 buffer (length selection))
  (dolist (relation selection)
    (logical-write-u32 buffer (getf relation :relation-oid))
    (logical-write-u16 buffer (length (getf relation :publications)))
    (dolist (publication (getf relation :publications))
      (logical-write-string-u32 buffer (getf publication :name))
      (logical-write-u32 buffer (getf publication :oid))
      (logical-write-u64 buffer (getf publication :generation))
      (logical-write-u8 buffer (if (getf publication :unsupported) 1 0)))))

(defun logical-validate-row-columns (columns)
  "Require the relation descriptor to use physical slot order exactly."
  (unless (and (listp columns)
               (<= (length columns) #xffff)
               (loop for column in columns for attnum from 1
                     always (eql (getf column :attnum) attnum)))
    (error "logical row change has noncanonical column numbers"))
  columns)

(defun logical-validate-unchanged-toast (change)
  "Reject unchanged markers outside non-key varlena UPDATE new images."
  (let ((kind (logical-change-kind change))
        (keys (logical-change-key-attnums change)))
    (when (member kind '(:insert :update :delete))
      (logical-validate-row-columns (logical-change-columns change)))
    (loop for row in (list (logical-change-old-values change) (logical-change-new-values change))
          for new-p in '(nil t)
          when row
            do (unless (= (length row) (length (logical-change-columns change)))
                 (error "logical row width does not match its relation description"))
               (loop for value across row for column in (logical-change-columns change)
                     when (eq value +logical-unchanged-toast+)
                       do (unless (and (eq kind :update) new-p keys
                                       (not (member (getf column :attnum) keys))
                                       (heap-varlena-type-p (getf column :type)))
                            (error "invalid unchanged TOAST marker")))))
  change)

(defvar *logical-array-element-limit* +max-varlena-array-elements+
  "Maximum total array elements materialized within one logical event.")

(defun logical-array-element-reserver ()
  "Return a per-event aggregate array element budget."
  (let ((remaining *logical-array-element-limit*))
    (lambda (count)
      (when (> count remaining)
        (ereport "54000" "logical event array element count exceeds supported maximum"))
      (decf remaining count))))

(defun logical-encode-change (change &optional (buffer (make-array 0 :element-type '(unsigned-byte 8)
                                                                     :adjustable t :fill-pointer 0))
                                       event-payload-writer)
  (logical-validate-change-publications change)
  (logical-validate-unchanged-toast change)
  (let ((*sql-varlena-array-element-reserver* (logical-array-element-reserver))
        (columns (logical-change-columns change))
        (key-attnums (logical-change-key-attnums change)))
    (when (member (logical-change-kind change)
                  '(:truncate :ddl :sequence-state :transaction-ddl))
      (logical-write-u8 buffer 0)
      (logical-write-u8 buffer (if (and (eq (logical-change-kind change) :truncate)
                                        (not (eq (logical-change-publication-selection change) :unknown))) 4 2))
      (logical-write-u8 buffer (logical-kind-code (logical-change-kind change)))
      (logical-write-u32 buffer (logical-change-database-oid change))
      (when (and (eq (logical-change-kind change) :truncate)
                 (not (eq (logical-change-publication-selection change) :unknown)))
        (logical-write-publication-selection buffer (logical-change-publication-selection change)))
      (if event-payload-writer
          (funcall event-payload-writer buffer)
          (logical-write-string-u32 buffer (logical-change-event-payload change)))
      (return-from logical-encode-change buffer))
    ;; Row format 5 carries a publication-selection presence flag and supports
    ;; the unchanged external value marker.
    (logical-write-u8 buffer 0)
    (logical-write-u8 buffer 5)
    (logical-write-u8 buffer (logical-kind-code (logical-change-kind change)))
    (logical-write-u32 buffer (logical-change-database-oid change))
    (logical-write-u8 buffer (if (eq (logical-change-publication-selection change) :unknown) 0 1))
    (unless (eq (logical-change-publication-selection change) :unknown)
      (logical-write-publication-selection buffer (logical-change-publication-selection change)))
    (logical-write-u32 buffer (logical-change-relation-oid change))
    (logical-write-string-u32 buffer (logical-change-relation-name change))
    (logical-write-u16 buffer (length columns))
    (dolist (column columns)
      (logical-write-u16 buffer (getf column :attnum))
      (logical-write-string-u32 buffer (getf column :name))
      (logical-write-u8 buffer (logical-type-code (getf column :type)))
      (logical-write-u32 buffer (logand (getf column :typmod) #xFFFFFFFF))
      (logical-write-u8 buffer (if (getf column :notnull) 1 0)))
    (logical-write-u16 buffer (length key-attnums))
    (dolist (attnum key-attnums)
      (logical-write-u16 buffer attnum))
    (dolist (values (list (logical-change-old-values change)
                          (logical-change-new-values change)))
      (logical-write-u8 buffer (if values 1 0))
      (when values (logical-write-row buffer columns values)))
    (unless (case (logical-change-kind change)
              (:insert (and (null (logical-change-old-values change))
                            (logical-change-new-values change)))
              (:update (and (logical-change-old-values change)
                            (logical-change-new-values change)))
              (:delete (and (logical-change-old-values change)
                            (null (logical-change-new-values change)))))
      (error "logical row change has inconsistent old/new images"))
    buffer))

(defun logical-cursor-limit (cursor)
  "Return the known byte bound of a vector- or stream-backed cursor."
  (if (logical-cursor-stream cursor)
      (logical-cursor-size cursor)
      (length (logical-cursor-bytes cursor))))

(defun logical-cursor-require (cursor count)
  (unless (and (integerp count) (not (minusp count))
               (<= (+ (logical-cursor-offset cursor) count) (logical-cursor-limit cursor)))
    (error "truncated logical row-change payload")))

(defun logical-read-u8 (cursor)
  (logical-cursor-require cursor 1)
  (let ((byte (if (logical-cursor-stream cursor)
                  (read-byte (logical-cursor-stream cursor) nil nil)
                  (aref (logical-cursor-bytes cursor) (logical-cursor-offset cursor)))))
    (unless byte (error "truncated logical row-change payload"))
    (incf (logical-cursor-offset cursor))
    byte))

(defun logical-read-u16 (cursor)
  (logical-cursor-require cursor 2)
  (if (logical-cursor-stream cursor)
      (loop for shift below 2 sum (ash (logical-read-u8 cursor) (* 8 shift)))
      (prog1 (wal-u16 (logical-cursor-bytes cursor) (logical-cursor-offset cursor))
        (incf (logical-cursor-offset cursor) 2))))

(defun logical-read-u32 (cursor)
  (logical-cursor-require cursor 4)
  (if (logical-cursor-stream cursor)
      (loop for shift below 4 sum (ash (logical-read-u8 cursor) (* 8 shift)))
      (prog1 (wal-u32 (logical-cursor-bytes cursor) (logical-cursor-offset cursor))
        (incf (logical-cursor-offset cursor) 4))))

(defun logical-read-u64 (cursor)
  (logical-cursor-require cursor 8)
  (if (logical-cursor-stream cursor)
      (loop for shift below 8 sum (ash (logical-read-u8 cursor) (* 8 shift)))
      (prog1 (wal-u64 (logical-cursor-bytes cursor) (logical-cursor-offset cursor))
        (incf (logical-cursor-offset cursor) 8))))

(defun logical-read-octets (cursor count)
  (logical-cursor-require cursor count)
  (let ((bytes (if (logical-cursor-stream cursor)
                   (let ((result (make-array count :element-type '(unsigned-byte 8))))
                     (unless (= (read-sequence result (logical-cursor-stream cursor)) count)
                       (error "truncated logical row-change payload"))
                     result)
                   (subseq (logical-cursor-bytes cursor) (logical-cursor-offset cursor)
                           (+ (logical-cursor-offset cursor) count)))))
    (incf (logical-cursor-offset cursor) count)
    bytes))

(defun logical-read-string-u32 (cursor)
  (sb-ext:octets-to-string (logical-read-octets cursor (logical-read-u32 cursor))
                           :external-format :utf-8))

(defun logical-u32-signed (value)
  (if (logbitp 31 value) (- value #x100000000) value))

(defun logical-u64-signed (value)
  (if (logbitp 63 value) (- value #x10000000000000000) value))

(defvar *logical-validation-only* nil)

(defun logical-validate-utf8 (cursor count)
  "Consume COUNT UTF-8 bytes, rejecting overlong, surrogate and out-of-range forms."
  (logical-cursor-require cursor count)
  (let ((end (+ (logical-cursor-offset cursor) count)))
    (labels ((next-byte ()
               (when (>= (logical-cursor-offset cursor) end)
                 (error "truncated UTF-8 in logical row-change payload"))
               (logical-read-u8 cursor))
             (continuation (minimum maximum)
               (let ((byte (next-byte)))
                 (unless (<= minimum byte maximum)
                   (error "invalid UTF-8 in logical row-change payload")))))
      (loop while (< (logical-cursor-offset cursor) end)
            for lead = (next-byte)
            do (cond
                 ((<= lead #x7f))
                 ((<= #xc2 lead #xdf) (continuation #x80 #xbf))
                 ((<= #xe0 lead #xef)
                  (continuation (if (= lead #xe0) #xa0 #x80)
                                (if (= lead #xed) #x9f #xbf))
                  (continuation #x80 #xbf))
                 ((<= #xf0 lead #xf4)
                  (continuation (if (= lead #xf0) #x90 #x80)
                                (if (= lead #xf4) #x8f #xbf))
                  (continuation #x80 #xbf)
                  (continuation #x80 #xbf))
                 (t (error "invalid UTF-8 in logical row-change payload"))))))
  (values))

(defun logical-skip-value-octets (cursor count)
  "Consume a length-prefixed binary value without retaining its bytes."
  (logical-cursor-require cursor count)
  (loop while (plusp count)
        for size = (min count 65536)
        do (logical-read-octets cursor size)
           (decf count size))
  (values))

(defun logical-jsonb-key-descriptor-less-p (cursor base-position base-offset left right)
  "Compare validated JSON string key descriptors with bounded scratch space."
  (let ((left-length (third left)) (right-length (third right))
                                   (stream (logical-cursor-stream cursor)))
    (unless (= left-length right-length)
      (return-from logical-jsonb-key-descriptor-less-p (< left-length right-length)))
    (let ((saved (and stream (file-position stream))))
      (unwind-protect
           (labels ((make-reader (descriptor)
                      (let ((next (first descriptor)) (end (second descriptor))
                                                      (buffer (make-array 4096 :element-type '(unsigned-byte 8)))
                                                      (index 0) (used 0))
                        (labels ((raw-byte ()
                                   (when (= index used)
                                     (when (>= next end) (error "truncated JSONB key descriptor"))
                                     (setf used (min (length buffer) (- end next)) index 0)
                                     (if stream
                                         (progn
                                           (unless (file-position stream (+ base-position (- next base-offset)))
                                             (error "cannot seek JSONB key"))
                                           (unless (= (read-sequence buffer stream :end used) used)
                                             (error "truncated JSONB key")))
                                         (replace buffer (logical-cursor-bytes cursor)
                                                  :start2 next :end2 (+ next used)))
                                     (incf next used))
                                   (prog1 (aref buffer index) (incf index)))
                                 (hex (byte)
                                   (if (<= 48 byte 57) (- byte 48) (+ 10 (- byte 97)))))
                          (lambda ()
                            (let ((byte (raw-byte)))
                              (if (/= byte 92) byte
                                  (case (raw-byte)
                                    (34 34) (92 92) (98 8) (102 12)
                                    (110 10) (114 13) (116 9)
                                    (117 (raw-byte) (raw-byte)
                                     (+ (* 16 (hex (raw-byte))) (hex (raw-byte))))
                                    (otherwise (error "invalid validated JSONB key"))))))))))
             (let ((a (make-reader left)) (b (make-reader right)))
               (loop repeat left-length
                     for x = (funcall a) for y = (funcall b)
                     when (/= x y) return (< x y)
                       finally (return nil))))
        (when stream
          (unless (and saved (file-position stream saved))
            (error "cannot restore JSONB key position")))))))

(defun logical-jsonb-canonical-simple-p (cursor length)
  "Recognize canonical JSONB while bounding key metadata. Other forms fall back."
  (let* ((offset (logical-cursor-offset cursor))
         (stream (logical-cursor-stream cursor))
         (position (and stream (file-position stream)))
         (end (+ offset length))
         (lookahead nil))
    (unwind-protect
         (catch 'logical-jsonb-noncanonical
           (logical-cursor-require cursor length)
           (logical-validate-utf8 cursor length)
           (when stream (unless (file-position stream position) (error "cannot rewind JSONB")))
           (setf (logical-cursor-offset cursor) offset)
           (labels ((fail () (throw 'logical-jsonb-noncanonical nil))
                    (take-byte ()
                      (when (>= (logical-cursor-offset cursor) end) (fail))
                      (if lookahead
                          (prog1 lookahead
                            (setf lookahead nil)
                            (incf (logical-cursor-offset cursor)))
                          (logical-read-u8 cursor)))
                    (peek-byte ()
                      (when (< (logical-cursor-offset cursor) end)
                        (unless lookahead
                          (setf lookahead (logical-read-u8 cursor))
                          (decf (logical-cursor-offset cursor)))
                        lookahead))
                    (expect (byte) (unless (= (take-byte) byte) (fail)))
                    (hex (byte)
                      (cond ((<= 48 byte 57) (- byte 48))
                            ((<= 97 byte 102) (+ 10 (- byte 97)))
                            (t (fail))))
                    (string-value (&optional key-p)
                      (let ((start (logical-cursor-offset cursor)) (decoded-length 0))
                        (loop for byte = (take-byte)
                              do (cond
                                   ((= byte 34)
                                    (return (when key-p
                                              (list start (1- (logical-cursor-offset cursor))
                                                    decoded-length))))
                                   ((< byte 32) (fail))
                                   ((= byte 92)
                                    (let ((escape (take-byte)))
                                      (case escape
                                        ((34 92 98 102 110 114 116) nil)
                                        (117 (expect 48) (expect 48)
                                         (let ((code (+ (* 16 (hex (take-byte))) (hex (take-byte)))))
                                           (unless (and (<= 1 code 31)
                                                        (not (member code '(8 9 10 12 13))))
                                             (fail))))
                                        (otherwise (fail))))))
                              do (incf decoded-length))))
                    (key-less (a b)
                      (logical-jsonb-key-descriptor-less-p cursor position offset a b))
                    (digit-p (byte) (and byte (<= 48 byte 57)))
                    (number-value (first)
                      (let ((negative (= first 45)) (nonzero nil) (integer-digits 0) (fraction-digits 0))
                        (when negative (setf first (take-byte)))
                        (unless (digit-p first) (fail))
                        (setf nonzero (/= first 48))
                        (incf integer-digits)
                        (when (and (= first 48) (digit-p (peek-byte))) (fail))
                        (loop while (digit-p (peek-byte))
                              for digit = (take-byte)
                              do (incf integer-digits)
                                 (when (> integer-digits 131072) (fail))
                                 (unless (= digit 48) (setf nonzero t)))
                        (when (eql (peek-byte) 46)
                          (take-byte)
                          (unless (digit-p (peek-byte)) (fail))
                          (loop while (digit-p (peek-byte))
                                for digit = (take-byte)
                                do (incf fraction-digits)
                                   (when (> fraction-digits 16383) (fail))
                                   (unless (= digit 48) (setf nonzero t))))
                        (when (and negative (not nonzero)) (fail))))
                    (word (text)
                      (loop for character across text do (expect (char-code character))))
                    (value (first depth)
                      (when (> depth 512) (fail))
                      (case first
                        (34 (string-value))
                        (116 (word "rue"))
                        (102 (word "alse"))
                        (110 (word "ull"))
                        (91 (let ((next (take-byte)))
                              (unless (= next 93)
                                (loop (value next (1+ depth))
                                      (case (take-byte)
                                        (93 (return))
                                        (44 (expect 32) (setf next (take-byte)))
                                        (otherwise (fail)))))))
                        (123 (let ((next (take-byte)) (previous nil))
                               (unless (= next 125)
                                 (loop
                                   (unless (= next 34) (fail))
                                   (let ((key (string-value t)))
                                     (when (and previous (not (key-less previous key))) (fail))
                                     (setf previous key))
                                   (expect 58) (expect 32)
                                   (value (take-byte) (1+ depth))
                                   (case (take-byte)
                                     (125 (return))
                                     (44 (expect 32) (setf next (take-byte)))
                                     (otherwise (fail)))))))
                        (otherwise
                         (if (or (= first 45) (digit-p first))
                             (number-value first)
                             (fail))))))
             (value (take-byte) 0)
             (= (logical-cursor-offset cursor) end)))
      (when stream
        (unless (file-position stream position) (error "cannot restore JSONB cursor")))
      (setf (logical-cursor-offset cursor) offset))))

(defun logical-read-value (cursor type)
  "Decode a value, accepting tag 3 for text, varchar or json and tag 15 for
length-prefixed bytea octets; reject mismatched column types. JSON text is not
revalidated by this codec."
  (let ((tag (logical-read-u8 cursor)))
    (case tag
      (18 (unless (heap-varlena-type-p type)
            (error "logical unchanged TOAST tag does not match its column type"))
       +logical-unchanged-toast+)
      (0 +null+)
      (1 (unless (eq type :int4)
           (error "logical value tag does not match its column type"))
       (logical-u32-signed (logical-read-u32 cursor)))
      (2 (unless (eq type :int8)
           (error "logical value tag does not match its column type"))
       (logical-u64-signed (logical-read-u64 cursor)))
      (3 (unless (member type '(:varchar :text :json))
           (error "logical value tag does not match its column type"))
       (let ((length (logical-read-u32 cursor)))
         (cond (*logical-validation-only* (logical-validate-utf8 cursor length) "")
               ((and *logical-event-lease* (eq cursor (logical-event-lease-cursor *logical-event-lease*)))
                (logical-make-event-slice cursor length type))
               (t (sb-ext:octets-to-string (logical-read-octets cursor length)
                                           :external-format :utf-8)))))
      (4 (unless (eq type :numeric)
           (error "logical value tag does not match its column type"))
       (sql-numeric-input (logical-read-string-u32 cursor)))
      (5 (unless (eq type :int2)
           (error "logical value tag does not match its column type"))
       (let ((value (logical-read-u16 cursor)))
         (if (logbitp 15 value) (- value #x10000) value)))
      (6 (unless (eq type :float4) (error "logical value tag does not match its column type"))
       (sql-float-from-bits (logical-read-u32 cursor) type))
      (7 (unless (eq type :float8) (error "logical value tag does not match its column type"))
       (sql-float-from-bits (logical-read-u64 cursor) type))
      (8 (unless (eq type :date) (error "logical value tag does not match its column type"))
       (logical-u32-signed (logical-read-u32 cursor)))
      (9 (unless (eq type :time) (error "logical value tag does not match its column type"))
       (logical-u64-signed (logical-read-u64 cursor)))
      (10 (unless (eq type :timestamp) (error "logical value tag does not match its column type"))
       (logical-u64-signed (logical-read-u64 cursor)))
      (11 (unless (eq type :timestamptz) (error "logical value tag does not match its column type"))
       (logical-u64-signed (logical-read-u64 cursor)))
      (12 (unless (eq type :interval) (error "logical value tag does not match its column type"))
       (make-sql-interval (logical-u32-signed (logical-read-u32 cursor))
                          (logical-u32-signed (logical-read-u32 cursor))
                          (logical-u64-signed (logical-read-u64 cursor))))
      ((19 20 21 24)
       (unless (eql tag (logical-array-value-tag type))
         (error "logical value tag does not match its column type"))
       (let ((payload (logical-read-octets cursor (logical-read-u32 cursor))))
         (sql-varlena-array-decode payload (heap-varlena-array-element-type type))))
      (17 (unless (eq type :jsonb)
            (error "logical value tag does not match its column type"))
       (let ((length (logical-read-u32 cursor)))
         (if (and (>= length 65536)
                  (or *logical-validation-only*
                      (and *logical-event-lease*
                           (eq cursor (logical-event-lease-cursor *logical-event-lease*))))
                  (logical-jsonb-canonical-simple-p cursor length))
             (if *logical-validation-only*
                 (progn (logical-skip-value-octets cursor length) (make-sql-jsonb ""))
                 (logical-make-event-slice cursor length :jsonb))
             (sql-jsonb-input
              (sb-ext:octets-to-string (logical-read-octets cursor length)
                                       :external-format :utf-8)))))
      (15 (unless (eq type :bytea)
            (error "logical value tag does not match its column type"))
       (let ((length (logical-read-u32 cursor)))
         (cond (*logical-validation-only* (logical-skip-value-octets cursor length) #())
               ((and *logical-event-lease* (eq cursor (logical-event-lease-cursor *logical-event-lease*)))
                (logical-make-event-slice cursor length type))
               (t (logical-read-octets cursor length)))))
      (25 (unless (eq type :inet) (error "logical value tag does not match its column type"))
       (heap-decode-inet-payload (logical-read-octets cursor (logical-read-u8 cursor))))
      (23 (unless (eq type :uuid) (error "logical value tag does not match its column type"))
       (sql-uuid-from-octets (logical-read-octets cursor +sql-uuid-size+)))
      (22 (unless (eq type :bool) (error "logical value tag does not match its column type"))
       (case (logical-read-u8 cursor)
         (0 nil)
         (1 t)
         (otherwise (error "invalid logical boolean value"))))
      (13 (unless (eq type :timetz) (error "logical value tag does not match its column type"))
       (make-sql-timetz (logical-u64-signed (logical-read-u64 cursor))
                        (logical-u32-signed (logical-read-u32 cursor))))
      (otherwise (error "invalid logical value tag ~a" tag)))))

(defun logical-read-row (cursor columns)
  (coerce (loop for column in columns
                collect (logical-read-value cursor (getf column :type)))
          'vector))

(defun logical-read-publication-selection (cursor)
  (logical-validate-publication-selection
   (loop repeat (logical-read-u16 cursor)
         collect
         (list :relation-oid (logical-read-u32 cursor)
               :publications
               (loop repeat (logical-read-u16 cursor)
                     collect (list :name (logical-read-string-u32 cursor)
                                   :oid (logical-read-u32 cursor)
                                   :generation (logical-read-u64 cursor)
                                   :unsupported
                                   (case (logical-read-u8 cursor)
                                     (0 nil) (1 t)
                                     (otherwise (error "invalid historic publication flags")))))))))

(defun logical-validate-change-publications (change)
  (let ((selection (logical-change-publication-selection change)))
    (unless (eq selection :unknown)
      (logical-validate-publication-selection selection)
      (let ((expected
              (case (logical-change-kind change)
                ((:insert :update :delete) (list (logical-change-relation-oid change)))
                (:truncate (getf (logical-read-data-string (logical-change-event-payload change))
                                 :relation-oids))
                (otherwise (error "historic selection on unsupported logical operation")))))
        (unless (equal (sort (copy-list expected) #'<)
                       (sort (mapcar (lambda (entry) (getf entry :relation-oid)) selection) #'<))
          (error "historic publication relation identities do not match the change")))))
  change)

(defun logical-proper-nonempty-list-p (value)
  (and (consp value) (handler-case (list-length value) (type-error () nil))))

(defun logical-ddl-acyclic-ast-p (ast)
  "Allow shared parser subforms while rejecting cycles in a decoded AST."
  (let ((visited (make-hash-table :test #'eq))
        (pending (list (cons nil ast))))
    (loop while pending
          for (finished . node) = (pop pending)
          when (consp node)
            do (if finished
                   (setf (gethash node visited) :done)
                   (case (gethash node visited)
                     (:visiting (return-from logical-ddl-acyclic-ast-p nil))
                     (:done)
                     (otherwise
                      (setf (gethash node visited) :visiting)
                      (push (cons t node) pending)
                      (when (consp (cdr node)) (push (cons nil (cdr node)) pending))
                      (when (consp (car node)) (push (cons nil (car node)) pending))))))
    t))

(defun logical-ddl-autovacuum-options-p (options)
  "Accept only the typed table options emitted by CREATE TABLE and ALTER TABLE SET."
  (or (null options)
      (and (logical-proper-nonempty-list-p options)
           (evenp (length options))
           (let ((seen nil))
             (loop for (key value) on options by #'cddr
                   always (and (not (member key seen))
                               (progn (push key seen) t)
                               (case (or (car (rassoc key +toast-autovacuum-option-keys+)) key)
                                 (:autovacuum_enabled (member value '(nil t)))
                                 (:autovacuum_freeze_max_age
                                  (and (integerp value) (<= 100000 value 2000000000)))
                                 ((:autovacuum_vacuum_scale_factor :autovacuum_vacuum_insert_scale_factor)
                                  (and (floatp value) (<= 0 value 100)))
                                 ((:autovacuum_vacuum_threshold :autovacuum_vacuum_max_threshold
                                   :autovacuum_vacuum_insert_threshold)
                                  (and (integerp value)
                                       (<= (if (member key '(:autovacuum_vacuum_threshold :toast.autovacuum_vacuum_threshold)) 0 -1)
                                           value 2147483647))))))))))

(defun logical-alter-table-replay-fields (ast)
  (declare (special +autovacuum-table-option-keys+))
  (when (stringp (getf ast :table))
    (case (getf ast :action)
      (:alter-column-type
       (when (and (stringp (getf ast :column))
                  (member (getf ast :target-type) '(:int4 :int8))
                  (eql (getf ast :target-typmod) -1)
                  (or (null (getf ast :using)) (logical-proper-nonempty-list-p (getf ast :using))))
         '(:type :table :action :column :target-type :target-typmod :using)))
      (:set-autovacuum-options
       (let ((options (getf ast :autovacuum-options)))
         (when (and options (logical-ddl-autovacuum-options-p options))
           '(:type :table :action :autovacuum-options))))
      (:reset-autovacuum-options
       (let ((keys (getf ast :autovacuum-options)))
         (when (and (logical-proper-nonempty-list-p keys)
                    (every (lambda (key)
                             (or (rassoc key +toast-autovacuum-option-keys+)
                                 (member key +autovacuum-table-option-keys+)))
                           keys))
           '(:type :table :action :autovacuum-options)))))))

(defun logical-transaction-ddl-ast-p (ast)
  "Check the statement kind, fields and object names before staging a replay operation."
  (when (and (logical-proper-nonempty-list-p ast)
             (logical-supported-ddl-ast-p ast)
             (logical-ddl-acyclic-ast-p ast))
    (let ((allowed
            (case (getf ast :type)
              (:create-table
               (when (and (stringp (getf ast :name))
                          (logical-proper-nonempty-list-p (getf ast :columns))
                          (logical-ddl-autovacuum-options-p (getf ast :autovacuum-options)))
                 '(:type :name :columns :constraints :if-not-exists :autovacuum-options)))
              (:create-index
               (let ((columns (getf ast :columns)) (keys (getf ast :index-keys)))
                 (when (and (stringp (getf ast :name)) (stringp (getf ast :table))
                            (if keys
                                (and (null columns) (logical-proper-nonempty-list-p keys))
                                (and (logical-proper-nonempty-list-p columns) (every #'stringp columns)))
                            (member (getf ast :unique) '(nil t))
                            (member (getf ast :nulls-not-distinct) '(nil t)))
                   '(:type :name :table :columns :index-keys :predicate :unique
                     :if-not-exists :concurrently :nulls-not-distinct))))
              (:alter-table (logical-alter-table-replay-fields ast))
              ((:drop-table :drop-index)
               (let ((names (getf ast :names)))
                 (when (and (logical-proper-nonempty-list-p names) (every #'stringp names))
                   '(:type :names :if-exists :concurrently)))))))
      (and allowed
           (not (or (getf ast :concurrently) (getf ast :if-exists) (getf ast :if-not-exists)))
           (loop for (key value) on ast by #'cddr always (member key allowed))))))

(defun logical-expand-transaction-schema-after (before compressed)
  "Restore unchanged catalog sections by sharing the corresponding before lists."
  (when (and (logical-schema-contract-valid-p before)
             (logical-plist-has-exact-keys-p compressed '(:tables :indexes :sequences)))
    (let ((after (loop for (key entries) on compressed by #'cddr
                       append (list key (if (eq entries :unchanged)
                                            (getf before key)
                                            entries)))))
      (when (logical-schema-contract-valid-p after) after))))

(defun logical-decode-transaction-ddl (payload &optional database-oid)
  "Return a replay AST or, as the second value, the transaction's final schema contract."
  (let ((envelope (logical-read-data-string payload)))
    (when (logical-proper-nonempty-list-p envelope)
      (let ((source (getf envelope :database-oid)))
        (when (and (eql (getf envelope :version) 1)
                   (integerp source) (<= 1 source #xffffffff)
                   (or (null database-oid) (eql database-oid source)))
          (cond
            ((and (logical-plist-has-exact-keys-p envelope '(:version :database-oid :ast))
                  (logical-transaction-ddl-ast-p (getf envelope :ast)))
             (return-from logical-decode-transaction-ddl (getf envelope :ast)))
            ((logical-plist-has-exact-keys-p
              envelope '(:version :database-oid :schema-before :schema-after))
             (let ((after (logical-expand-transaction-schema-after
                           (getf envelope :schema-before) (getf envelope :schema-after))))
               (when after
                 (setf (getf envelope :schema-after) after)
                 (return-from logical-decode-transaction-ddl (values nil envelope))))))))))
  (ereport "08P01" "invalid transactional logical DDL envelope"))

(defun logical-decode-change-from-cursor (cursor)
  (let* ((*sql-varlena-array-element-reserver* (logical-array-element-reserver))
         (marker (logical-read-u8 cursor))
         (event-version (if (zerop marker) (logical-read-u8 cursor) 0))
         (kind (logical-kind-from-code
                (if (zerop marker) (logical-read-u8 cursor) marker)))
         (database-oid (logical-read-u32 cursor))
         (selection (case event-version
                      (4 (logical-read-publication-selection cursor))
                      (5 (case (logical-read-u8 cursor)
                           (0 :unknown)
                           (1 (logical-read-publication-selection cursor))
                           (otherwise (error "invalid logical publication-selection flag"))))
                      (otherwise :unknown))))
    (when (member event-version '(2 4))
      (unless (if (= event-version 4) (eq kind :truncate)
                  (member kind '(:truncate :ddl :sequence-state :transaction-ddl)))
        (error "invalid logical catalog-event kind ~a" kind))
      (let ((payload (logical-read-string-u32 cursor)))
        (unless (= (logical-cursor-offset cursor) (logical-cursor-limit cursor))
          (error "logical event payload has trailing bytes"))
        (let ((schema-contract-p
                (when (eq kind :transaction-ddl)
                  (not (null (nth-value 1 (logical-decode-transaction-ddl payload database-oid)))))))
          (return-from logical-decode-change-from-cursor
            (values (logical-validate-change-publications
                     (make-logical-change :kind kind :database-oid database-oid
                                          :publication-selection selection :event-payload payload))
                    schema-contract-p)))))
    (unless (= event-version 5)
      (error "unsupported logical row-change event version"))
    (let* ((relation-oid (logical-read-u32 cursor))
           (relation-name (logical-read-string-u32 cursor))
           (column-count (logical-read-u16 cursor))
           (columns
             (logical-validate-row-columns
              (loop repeat column-count
                    collect (list :attnum (logical-read-u16 cursor)
                                  :name (logical-read-string-u32 cursor)
                                  :type (logical-type-from-code
                                         (logical-read-u8 cursor))
                                  :typmod (logical-u32-signed
                                           (logical-read-u32 cursor))
                                  :notnull (case (logical-read-u8 cursor)
                                             (0 nil)
                                             (1 t)
                                             (otherwise
                                              (error "invalid logical column flags")))))))
           (key-attnums (loop repeat (logical-read-u16 cursor)
                              collect (logical-read-u16 cursor)))
           (rows
             (loop repeat 2
                   collect (case (logical-read-u8 cursor)
                             (0 nil)
                             (1 (logical-read-row cursor columns))
                             (otherwise (error "invalid logical row-image flag")))))
           (change (make-logical-change :kind kind
                                        :database-oid database-oid
                                        :relation-oid relation-oid
                                        :relation-name relation-name
                                        :columns columns
                                        :key-attnums key-attnums
                                        :old-values (first rows)
                                        :new-values (second rows)
                                        :publication-selection selection)))
      (unless (= (logical-cursor-offset cursor) (logical-cursor-limit cursor))
        (error "logical row-change payload has trailing bytes"))
      (unless (and (<= (length key-attnums) (length columns))
                   (= (length key-attnums) (length (remove-duplicates key-attnums)))
                   (every (lambda (attnum)
                            (find attnum columns :key (lambda (column)
                                                        (getf column :attnum))
                                                 :test #'=))
                          key-attnums))
        (error "logical row change has invalid replica-identity columns"))
      (unless (case kind
                (:insert (and (null (logical-change-old-values change))
                              (logical-change-new-values change)))
                (:update (and (logical-change-old-values change)
                              (logical-change-new-values change)))
                (:delete (and (logical-change-old-values change)
                              (null (logical-change-new-values change)))))
        (error "logical row change has inconsistent old/new images"))
      (logical-validate-unchanged-toast change)
      (logical-validate-change-publications change))))

(defun logical-decode-change (bytes)
  "Decode a complete vector-backed logical WAL event."
  (logical-decode-change-from-cursor (make-logical-cursor :bytes bytes)))

(defun logical-validate-change-from-cursor (cursor)
  "Validate an event while discarding text and binary values during recovery.
Other types retain their normal semantic checks and may allocate their values."
  (let ((*logical-validation-only* t))
    (multiple-value-bind (change schema-contract-p) (logical-decode-change-from-cursor cursor)
      (classify-logical-transaction-change change schema-contract-p))))

(defun logical-encode-catalog-event (database-oid ast)
  (let* ((text (catalog-readable-data-string
                (list :database-oid database-oid :ast ast)))
         (change (make-logical-change
                  :kind :ddl :database-oid database-oid
                  :event-payload text)))
    (logical-wrap-catalog-event database-oid
                                (logical-encode-change change))))

(defun logical-wrap-catalog-event (database-oid event-bytes)
  "Prefix an event with the database and byte length required by wal.lisp."
  (let ((buffer (make-array 0 :element-type '(unsigned-byte 8)
                              :adjustable t :fill-pointer 0)))
    (logical-write-u32 buffer database-oid)
    (logical-write-u32 buffer (length event-bytes))
    (logical-write-octets buffer event-bytes)))

(defun logical-read-data-string (text)
  "Read one data-only S-expression, rejecting evaluation and trailing forms."
  (let ((eof (gensym "LOGICAL-EVENT-EOF-")))
    (with-input-from-string (stream text)
      (with-standard-io-syntax
        (let* ((*read-eval* nil)
               (value (read stream nil eof)))
          (when (eq value eof)
            (error "logical event payload is empty"))
          (unless (eq (read stream nil eof) eof)
            (error "logical event payload has trailing data"))
          value)))))

(defun logical-decode-catalog-event (bytes)
  (let ((cursor (make-logical-cursor :bytes bytes)))
    (let* ((database-oid (logical-read-u32 cursor))
           (event-bytes (logical-read-octets cursor (logical-read-u32 cursor))))
      (unless (= (logical-cursor-offset cursor) (length bytes))
        (error "WAL logical catalog event has trailing bytes"))
      (let ((change (logical-decode-change event-bytes)))
        (unless (= database-oid (logical-change-database-oid change))
          (error "WAL logical catalog event database does not match its payload"))
        (unless (member (logical-change-kind change) '(:ddl :sequence-state))
          (error "WAL catalog event has invalid kind ~a"
                 (logical-change-kind change)))
        change))))

(defun logical-sequence-state-event (name)
  "Encode the durable state update emitted by sequence.c-style operations."
  (let ((sequence (lookup-sequence name)))
    (unless sequence
      (ereport "42P01" "sequence \"~a\" does not exist" name))
    (logical-wrap-catalog-event
     (database-oid (current-database))
     (logical-encode-change
      (make-logical-change
       :kind :sequence-state :database-oid (database-oid (current-database))
       :event-payload
       (catalog-readable-data-string
        (list :database-oid (database-oid (current-database))
              :name name :oid (pg-sequence-oid sequence)
              :definition (catalog-sequence-definition-sql sequence)
              :start (pg-sequence-start-value sequence)
              :increment (pg-sequence-increment sequence)
              :min (pg-sequence-min-value sequence)
              :max (pg-sequence-max-value sequence)
              :last (pg-sequence-last-value sequence)
              :called (pg-sequence-called-p sequence))))))))

(defun logical-capture-encoded-event (backend encoded total)
  "Own one freshly encoded event through BACKEND's transaction lifetime."
  (let ((spool (sb-sys:without-interrupts
                 (or (backend-logical-spool backend)
                     (setf (backend-logical-spool backend) (make-logical-spool))))))
    (logical-spool-append spool encoded)
    (setf (backend-logical-change-bytes backend) total))
  (values))

(defun logical-capture-change (backend change limit &key after-measure)
  "Encode CHANGE into BACKEND's spool within its per-event budget."
  (let ((spool (sb-sys:without-interrupts
                 (or (backend-logical-spool backend)
                     (setf (backend-logical-spool backend) (make-logical-spool))))))
    (let ((size (logical-spool-append-change
                 spool change limit :after-measure after-measure)))
      (incf (backend-logical-change-bytes backend) size)))
  (values))

(defun logical-encode-transaction-schema (oid before after)
  "Serialize one full schema and omit copies of unchanged schema sections."
  (catalog-readable-data-string
   (list :version 1 :database-oid oid :schema-before before
         :schema-after
         (loop for (key entries) on after by #'cddr
               append (list key (if (equal entries (getf before key))
                                    :unchanged
                                    entries))))))

(defun logical-append-transaction-schema (backend oid before after)
  "Append the commit-wide contract while the source catalog image is locked."
  (let ((change (make-logical-change
                 :kind :transaction-ddl :database-oid oid
                 :event-payload (logical-encode-transaction-schema oid before after))))
    (logical-capture-change backend change +max-logical-transaction-bytes+)
    (logical-preflight-spool (backend-logical-spool backend) :force-fragments t)))

(defun logical-note-transaction-event (kind payload &key (publication-selection :unknown))
  "Capture a transactional utility event such as TRUNCATE before XID commit."
  (when (and *backend* (backend-xid *backend*)
             (logical-note-xid-mutation-needs-capture-p (backend-xid *backend*)))
    (unless (eq kind :truncate)
      (error "unsupported logical transaction event ~a" kind))
    (let* ((text (with-output-to-string (stream)
                   (with-standard-io-syntax
                     (let ((*print-readably* t) (*print-pretty* nil))
                       (prin1 payload stream)))))
           (change (make-logical-change
                    :kind kind :publication-selection publication-selection
                    :database-oid (database-oid (current-database))
                    :event-payload text)))
      (logical-capture-change *backend* change +max-logical-transaction-bytes+)
      change)))

(defun logical-live-column-slots (table)
  "Return physical offsets when the logical image needs compaction."
  (let ((columns (pg-class-columns table)))
    (when (some #'pg-column-dropped-p columns)
      (coerce (loop for column across columns for slot from 0
                    unless (pg-column-dropped-p column) collect slot)
              'vector))))

(defun logical-project-row (slots row)
  (if (and slots row)
      (map 'vector (lambda (slot) (aref row slot)) slots)
      row))

(defun logical-project-identity (slots keys)
  (if slots
      (loop for slot across slots for attnum from 1
            when (member (1+ slot) keys) collect attnum)
      keys))

(defun logical-relation-columns (table)
  "Number visible columns consecutively in the logical row descriptor."
  (loop with attnum = 0
        for column across (pg-class-columns table)
        unless (pg-column-dropped-p column)
          collect (list :attnum (incf attnum)
                        :name (copy-seq (pg-column-name column))
                        :type (pg-column-type column)
                        :typmod (pg-column-typmod column)
                        :notnull (pg-column-notnull column))))

(defun logical-relation-description (table)
  (list :oid (pg-class-oid table) :name (copy-seq (pg-class-name table))
        :columns (logical-relation-columns table)
        :key-attnums (copy-list (logical-project-identity
                                 (logical-live-column-slots table)
                                 (logical-table-replica-identity table)))))

(defun logical-capture-row-images (kind keys old-values new-values toast-reuse)
  "Copy SQL images, keeping identity fields and marking proven external reuse."
  (let ((old-image (and old-values (copy-seq old-values)))
        (new-image (and new-values (copy-seq new-values))))
    (when (and old-image keys)
      (loop for i below (length old-image)
            unless (member (1+ i) keys) do (setf (aref old-image i) +null+)))
    (when (and (eq kind :update) keys toast-reuse new-image)
      (unless (= (length toast-reuse) (length new-image))
        (error "logical TOAST reuse width does not match row"))
      (loop for pointer across toast-reuse for i from 0
            when (and pointer (not (member (1+ i) keys)))
              do (unless (heap-external-varlena-p pointer)
                   (error "invalid logical TOAST reuse pointer"))
                 (setf (aref new-image i) +logical-unchanged-toast+)))
    (dolist (image (list old-image new-image))
      (when (and image (find-if #'heap-external-varlena-p image))
        (error "unresolved external value in logical row image")))
    (values old-image new-image)))

(declaim (ftype function logical-validate-large-row-change))

(declaim (special *logical-admission-binary-bytea* *pgoutput-binary-bytea*))

(defun logical-varlena-text-expansion (type)
  "Bound the escaped text size by a multiple of the raw payload size, if known."
  (cond ((member type '(:text :varchar :json :bytea)) 2)
        ((member type '(:bool-array :int2-array :int4-array :int8-array
                        :text-array :varchar-array :uuid-array))
         ;; A bitmap byte can describe eight NULL elements, each rendering as
         ;; four letters and a comma. Non-NULL elements have a lower ratio.
         40)))

(defun logical-full-row-admission-needed-p (size table columns toast-reuse)
  "Conservatively include unchanged external values in the full-row bound."
  (or (> size +max-logical-transaction-bytes+)
      (and toast-reuse
           (loop with bound = size
                 for pointer across toast-reuse for column in columns
                 when pointer
                   do (let ((toast (pg-class-toast table)))
                        (unless toast
                          (ereport "XX001" "external value has no owning TOAST relation"))
                        (multiple-value-bind (stored raw) (toast-pointer-storage-size toast pointer)
                          (declare (ignore stored))
                          (let ((expansion (logical-varlena-text-expansion (getf column :type))))
                            (unless expansion (return t))
                            (incf bound (* expansion raw)))))
                      (when (> bound +max-logical-transaction-bytes+)
                        (return t))))))

(defun logical-array-admission-needed-p (size columns old-image new-image)
  "Require text preflight when individual array fields might exhaust the budget."
  (let ((may-expand-p (> (* size 40) +max-logical-transaction-bytes+))
        (bound size))
    (dolist (row (list old-image new-image))
      (when row
        (loop for column in columns for value across row
              for type = (getf column :type)
              when (and (heap-varlena-array-element-type type) (sql-array-p value))
                do (unless (logical-varlena-text-expansion type)
                     (return-from logical-array-admission-needed-p t))
                   (when may-expand-p
                     (let ((elements (sql-array-elements value)))
                       ;; The count covers nested delimiters and any fixed scalar
                       ;; spelling. Text may also need UTF-8 and escaped quotes.
                       (incf bound (+ 256 (* 64 (length elements))))
                       (when (member type '(:text-array :varchar-array))
                         (loop for item across elements for index from 0
                               do (when (zerop (logand index 4095)) (check-for-interrupts))
                               when (stringp item) do (incf bound (* 16 (length item)))))
                       (when (> bound +max-logical-transaction-bytes+)
                         (return-from logical-array-admission-needed-p t)))))))
    nil))

(defun logical-note-row-change (kind table &key old-values new-values toast-reuse full-new-values (publication-selection :unknown))
  "Capture a successful executor row operation for its current transaction.

PostgreSQL's logical decode path queues heap changes in DecodeInsert,
DecodeUpdate, and DecodeDelete; this subset already has decoded values in the
executor, so capture the same operation before transaction commit."
  (when (and *backend* (backend-xid *backend*)
             (logical-note-xid-mutation-needs-capture-p (backend-xid *backend*)))
    (logical-test-failpoint :before-logical-row-encode kind (pg-class-name table))
    (let* ((columns
             (logical-relation-columns table))
           (slots (logical-live-column-slots table))
           (physical-keys (logical-table-replica-identity table))
           (key-attnums (logical-project-identity slots physical-keys))
           (old-image nil)
           (new-image nil)
           (change (make-logical-change
                    :kind kind
                    :database-oid (database-oid (current-database))
                    :relation-oid (pg-class-oid table)
                    :relation-name (copy-seq (pg-class-name table))
                    :columns columns
                    :key-attnums key-attnums
                    :publication-selection publication-selection
                    :old-values old-image
                    :new-values new-image))
           (limit (+ +max-logical-event-bytes+
                     (if (string= (or (backend-application-name *backend*) "")
                                  "pg-lisp-subscribe-apply")
                         +max-logical-apply-headroom-bytes+
                         0))))
      (multiple-value-setq (old-image new-image)
        (logical-capture-row-images kind physical-keys old-values new-values toast-reuse))
      (setf old-image (logical-project-row slots old-image)
            new-image (logical-project-row slots new-image)
            toast-reuse (logical-project-row slots toast-reuse)
            (logical-change-old-values change) old-image
            (logical-change-new-values change) new-image)
      (logical-capture-change
       *backend* change limit
       :after-measure (lambda (size)
                        (when (or (logical-full-row-admission-needed-p size table columns toast-reuse)
                                  (logical-array-admission-needed-p size columns old-image new-image))
                          (let ((full-new (logical-project-row
                                           slots (if full-new-values (funcall full-new-values) new-values))))
                            (handler-case
                                (logical-validate-large-row-change change full-new)
                              (logical-transport-frame-overflow ()
                                (let ((*logical-admission-binary-bytea* t)
                                      (*pgoutput-binary-bytea* t))
                                  (logical-validate-large-row-change change full-new))
                                (logical-require-binary-bytea-for-xid
                                 (backend-xid *backend*) (logical-change-database-oid change))))))))))
  (values))

(defun logical-encode-chunk (index count events)
  (let ((buffer (make-array 0 :element-type '(unsigned-byte 8)
                              :adjustable t :fill-pointer 0)))
    (logical-write-u32 buffer index)
    (logical-write-u32 buffer count)
    (logical-write-u32 buffer (length events))
    (dolist (event events)
      (logical-write-u32 buffer (length event))
      (logical-write-octets buffer event))
    buffer))

(defun logical-split-encoded-changes (events)
  (let ((payload-limit (- +wal-segment-size+ +wal-header-size+
                          +logical-change-chunk-header-size+))
        (chunks '())
        (chunk '())
        (chunk-bytes 0))
    (dolist (event events)
      (let ((entry-bytes (+ 4 (length event))))
        (when (> entry-bytes payload-limit)
          (error "one logical row change exceeds the maximum WAL record size"))
        (when (and chunk (> (+ chunk-bytes entry-bytes) payload-limit))
          (push (nreverse chunk) chunks)
          (setf chunk nil chunk-bytes 0))
        (push event chunk)
        (incf chunk-bytes entry-bytes)))
    (when chunk (push (nreverse chunk) chunks))
    (nreverse chunks)))

(defun wal-append-logical-changes (xid encoded-changes)
  "Append ordered, bounded chunks that remain invisible until XID commits."
  (when encoded-changes
    (unless (and (integerp xid) (plusp xid))
      (error "logical row changes require a transaction ID"))
    (unless (listp encoded-changes)
      (logical-append-spool-wal xid encoded-changes)
      (return-from wal-append-logical-changes (values)))
    (let* ((events encoded-changes)
           (event-bytes (reduce #'+ events :key #'length :initial-value 0)))
      (when (> event-bytes +max-logical-wal-transaction-bytes+)
        (error "logical transaction exceeds its WAL change limit"))
      (let ((legacy-limit (- +wal-segment-size+ +wal-header-size+
                             +logical-change-chunk-header-size+ 4)))
        (if (some (lambda (event) (> (length event) legacy-limit)) events)
            (let* ((fragments (logical-plan-event-fragments
                               events (- +wal-segment-size+ +wal-header-size+
                                         +logical-fragment-header-size+)
                               +max-logical-wal-transaction-bytes+))
                   (count (length fragments)))
              (loop for fragment in fragments for index from 0
                    do (wal-append-record +wal-record-logical-changes+ xid
                                          (logical-encode-fragment index count fragment))))
            (let* ((chunks (logical-split-encoded-changes events))
                   (chunk-count (length chunks)))
              (loop for chunk in chunks for index from 0
                    do (wal-append-record +wal-record-logical-changes+ xid
                                          (logical-encode-chunk index chunk-count chunk))))))))
  (values))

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

(defun wal-recovery-reset-logical-change-batch ()
  (when (and (logical-fragment-batch-p *wal-recovery-logical-xid*)
             (logical-fragment-batch-validate-only *wal-recovery-logical-xid*)
             (logical-fragment-batch-assembler *wal-recovery-logical-xid*))
    (logical-close-recovery-assembler
     (logical-fragment-batch-assembler *wal-recovery-logical-xid*)))
  (setf *wal-recovery-logical-xid* nil
        *wal-recovery-logical-chunk-count* nil
        *wal-recovery-logical-next-chunk* 0
        *wal-recovery-logical-bytes* 0)
  (values))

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

(defun wal-recovery-accept-logical-change-chunk (record)
  (unless *wal-recovery-group-active*
    (error "logical row changes appear outside a WAL batch"))
  (if (logical-fragment-payload-p (wal-record-payload record))
      (let ((batch (or *wal-recovery-logical-xid*
                       (make-logical-fragment-batch +max-logical-wal-event-bytes+))))
        (unless (logical-fragment-batch-p batch)
          (error "logical WAL batch mixes fragment and legacy records"))
        ;; The staging cleanup must own BATCH before it can acquire a file.
        (setf *wal-recovery-logical-xid* batch)
        (logical-fragment-batch-accept batch (wal-record-xid record) (wal-record-payload record)
                                       :validate-only t)
        (setf *wal-recovery-logical-chunk-count* (logical-fragment-batch-count batch)
              *wal-recovery-logical-next-chunk* (logical-fragment-batch-next batch)
              *wal-recovery-logical-bytes*
              (logical-recovery-assembler-bytes (logical-fragment-batch-assembler batch))))
      (progn
        (when (logical-fragment-batch-p *wal-recovery-logical-xid*)
          (error "logical WAL batch mixes fragment and legacy records"))
        (multiple-value-bind (xid count next-index change-bytes)
            (wal-advance-logical-change-chunk
             record *wal-recovery-logical-xid* *wal-recovery-logical-chunk-count*
             *wal-recovery-logical-next-chunk* *wal-recovery-logical-bytes*)
          (setf *wal-recovery-logical-xid* xid
                *wal-recovery-logical-chunk-count* count
                *wal-recovery-logical-next-chunk* next-index
                *wal-recovery-logical-bytes* change-bytes))))
  (values))

(defun wal-recovery-finish-logical-change-batch (xid &optional catalog-transaction-p)
  (when *wal-recovery-logical-chunk-count*
    (if (logical-fragment-batch-p *wal-recovery-logical-xid*)
        (logical-fragment-batch-finish *wal-recovery-logical-xid* xid catalog-transaction-p)
        (unless (and (= xid *wal-recovery-logical-xid*)
                     (= *wal-recovery-logical-next-chunk*
                        *wal-recovery-logical-chunk-count*))
          (error "logical WAL chunks do not match their commit record"))))
  (wal-recovery-reset-logical-change-batch))

(defun wal-logical-reader-reset-batch (state batch-open-p)
  (let ((batch (logical-reader-state-fragment-batch state)))
    (when (and batch (logical-fragment-batch-assembler batch))
      (logical-close-recovery-assembler (logical-fragment-batch-assembler batch))))
  (when (logical-reader-state-spool state)
    (close-logical-spool (logical-reader-state-spool state)))
  (setf (logical-reader-state-spool state) nil
        (logical-reader-state-catalog-p state) nil
        (logical-reader-state-catalog-prefix state) nil
        (logical-reader-state-row-p state) nil
        (logical-reader-state-batch-open-p state) batch-open-p
        (logical-reader-state-fragment-batch state) nil
        (logical-reader-state-xid state) nil
        (logical-reader-state-chunk-count state) nil
        (logical-reader-state-next-chunk state) 0
        (logical-reader-state-change-bytes state) 0
        (logical-reader-state-changes state) '())
  (values))

(defun wal-logical-reader-start-batch (state)
  ;; Recovery treats an unterminated group as a crash tail and starts staging
  ;; anew at the next batch marker. Match that rule so later commits remain
  ;; readable after an interrupted earlier commit.
  (wal-logical-reader-reset-batch state t))

(defun wal-logical-reader-add-chunk (state record)
  (unless (logical-reader-state-batch-open-p state)
    (error "logical WAL changes appear outside a batch"))
  (when (or (logical-reader-state-catalog-p state)
            (logical-reader-state-catalog-prefix state))
    (error "row changes follow a logical catalog event in the same WAL batch"))
  (if (logical-fragment-payload-p (wal-record-payload record))
      (progn
        (when (and (logical-reader-state-chunk-count state)
                   (null (logical-reader-state-fragment-batch state)))
          (error "logical WAL batch mixes fragment and legacy records"))
        (let* ((batch (or (logical-reader-state-fragment-batch state)
                          (make-logical-fragment-batch +max-logical-wal-event-bytes+)))
               (change (progn
                         ;; Publish ownership before acceptance can acquire a file.
                         (setf (logical-reader-state-fragment-batch state) batch)
                         (logical-fragment-batch-accept batch (wal-record-xid record)
                                                        (wal-record-payload record)
                                                        :on-complete
                                                        (when *logical-reader-spool-scope*
                                                          (lambda (cursor crc)
                                                            (logical-reader-store-fragment-cursor state cursor crc)))))))
          (setf (logical-reader-state-fragment-batch state) batch
                (logical-reader-state-xid state) (logical-fragment-batch-xid batch)
                (logical-reader-state-chunk-count state) (logical-fragment-batch-count batch)
                (logical-reader-state-next-chunk state) (logical-fragment-batch-next batch)
                (logical-reader-state-change-bytes state)
                (logical-recovery-assembler-bytes (logical-fragment-batch-assembler batch)))
          (when change
            (setf (logical-reader-state-row-p state) t)
            (logical-reader-store-change state change))))
      (progn
        (when (logical-reader-state-fragment-batch state)
          (error "logical WAL batch mixes fragment and legacy records"))
        (multiple-value-bind (xid count next-index change-bytes changes events)
            (let ((*logical-validation-only* nil))
              (wal-advance-logical-change-chunk
               record (logical-reader-state-xid state) (logical-reader-state-chunk-count state)
               (logical-reader-state-next-chunk state) (logical-reader-state-change-bytes state)
               (not (null *logical-reader-spool-scope*))))
          (setf (logical-reader-state-xid state) xid
                (logical-reader-state-chunk-count state) count
                (logical-reader-state-next-chunk state) next-index
                (logical-reader-state-change-bytes state) change-bytes)
          (loop for change in changes
                for event in (if events events (make-list (length changes))) do
                  (setf (logical-reader-state-row-p state) t)
                  (if events (logical-reader-store-validated-event state change event)
                      (logical-reader-store-change state change))))))
  (values))

(defun wal-logical-reader-add-catalog-event (state record)
  (unless (logical-reader-state-batch-open-p state)
    (error "logical catalog event appears outside a WAL batch"))
  (when (or (logical-reader-state-chunk-count state)
            (logical-reader-state-catalog-p state)
            (logical-reader-state-row-p state))
    (error "logical catalog event is mixed with other changes in a WAL batch"))
  (unless (zerop (wal-record-xid record))
    (error "logical catalog event must not carry a transaction ID"))
  (let* ((bytes (wal-record-payload record))
         (change (logical-decode-catalog-event bytes)))
    (setf (logical-reader-state-catalog-p state) t)
    (when (= (logical-change-database-oid change)
             (logical-reader-state-database-oid state))
      (let ((next-bytes (+ (logical-reader-state-change-bytes state)
                           (length bytes))))
        (when (> next-bytes +max-logical-wal-transaction-bytes+)
          (error "logical catalog event exceeds the 65 MiB transaction limit"))
        (setf (logical-reader-state-change-bytes state) next-bytes)
        (logical-reader-store-change state change))))
  (values))

(defun wal-logical-reader-note-catalog-chunk (state record)
  (unless (and (logical-reader-state-batch-open-p state)
               (not (logical-reader-state-catalog-p state)))
    (error "WAL catalog chunk is outside the catalog batch prefix"))
  (setf (logical-reader-state-catalog-prefix state)
        (wal-note-catalog-chunk-prefix record (logical-reader-state-catalog-prefix state)))
  (values))

(defun wal-logical-reader-finish-batch (state record &optional (emit t))
  "Validate and finish a batch; retain its transaction only when EMIT is true."
  (unless (logical-reader-state-batch-open-p state)
    (error "logical WAL terminal appears outside a batch"))
  (wal-check-catalog-chunk-prefix record (logical-reader-state-catalog-prefix state))
  (let* ((record-type (wal-record-type record))
         (catalog-terminal-p
           (member record-type (list +wal-record-catalog+
                                     +wal-record-catalog-commit+)))
         (changes
           (remove-if-not
            (lambda (change)
              (= (logical-change-database-oid change)
                 (logical-reader-state-database-oid state)))
            (logical-reader-state-changes state)))
         (metadata (when (wal-empty-metadata-terminal-type-p record-type)
                     (wal-validate-empty-metadata-terminal record *wal-recovery-reservation-batch-clean-p*)))
         (commit-timestamp nil)
         (spool (logical-reader-state-spool state))
         (has-changes (or changes spool))
         (catalog-event-p (or (logical-reader-state-catalog-p state)
                              (some (lambda (change) (member (logical-change-kind change)
                                                             '(:ddl :sequence-state))) changes)))
         (row-change-p (or (logical-reader-state-row-p state)
                           (some (lambda (change) (member (logical-change-kind change)
                                                          '(:insert :update :delete :truncate))) changes))))
    (cond
      ((wal-transaction-terminal-type-p record-type)
       ;; Even a batch without local changes advances the reader's progress.
       (setf commit-timestamp (wal-record-commit-timestamp record))
       (when (logical-reader-state-fragment-batch state)
         (logical-fragment-batch-finish (logical-reader-state-fragment-batch state)
                                        (wal-record-xid record)
                                        (= record-type +wal-record-catalog-transaction-commit+)))
       (when catalog-event-p
         (error "logical catalog events are attached to a row commit"))
       (when (logical-reader-state-chunk-count state)
         (unless (and (= (wal-record-xid record)
                         (logical-reader-state-xid state))
                      (= (logical-reader-state-next-chunk state)
                         (logical-reader-state-chunk-count state)))
           (error "logical WAL chunks do not match their commit record")))
       (when (and emit has-changes)
         (when spool (logical-spool-seal spool))
         (push (make-logical-transaction :spool spool :xid (wal-record-xid record)
                                         :commit-timestamp commit-timestamp
                                         :commit-record-lsn (wal-record-start record)
                                         :commit-lsn (wal-record-end record)
                                         :changes changes)
               (logical-reader-state-transactions state))
         (setf (logical-reader-state-spool state) nil)))
      (catalog-terminal-p
       (when (or (logical-reader-state-chunk-count state) row-change-p)
         (error "logical row changes are attached to a catalog WAL batch"))
       (when (and emit has-changes)
         (when spool (logical-spool-seal spool))
         (push (make-logical-transaction :spool spool :xid 0
                                         :commit-record-lsn (wal-record-start record)
                                         :commit-lsn (wal-record-end record)
                                         :changes changes)
               (logical-reader-state-transactions state))
         (setf (logical-reader-state-spool state) nil)))
      ((or (logical-reader-state-chunk-count state)
           (logical-reader-state-catalog-p state)
           (logical-reader-state-row-p state))
       (error "logical changes are attached to an unsupported WAL terminal")))
    (wal-logical-reader-reset-batch state nil)
    (when (= record-type +wal-record-running-xacts+)
      (running-xacts-catalog-xmin metadata))))

(defun wal-logical-reader-has-database-changes-p (state)
  (or (logical-reader-state-spool state)
      (some (lambda (change)
              (= (logical-change-database-oid change)
                 (logical-reader-state-database-oid state)))
            (logical-reader-state-changes state))))

(defun wal-logical-reader-validate-limits
    (max-transactions max-bytes max-scan-bytes)
  (unless (and (integerp max-transactions) (plusp max-transactions))
    (ereport "22023" "logical read transaction limit must be positive"))
  (unless (and (integerp max-bytes) (plusp max-bytes))
    (ereport "22023" "logical read byte limit must be positive"))
  (unless (and (integerp max-scan-bytes) (plusp max-scan-bytes))
    (ereport "22023" "logical WAL scan byte limit must be positive"))
  (values))

(defun wal-logical-reader-return (transactions progress-lsn exhausted-p &optional catalog-evidence)
  "Return transactions, the processed frontier and whether the scan reached its
captured horizon. An early limit returns false for exhaustion."
  (when (and *wal-logical-slot-owner*
             (integerp progress-lsn))
    (setf *wal-logical-slot-read-progress*
          (max (or *wal-logical-slot-read-progress* progress-lsn)
               progress-lsn)))
  (values transactions progress-lsn exhausted-p catalog-evidence))

;; Imported reads do not grant ACK publication.  Check that fence before
;; persisting standard feedback, even if the reader has returned progress.

(defun wal-acknowledge-standard-replication-slot
    (name acknowledged-lsn restart-floor sent-lsn &optional catalog-evidence)
  "Persist exact standard feedback while retaining an aligned decoding cursor.
RESTART-FLOOR is a complete batch boundary at or below the reported flush,
tracked by the bounded sender. SENT-LSN never includes an unfinished frame."
  (sb-thread:with-mutex (*wal-lock*)
    (wal-check-healthy)
    (let ((slot (wal-find-usable-replication-slot-under-lock name)))
      (unless slot
        (ereport "42704" "replication slot ~s does not exist" name))
      (wal-check-slot-ack-publication-under-lock slot)
      (unless (and *wal-logical-slot-owner*
                   (eq *wal-logical-slot-owner*
                       (wal-replication-slot-active-owner slot)))
        (ereport "55006" "replication slot is not owned by this reader"))
      (when (eq (wal-replication-slot-wal-status slot) :lost)
        (ereport "55000" "replication slot has lost its WAL"))
      (unless (equal (wal-replication-slot-plugin slot) "pgoutput")
        (ereport "55000" "standard feedback requires a pgoutput slot"))
      (unless (and (integerp acknowledged-lsn)
                   (<= 0 acknowledged-lsn #xFFFFFFFFFFFFFFFF))
        (ereport "22023" "invalid standard feedback position"))
      (when (<= acknowledged-lsn (wal-replication-slot-confirmed-flush-lsn slot))
        (return-from wal-acknowledge-standard-replication-slot slot))
      (unless (and (integerp acknowledged-lsn) (integerp restart-floor)
                   (integerp sent-lsn) (integerp *wal-logical-slot-read-progress*)
                   (<= 0 acknowledged-lsn sent-lsn
                       *wal-logical-slot-read-progress* *wal-durable-lsn*)
                   (<= (wal-replication-slot-restart-lsn slot)
                       restart-floor acknowledged-lsn))
        (ereport "22023" "standard feedback is outside safe replication progress"))
      (wal-persist-replication-slot-ack-under-lock
       slot acknowledged-lsn restart-floor catalog-evidence))))

(defun wal-check-logical-start-under-lock (slot name requested-lsn)
  "Check start bounds and return confirmed LSN, or NIL for initial copy."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (wal-check-healthy)
  (unless slot (ereport "42704" "replication slot \"~a\" does not exist" name))
  (when (eq (wal-replication-slot-wal-status slot) :lost)
    (ereport "55000" "replication slot \"~a\" has lost its WAL" name))
  (unless (wal-replication-slot-database-oid slot)
    (ereport "55000" "logical replication slot has no database binding"))
  (let ((confirmed (wal-replication-slot-confirmed-flush-lsn slot)))
    (if (null confirmed)
        (unless (= requested-lsn (wal-replication-slot-consistent-lsn slot))
          (ereport "22023" "initial logical replication must start at the consistent LSN"))
        (unless (<= confirmed requested-lsn *wal-durable-lsn*)
          (ereport "22023" "logical replication start LSN is outside retained durable WAL")))
    confirmed))

(defun wal-logical-slot-validate-start-position (name requested-lsn &key (validate-wal t))
  "Validate the requested initial or resumed stream boundary for NAME.
With VALIDATE-WAL false, check only current slot state before acquiring the
reader owner; the owned caller must repeat the full check."
  (unless (and (integerp requested-lsn) (<= 0 requested-lsn #xFFFFFFFFFFFFFFFF))
    (ereport "22023" "invalid logical replication start LSN"))
  (if validate-wal
      (call-with-logical-slot-terminal-check
       name requested-lsn
       (lambda (slot)
         (let ((confirmed (wal-check-logical-start-under-lock slot name requested-lsn)))
           (values (or (null confirmed) (= confirmed requested-lsn)) nil)))
       (lambda (slot found)
         (let ((confirmed (wal-check-logical-start-under-lock slot name requested-lsn)))
           (when (and confirmed (> requested-lsn confirmed) (not found))
             (ereport "22023" "logical replication start LSN must be a terminal WAL batch")))))
      (sb-thread:with-mutex (*wal-lock*)
        (wal-check-logical-start-under-lock
         (wal-find-usable-replication-slot-under-lock name) name requested-lsn)))
  (values))

(defun wal-check-logical-resume-under-lock (slot name requested-lsn)
  "Check resume bounds and reader ownership; return the confirmed LSN.
The caller must bind the actual reader owner."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (wal-check-healthy)
  (unless slot (ereport "42704" "replication slot \"~a\" does not exist" name))
  (unless (eq (wal-replication-slot-active-owner slot) *wal-logical-slot-owner*)
    (ereport "55006" "logical replication slot is not owned by this reader"))
  (let ((confirmed (wal-replication-slot-confirmed-flush-lsn slot)))
    (unless confirmed (ereport "55000" "initial copy requires its consistent-point handshake"))
    (unless (and (integerp requested-lsn) (<= confirmed requested-lsn *wal-durable-lsn*))
      (ereport "22023" "resume status is outside confirmed durable WAL"))
    confirmed))

(defun wal-logical-slot-accept-resume-position (name requested-lsn)
  "Confirm a target's durable marker as the first status on a resumed stream.
Recheck current slot permission after proving the boundary before saving it."
  (unless *wal-logical-slot-owner*
    (ereport "55000" "logical replication slot is not owned by this reader"))
  (call-with-logical-slot-terminal-check
   name requested-lsn
   (lambda (slot)
     (let ((confirmed (wal-check-logical-resume-under-lock slot name requested-lsn)))
       (if (= confirmed requested-lsn)
           (progn (setf *wal-logical-slot-read-progress* requested-lsn)
                  (values t requested-lsn))
           (values nil nil))))
   (lambda (slot found)
     (let ((confirmed (wal-check-logical-resume-under-lock slot name requested-lsn)))
       (when (> requested-lsn confirmed)
         (unless found (ereport "22023" "resume status must name a terminal WAL batch"))
         (wal-persist-replication-slot-ack-under-lock slot requested-lsn))
       (setf *wal-logical-slot-read-progress* requested-lsn)
       requested-lsn))))

(defstruct wal-retained-slot-scan
  name slot owner database plugin timeline namespace start end cursor pin continuation)

(defun wal-retained-slot-scan-validate-under-lock (scan)
  "Recheck the slot, owner, pin, timeline and namespace before reading.
These checks fence supported source switches while the scan is active. CLOG
reset can change the internal writer incarnation without replacing the selected
WAL source or invalidating the retention pin, so it is not compared here."
  (wal-check-healthy)
  (let ((slot (wal-find-usable-replication-slot-under-lock (wal-retained-slot-scan-name scan))))
    (unless (and (eq slot (wal-retained-slot-scan-slot scan))
                 (eq (wal-replication-slot-active-owner slot) (wal-retained-slot-scan-owner scan))
                 (eq (wal-replication-slot-wal-status slot) :reserved)
                 (eql (wal-replication-slot-database-oid slot) (wal-retained-slot-scan-database scan))
                 (equal (wal-replication-slot-plugin slot) (wal-retained-slot-scan-plugin scan))
                 (eql *wal-insert-timeline* (wal-retained-slot-scan-timeline scan))
                 (eq *wal-segment-namespace* (wal-retained-slot-scan-namespace scan))
                 (eql (gethash (wal-retained-slot-scan-pin scan) *wal-snapshot-retention-pins*)
                      (wal-retained-slot-scan-start scan)))
      (error "logical replication slot changed or lost retained WAL during scan"))))

(defstruct (wal-retained-slot-scan-scope (:constructor %make-wal-retained-slot-scan-scope))
  ;; The dispatch closes over the frozen principal and its revocation state.
  (scan nil :read-only t) (purpose nil :read-only t)
  (thread nil :read-only t) (mutex nil :read-only t)
  (dispatch nil :read-only t))

(defvar *wal-retained-slot-scan-scopes* nil)

(defun wal-retained-slot-scan-check-frozen-under-lock (scan snapshot)
  "Check the frozen principal; only the scan cursor may change."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (unless (and
           (equal (wal-retained-slot-scan-name scan) (wal-retained-slot-scan-name snapshot))
           (eq (wal-retained-slot-scan-slot scan) (wal-retained-slot-scan-slot snapshot))
           (eq (wal-retained-slot-scan-owner scan) (wal-retained-slot-scan-owner snapshot))
           (eql (wal-retained-slot-scan-database scan) (wal-retained-slot-scan-database snapshot))
           (equal (wal-retained-slot-scan-plugin scan) (wal-retained-slot-scan-plugin snapshot))
           (eql (wal-retained-slot-scan-timeline scan) (wal-retained-slot-scan-timeline snapshot))
           (eq (wal-retained-slot-scan-namespace scan) (wal-retained-slot-scan-namespace snapshot))
           (eql (wal-retained-slot-scan-start scan) (wal-retained-slot-scan-start snapshot))
           (eql (wal-retained-slot-scan-end scan) (wal-retained-slot-scan-end snapshot))
           (eq (wal-retained-slot-scan-pin scan) (wal-retained-slot-scan-pin snapshot))
           (eq (wal-retained-slot-scan-continuation scan)
               (wal-retained-slot-scan-continuation snapshot)))
    (error "logical retained scan changed its frozen principal"))
  (wal-retained-slot-scan-validate-under-lock scan)
  t)

(defun wal-retained-slot-scan-capture-scope-under-lock (scan purpose)
  "Capture a private snapshot and revocable, purpose-bound scan scope.
Release removes the original pin even if the scan was changed."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((snapshot (copy-wal-retained-slot-scan scan))
        (thread sb-thread:*current-thread*) (mutex *wal-lock*) (active t) (failed nil))
    (setf (wal-retained-slot-scan-name snapshot) (copy-seq (wal-retained-slot-scan-name scan))
          (wal-retained-slot-scan-plugin snapshot) (copy-seq (wal-retained-slot-scan-plugin scan)))
    (%make-wal-retained-slot-scan-scope
     :scan scan :purpose (ecase purpose (:stream :stream) (:terminal-check :terminal-check))
     :thread thread :mutex mutex
     :dispatch
     (lambda (operation)
       (unless (and (eq thread sb-thread:*current-thread*) (eq mutex *wal-lock*)
                    (sb-thread:holding-mutex-p mutex))
         (error "logical retained scan principal changed thread or WAL mutex"))
       (ecase operation
         (:check
          (unless (and active (not failed))
            (error "logical retained scan principal ended or failed"))
          (sb-sys:without-interrupts
            (let ((complete nil))
              (unwind-protect
                   (multiple-value-prog1
                       (sb-sys:with-local-interrupts
                         (wal-retained-slot-scan-check-frozen-under-lock scan snapshot))
                     (setf complete t))
                (unless complete (setf failed t))))))
         (:release
          (sb-sys:without-interrupts
            (setf active nil)
            (remhash (wal-retained-slot-scan-pin snapshot) *wal-snapshot-retention-pins*))))))))

(defun wal-retained-slot-scan-check-scope-under-lock (scan)
  "Check the registered scan on its owning thread and WAL mutex.
A foreign or copied scan is rejected before checking the live scope."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((scope (find scan *wal-retained-slot-scan-scopes*
                     :key #'wal-retained-slot-scan-scope-scan :test #'eq)))
    (unless (and scope
                 (eq sb-thread:*current-thread* (wal-retained-slot-scan-scope-thread scope))
                 (eq *wal-lock* (wal-retained-slot-scan-scope-mutex scope)))
      (error "logical retained scan has no live principal on this thread and WAL mutex"))
    (funcall (wal-retained-slot-scan-scope-dispatch scope) :check)
    scan))

(defun wal-retained-slot-scan-release-scope-under-lock (scope)
  "Revoke SCOPE and remove its captured retention pin."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (funcall (wal-retained-slot-scan-scope-dispatch scope) :release))

(declaim (ftype function logical-slot-check-primary-history logical-slot-primary-history-under-lock))

(declaim (ftype function logical-wal-reusable-continuation logical-slot-wal-scan-start-position
                logical-wal-certify-boundary))

(defun call-with-wal-retained-slot-scan (name from-lsn upto-lsn function &key replay-from-restart)
  "Capture a durable slot horizon and pin its retained start for FUNCTION.
Check known provenance against primary history before installing the pin.
This checks lineage geometry, not exact WAL bytes, slot lifetime or import
authority. With REPLAY-FROM-RESTART, capture and pin the restart anchor under
that same lock and pass the requested output position as FUNCTION's second
argument. The value :KNOWN enables replay only for slots with provenance;
other slots retain the one-argument callback. A matching, rechecked continuation
may start at the requested position. Stale evidence at admission falls back to
restart replay; a source change after pinning aborts the scan. The reader must
independently prove the anchor's position role."
  (let ((scan nil) (requested nil) (replay nil) (continuation nil)
                   (scope nil) (owned-pin nil)
                   (*wal-retained-slot-scan-scopes* *wal-retained-slot-scan-scopes*))
    (unwind-protect
         (progn
           (sb-sys:without-interrupts
             (sb-thread:with-mutex (*wal-lock*)
               (wal-check-healthy)
               (let* ((slot (wal-find-usable-replication-slot-under-lock name))
                      (owner (and slot (wal-replication-slot-active-owner slot)))
                      (start (and slot (or from-lsn (wal-replication-slot-confirmed-flush-lsn slot)
                                           (wal-replication-slot-consistent-lsn slot))))
                      (end (or upto-lsn *wal-durable-lsn*)))
                 (unless slot (ereport "42704" "replication slot does not exist"))
                 (unless (and *wal-logical-slot-owner* (eq owner *wal-logical-slot-owner*))
                   (ereport "55000" "logical replication slot is not owned by this reader"))
                 (unless (eq (wal-replication-slot-wal-status slot) :reserved)
                   (ereport "55000" "logical replication slot has lost its WAL"))
                 (unless (wal-replication-slot-confirmed-flush-lsn slot)
                   (ereport "55000" "logical replication slot initial copy is not acknowledged"))
                 (unless (and (integerp (wal-replication-slot-database-oid slot)) start)
                   (ereport "55000" "logical replication slot is not initialized"))
                 (unless (and (integerp start) (>= start (wal-replication-slot-restart-lsn slot)))
                   (ereport "22023" "logical replication cursor is outside retained WAL"))
                 (unless (and (integerp end) (<= start end *wal-durable-lsn*))
                   (ereport "22023" "logical replication read end is outside durable WAL"))
                 (when (wal-replication-slot-logical-provenance slot)
                   (logical-slot-check-primary-history
                    slot (logical-slot-primary-history-under-lock)))
                 (setf requested start
                       replay (and replay-from-restart
                                   (or (not (eq replay-from-restart :known))
                                       (wal-replication-slot-logical-provenance slot))))
                 (when replay
                   (setf continuation (logical-wal-reusable-continuation slot requested end)
                         start (if continuation requested (wal-replication-slot-restart-lsn slot))))
                 (let ((pin (gensym "LOGICAL-SCAN-PIN-")))
                   (setf scan (make-wal-retained-slot-scan
                               :name name :slot slot :owner owner
                               :database (wal-replication-slot-database-oid slot)
                               :plugin (copy-seq (wal-replication-slot-plugin slot))
                               :timeline *wal-insert-timeline* :namespace *wal-segment-namespace*
                               :start start :end end :cursor start :pin pin :continuation continuation))
                   (setf owned-pin pin
                         (gethash pin *wal-snapshot-retention-pins*) start
                         scope (wal-retained-slot-scan-capture-scope-under-lock scan :stream))
                   (push scope *wal-retained-slot-scan-scopes*)))))
           (if replay
               (funcall function scan requested)
               (funcall function scan)))
      (when owned-pin
        (sb-sys:without-interrupts
          (sb-thread:with-mutex (*wal-lock*)
            (if scope
                (wal-retained-slot-scan-release-scope-under-lock scope)
                (remhash owned-pin *wal-snapshot-retention-pins*))))))))

(defun wal-retained-slot-scan-next (scan)
  "Copy one retained durable record under the lock, then validate it outside."
  (let ((bytes nil) (record-lsn nil))
    (sb-thread:with-mutex (*wal-lock*)
      (wal-retained-slot-scan-validate-under-lock scan)
      (let ((cursor (wal-retained-slot-scan-cursor scan))
            (end (wal-retained-slot-scan-end scan))
            (gap-remaining nil))
        (when (= cursor end) (return-from wal-retained-slot-scan-next nil))
        (when (> cursor end) (error "retained WAL scan passed its durable horizon"))
        (loop
          for segment = (floor cursor +wal-segment-size+)
          for offset = (mod cursor +wal-segment-size+)
          for path = (wal-segment-path segment (wal-retained-slot-scan-timeline scan)
                                       (wal-retained-slot-scan-namespace scan))
          do (let ((stream nil) (size nil))
               (unwind-protect
                    (progn
                      (sb-sys:without-interrupts
                        (multiple-value-setq (stream size)
                          (open-bounded-regular-file path +wal-segment-size+)))
                      (cond
                        ((> offset size) (error "retained WAL scan offset exceeds segment"))
                        ((= offset size)
                         (let ((next (* (1+ segment) +wal-segment-size+)))
                           (when (or gap-remaining (zerop offset))
                             (error "empty retained WAL segment"))
                           (unless (<= next end) (error "retained WAL scan stops before its horizon"))
                           (setf gap-remaining (- +wal-segment-size+ offset)
                                 cursor next)))
                        (t
                         (when (< (- size offset) +wal-header-size+)
                           (error "incomplete retained WAL header"))
                         (unless (file-position stream offset) (error "cannot seek retained WAL"))
                         (let ((header (make-array +wal-header-size+ :element-type '(unsigned-byte 8))))
                           (unless (= (read-sequence header stream) +wal-header-size+)
                             (error "cannot read retained WAL header"))
                           (let ((length (wal-u32 header 8)))
                             (when (and gap-remaining (<= length gap-remaining))
                               (error "invalid retained WAL segment rotation gap"))
                             (unless (and (<= +wal-header-size+ length +wal-segment-size+)
                                          (<= (+ offset length) size +wal-segment-size+)
                                          (<= (+ cursor length) end))
                               (error "invalid or incomplete retained WAL record"))
                             (setf bytes (make-array length :element-type '(unsigned-byte 8))
                                   record-lsn cursor)
                             (unless (file-position stream offset) (error "cannot seek retained WAL"))
                             (unless (= (read-sequence bytes stream) length)
                               (error "cannot read retained WAL record")))))))
                 (when stream (close stream))))
          when bytes do (return))))
    (let ((record (wal-decode-record bytes record-lsn)))
      (wal-require-ordinary-record-type (wal-record-type record))
      (setf (wal-retained-slot-scan-cursor scan) (wal-record-end record))
      record)))

(declaim (ftype function logical-wal-cursor-next logical-wal-cursor-check-scope
                logical-slot-wal-start-proven-p call-with-logical-slot-wal-cursor-from-scan))

(defun wal-logical-reader-next-record (scan cursor)
  "Read the next ordinary record. Logical cursors consume checked end-of-recovery
metadata; the legacy scan path rejects it."
  (if (null cursor)
      (wal-retained-slot-scan-next scan)
      (loop
        (multiple-value-bind (record bytes owner carrier kind) (logical-wal-cursor-next cursor)
          (declare (ignore bytes owner carrier))
          (unless record (return nil))
          (ecase kind
            (:ordinary (return record))
            (:end-of-recovery))))))

(defun wal-logical-slot-read-transactions-from-scan
    (scan max-transactions max-bytes max-scan-bytes
     &key cursor (output-start (wal-retained-slot-scan-start scan)) allow-filter)
  "Read complete batches and return transactions, progress, exhaustion and the
last finished terminal and complete catalog horizon evidence in reverse WAL order.  Replay before OUTPUT-START validates independently
within the frozen horizon.  MAX-SCAN-BYTES is a soft forward limit measured
from OUTPUT-START to completed ordinary batch progress, including WAL without
rows; it is not a cap on total decoding. Check limits at completed batches
and leave an incomplete tail invisible."
  (let* ((start-lsn output-start)
         (end-lsn (wal-retained-slot-scan-end scan))
         (boundary-proven (or allow-filter (= start-lsn (wal-retained-slot-scan-start scan)))))
    (when (= (wal-retained-slot-scan-start scan) end-lsn)
      (return-from wal-logical-slot-read-transactions-from-scan
        (values '() start-lsn t nil)))
    (let ((*wal-recovery-reservation-batch-clean-p* nil)
          (state (make-logical-reader-state :database-oid (wal-retained-slot-scan-database scan)))
          (transaction-count 0) (change-bytes 0) (progress-lsn start-lsn) (finished-terminal nil)
          (catalog-evidence nil) (catalog-evidence-count 0)
          (track-catalog (equal (wal-retained-slot-scan-plugin scan) "pgoutput")))
      (unwind-protect
           (progn
             (loop for record = (wal-logical-reader-next-record scan cursor)
                   while record do
                     (wal-note-recovery-batch-record record)
                     (let ((record-type (wal-record-type record)))
                       (cond
                         ((= record-type +wal-record-batch-start+)
                          (wal-logical-reader-start-batch state))
                         ((= record-type +wal-record-logical-changes+)
                          (wal-logical-reader-add-chunk state record))
                         ((= record-type +wal-record-logical-catalog-event+)
                          (wal-logical-reader-add-catalog-event state record))
                         ((= record-type +wal-record-catalog-chunk+)
                          (wal-logical-reader-note-catalog-chunk state record))
                         ((wal-terminal-record-type-p record-type)
                          (let* ((emit (> (wal-record-end record) start-lsn))
                                 (has-changes
                                   (and (member record-type
                                                (list +wal-record-commit+ +wal-record-catalog+
                                                      +wal-record-catalog-commit+
                                                      +wal-record-catalog-transaction-commit+))
                                        (wal-logical-reader-has-database-changes-p state)))
                                 (batch-bytes (logical-reader-state-change-bytes state)))
                            (when (and emit (not boundary-proven))
                              (error "requested position is not a completed logical WAL boundary"))
                            (when (and emit has-changes (plusp transaction-count)
                                       (or (>= transaction-count max-transactions)
                                           (> (+ change-bytes batch-bytes) max-bytes)))
                              (return-from wal-logical-slot-read-transactions-from-scan
                                (values (nreverse (logical-reader-state-transactions state))
                                        progress-lsn nil finished-terminal catalog-evidence)))
                            (let ((xmin (wal-logical-reader-finish-batch state record emit)))
                              (when (and emit xmin track-catalog)
                                (push (cons (wal-record-end record) xmin) catalog-evidence)
                                (incf catalog-evidence-count)))
                            (setf finished-terminal (wal-record-end record))
                            (when (= (wal-record-end record) start-lsn)
                              (setf boundary-proven t))
                            (when emit
                              (setf progress-lsn (wal-record-end record))
                              (when has-changes
                                (incf transaction-count)
                                (incf change-bytes batch-bytes))
                              (when (or (>= transaction-count max-transactions)
                                        (>= change-bytes max-bytes)
                                        (>= catalog-evidence-count 64)
                                        (>= (- progress-lsn start-lsn) max-scan-bytes))
                                (return-from wal-logical-slot-read-transactions-from-scan
                                  (values (nreverse (logical-reader-state-transactions state))
                                          progress-lsn nil finished-terminal catalog-evidence)))))))))
             (unless boundary-proven
               (error "requested position is not a completed logical WAL boundary"))
             (values (nreverse (logical-reader-state-transactions state)) progress-lsn t finished-terminal catalog-evidence))
        (wal-logical-reader-reset-batch state nil)))))

(defun wal-logical-slot-read-transactions-from-cursor
    (scan requested allow-filter max-transactions max-bytes max-scan-bytes)
  "Read with a fresh cursor scope and certify only a returned finished prefix.
Recheck the scope before certification. Cursor position, an unaligned filter
baseline and end-of-recovery alone do not establish a continuation."
  (multiple-value-bind (owner role)
      (sb-thread:with-mutex (*wal-lock*) (logical-slot-wal-scan-start-position scan))
    (call-with-logical-slot-wal-cursor-from-scan
     scan owner role
     (lambda (cursor source)
       (multiple-value-bind (transactions progress exhausted finished-terminal catalog-evidence)
           (wal-logical-slot-read-transactions-from-scan
            scan max-transactions max-bytes max-scan-bytes
            :cursor cursor :output-start requested :allow-filter allow-filter)
         (sb-thread:with-mutex (*wal-lock*)
           (logical-wal-cursor-check-scope cursor)
           (when (and (not (wal-replication-slot-child-owner (wal-retained-slot-scan-slot scan)))
                      (eql progress finished-terminal))
             (setf *wal-logical-slot-read-continuation*
                   (logical-wal-certify-boundary source progress)))
           (wal-logical-reader-return transactions progress exhausted catalog-evidence))))
     :batch-policy :logical-reader)))

(defun wal-logical-slot-read-transactions
    (name &key upto-lsn from-lsn
            (max-transactions +max-logical-read-transactions+)
            (max-bytes +max-logical-read-bytes+)
            (max-scan-bytes +max-logical-read-scan-bytes+))
  "Read committed transactions at a pinned, fixed durable horizon.
Return transactions, processed progress and a third value indicating that the
scan reached its horizon rather than stopping at a configured limit.
MAX-SCAN-BYTES is a soft forward limit at completed batch boundaries, measured
from the requested output position, including batches without rows.  Replay
before that position is separate, interruptible validation within the frozen
horizon. This limit does not bound total WAL decoded."
  (wal-logical-reader-validate-limits max-transactions max-bytes max-scan-bytes)
  (call-with-wal-retained-slot-scan
   name from-lsn upto-lsn
   (lambda (scan &optional requested)
     (if requested
         (wal-logical-slot-read-transactions-from-cursor
          scan requested (and (null from-lsn) (equal (wal-retained-slot-scan-plugin scan) "pgoutput"))
          max-transactions max-bytes max-scan-bytes)
         (multiple-value-bind (transactions progress exhausted)
             (wal-logical-slot-read-transactions-from-scan scan max-transactions max-bytes max-scan-bytes)
           (sb-thread:with-mutex (*wal-lock*)
             (wal-retained-slot-scan-validate-under-lock scan)
             (wal-logical-reader-return transactions progress exhausted)))))
   :replay-from-restart :known))

(defun wal-logical-slot-acknowledge (name acknowledged-lsn)
  "Acknowledge scanned WAL after all preceding row changes are durable."
  (unless *wal-logical-slot-owner*
    (ereport "55000" "logical replication slot is not owned by this reader"))
  (unless (and (integerp acknowledged-lsn)
               (integerp *wal-logical-slot-read-progress*)
               (<= acknowledged-lsn *wal-logical-slot-read-progress*))
    (ereport "22023" "logical acknowledgment is past the reader's progress LSN"))
  (wal-acknowledge-replication-slot
   name acknowledged-lsn *wal-logical-slot-owner*))
