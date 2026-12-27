;;;; protocol.lisp -- logical replication commands and pgoutput v1 framing.

(in-package #:pg)

(declaim (ftype function wal-sender-stream-logical-ready call-with-logical-stream-io
                logical-stream-read-status logical-stream-acknowledge-shutdown
                standard-finish-shutdown))

(defvar *logical-copy-frame-writer* nil)

(define-condition logical-stream-disconnect (error) ())

(defstruct logical-replication-command
  type slot-name plugin snapshot-action requested-lsn protocol-version options)

(defparameter +logical-replication-types+
  '(:bool :uuid :int2 :int4 :int8 :varchar :text :bytea :json :jsonb :numeric :float4 :float8
    :date :time :timestamp :timestamptz :interval :timetz :bytea-array :json-array :jsonb-array
    :bool-array :int2-array :int4-array :int8-array :text-array :varchar-array :uuid-array)
  "SQL types supported by the pgoutput row encoder.")

(defun replication-command-words (query)
  "Tokenize repl_scanner-style quoted words, C whitespace and command punctuation."
  (let ((words nil) (position 0) (length (length query)))
    (loop while (< position length)
          for character = (char query position)
          do (cond
               ((sql-array-space-p character) (incf position))
               ((find character '(#\( #\) #\, #\;))
                (push (string character) words) (incf position))
               ((find character '(#\' #\"))
                (let ((start position))
                  (setf position (nth-value 1 (scan-quoted-text query position character)))
                  (push (subseq query start position) words)))
               (t
                (let ((start position))
                  (loop while (and (< position length)
                                   (not (sql-array-space-p (char query position)))
                                   (not (find (char query position) '(#\( #\) #\, #\; #\' #\"))))
                        do (incf position))
                  (push (subseq query start position) words)))))
    (setf words (nreverse words))
    (when (equal (car (last words)) ";") (setf words (butlast words)))
    (when (member ";" words :test #'equal)
      (ereport "42601" "expected a single replication command"))
    words))

(defun replication-command-identifier (word)
  "Decode an IDENT with C's ASCII folding and UTF8-safe name clipping."
  (unless (and word (plusp (length word)))
    (ereport "42601" "expected a replication identifier"))
  (if (char= (char word 0) #\")
      (let ((value (scan-quoted-text word 0 #\")))
        (when (zerop (length value))
          (ereport "42601" "zero-length delimited identifier"))
        (sql-name-input value))
      (labels ((letter-p (character)
                 (or (find character "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_")
                     (>= (char-code character) 128))))
        (unless (and (letter-p (char word 0))
                     (every (lambda (character)
                              (or (letter-p character) (find character "0123456789$")))
                            word))
          (ereport "42601" "invalid replication identifier"))
        (sql-name-input
         (map 'string (lambda (character)
                        (if (<= 65 (char-code character) 90)
                            (code-char (+ 32 (char-code character))) character))
              word)))))

(defun replication-command-value (word)
  (cond
    ((null word) nil)
    ((char= (char word 0) #\') (scan-quoted-text word 0 #\'))
    ((every (lambda (character) (find character "0123456789")) word) word)
    (t (replication-command-identifier word))))

(defun parse-replication-generic-options (words)
  "Read the nonempty comma-separated generic_option_list in repl_gram.y."
  (unless (and (equal (first words) "(") (equal (car (last words)) ")"))
    (ereport "42601" "expected parenthesized replication options"))
  (let ((remaining (butlast (rest words))) (options nil))
    (unless remaining (ereport "42601" "expected a replication option"))
    (loop
      (let* ((name (replication-command-identifier (pop remaining)))
             (value (unless (or (null remaining) (equal (first remaining) ","))
                      (pop remaining))))
        (when value (replication-command-value value))
        (push (cons name value) options))
      (unless remaining (return))
      (unless (and (equal (pop remaining) ",") remaining)
        (ereport "42601" "expected another comma-separated replication option")))
    (nreverse options)))

(defun replication-option-boolean (name word)
  "Match defGetBoolean, including the distinction between UCONST and strings."
  (cond
    ((null word) t)
    ((every (lambda (character) (find character "0123456789")) word)
     (let ((value (parse-integer word)))
       (case value
         (0 nil) (1 t)
         (otherwise (ereport "42601" "~a requires a Boolean value" name)))))
    (t
     (let ((value (replication-command-value word)))
       (cond ((member value '("true" "on") :test #'string-equal) t)
             ((member value '("false" "off") :test #'string-equal) nil)
             (t (ereport "42601" "~a requires a Boolean value" name)))))))

(defun parse-create-slot-options (words)
  "Normalize legacy spelling and apply parseCreateReplSlotOptions rules."
  (let ((options
          (if (equal (first words) "(")
              (parse-replication-generic-options words)
              (loop for word in words
                    collect (cond
                              ((string-equal word "EXPORT_SNAPSHOT")
                               (cons "snapshot" "'export'"))
                              ((string-equal word "NOEXPORT_SNAPSHOT")
                               (cons "snapshot" "'nothing'"))
                              ((string-equal word "USE_SNAPSHOT")
                               (cons "snapshot" "'use'"))
                              ((string-equal word "TWO_PHASE") (cons "two_phase" nil))
                              ((string-equal word "RESERVE_WAL") (cons "reserve_wal" nil))
                              ((string-equal word "REPLACE_PENDING") (cons "replace_pending" nil))
                              (t (ereport "42601" "invalid replication slot option"))))))
        (seen nil) (snapshot :export) (binary-bytea nil) (replace-pending nil))
    (dolist (option options)
      (let ((name (car option)) (word (cdr option)))
        (when (member name seen :test #'equal)
          (ereport "42601" "conflicting or redundant options"))
        (push name seen)
        (cond
          ((equal name "snapshot")
           (unless word (ereport "42601" "snapshot requires a parameter"))
           (let ((value (replication-command-value word)))
             (setf snapshot
                   (cond ((equal value "export") :export)
                         ((equal value "nothing") :nothing)
                         ((equal value "use") :use)
                         (t (ereport "22023" "unrecognized snapshot action"))))))
          ((member name '("two_phase" "failover") :test #'equal)
           (when (replication-option-boolean name word)
             (ereport "0A000" "~a slots are not supported" name)))
          ((equal name "binary_bytea")
           (setf binary-bytea (replication-option-boolean name word)))
          ((equal name "replace_pending")
           (setf replace-pending (replication-option-boolean name word)))
          ((equal name "reserve_wal")
           (ereport "42601" "reserve_wal is only valid for physical slots"))
          (t (ereport "42601" "unrecognized replication slot option ~a" name)))))
    (values snapshot binary-bytea replace-pending)))

(defun parse-create-replication-slot (words)
  (let* ((slot-name (replication-command-identifier (second words)))
         (remaining (cddr words)))
    (when (string-equal (first remaining) "TEMPORARY")
      (ereport "0A000" "temporary replication slots are not supported"))
    (unless (and (string-equal (first remaining) "LOGICAL") (second remaining))
      (ereport "42601" "expected LOGICAL and an output plugin"))
    (unless (wal-valid-replication-slot-name-p slot-name)
      (ereport "42602" "invalid replication slot name ~s" slot-name))
    (let ((plugin (replication-command-identifier (second remaining))))
      (multiple-value-bind (snapshot binary-bytea replace-pending)
          (parse-create-slot-options (cddr remaining))
        (unless (or (equal plugin "pgoutput") (wal-native-slot-plugin-p plugin))
          (ereport "0A000" "unsupported output plugin ~s" plugin))
        (when (and (wal-native-slot-plugin-p plugin) (not (eq snapshot :export)))
          (ereport "0A000" "pg_lisp slots require an exported snapshot"))
        (when (and replace-pending (not (equal plugin "pg_lisp_transactional")))
          (ereport "0A000" "pending replacement requires the native transactional plugin"))
        (when (and binary-bytea (not (wal-native-slot-plugin-p plugin)))
          (ereport "0A000" "binary_bytea slot profile requires pg_lisp"))
        (make-logical-replication-command
         :type :create :slot-name slot-name :plugin plugin :snapshot-action snapshot
         :options (append (when binary-bytea (list (cons "binary_bytea" t)))
                          (when replace-pending (list (cons "replace_pending" t)))))))))

(defun parse-replication-lsn (text)
  "Parse an LSN value, reporting invalid text as a data error."
  (or (parse-wal-lsn text)
      (ereport "22P02" "invalid replication LSN ~s" text)))

(defun parse-replication-start-lsn (text)
  "Parse a START_REPLICATION location, reporting invalid syntax as a command error."
  (or (parse-wal-lsn text)
      (ereport "42601" "invalid streaming start location")))

(declaim (ftype function parse-native-physical-start start-native-physical-replication))

(declaim (ftype function parse-native-physical-prepare prepare-native-physical-follow))

(declaim (ftype function parse-native-physical-release release-native-physical-follow))

(declaim (ftype function parse-native-physical-bootstrap-release release-native-physical-bootstrap))

(declaim (ftype function parse-native-physical-prove-retained prove-native-physical-retained))

(defun parse-timeline-history-command (words)
  (unless (and (= (length words) 2) (plusp (length (second words)))
               (every (lambda (character) (find character "0123456789")) (second words)))
    (ereport "42601" "expected TIMELINE_HISTORY positive_timeline"))
  (let ((timeline (parse-integer (second words))))
    (unless (<= 1 timeline #xffffffff) (ereport "42601" "invalid timeline ~a" timeline))
    (make-logical-replication-command
     :type :timeline-history :options (list (cons "timeline" timeline)))))

(declaim (ftype function parse-native-backup-lease-command
                execute-native-backup-lease-command start-native-backup-lease-capture))

;; Keep the lease verbs here before the parser. The command parser, wire
;; handlers and client use this table for the same names and command types.
(defparameter *physical-backup-lease-wire-verbs*
  '(("CAPTURE_BACKUP_NATIVE" . :physical-lease-capture)
    ("BACKUP_LEASE_STATUS" . :physical-lease-status)
    ("BACKUP_LEASE_ABORT" . :physical-lease-abort)
    ("BACKUP_LEASE_HANDOFF" . :physical-lease-handoff)
    ("BACKUP_LEASE_CLEANUP_SELECTED" . :physical-lease-cleanup-selected)
    ("BACKUP_LEASE_PREPARE_FOLLOW" . :physical-lease-prepare-follow)
    ("BACKUP_LEASE_CANCEL_FOLLOW" . :physical-lease-cancel-follow)
    ("BACKUP_LEASE_PROVE_REWIND" . :physical-lease-prove-rewind)
    ("CAPTURE_REWIND_NATIVE" . :physical-lease-capture-rewind)
    ("REPLAY_REWIND_NATIVE" . :physical-lease-replay-rewind)))

(defun parse-replication-command (query)
  (let* ((words (replication-command-words query))
         (verb (and words (string-upcase (first words)))))
    (cond
      ((equal verb "IDENTIFY_SYSTEM")
       (unless (= (length words) 1)
         (ereport "42601" "IDENTIFY_SYSTEM does not accept options"))
       (make-logical-replication-command :type :identify))
      ((equal verb "SHOW")
       (unless (= (length words) 2) (ereport "42601" "expected SHOW setting"))
       (make-logical-replication-command
        :type :show :options (list (cons "name" (replication-command-identifier (second words))))))
      ((equal verb "TIMELINE_HISTORY") (parse-timeline-history-command words))
      ((equal verb "BASE_BACKUP_NATIVE") (parse-native-physical-backup words))
      ((assoc verb *physical-backup-lease-wire-verbs* :test #'equal)
       (parse-native-backup-lease-command words))
      ((equal verb "PREPARE_FOLLOW") (parse-native-physical-prepare words))
      ((equal verb "PROVE_RETAINED") (parse-native-physical-prove-retained words))
      ((equal verb "IDENTIFY_REWIND_ORIGIN")
       (unless (= (length words) 1) (ereport "42601" "IDENTIFY_REWIND_ORIGIN does not accept options"))
       (make-logical-replication-command :type :physical-identify-rewind-origin))
      ((equal verb "RELEASE_FOLLOW") (parse-native-physical-release words))
      ((equal verb "RELEASE_BOOTSTRAP") (parse-native-physical-bootstrap-release words))
      ((equal verb "CREATE_REPLICATION_SLOT") (parse-create-replication-slot words))
      ((equal verb "DROP_REPLICATION_SLOT")
       (unless (or (= (length words) 2)
                   (and (= (length words) 3) (string-equal (third words) "WAIT")))
         (ereport "42601" "expected DROP_REPLICATION_SLOT name [WAIT]"))
       (let ((name (replication-command-identifier (second words))))
         (unless (wal-valid-replication-slot-name-p name)
           (ereport "42602" "invalid replication slot name ~s" name))
         (make-logical-replication-command :type :drop :slot-name name
                                           :options (when (third words)
                                                      (list (cons "wait" t))))))
      ((and (equal verb "START_REPLICATION")
            (not (and (>= (length words) 4) (string-equal (fourth words) "LOGICAL"))))
       (parse-native-physical-start words))
      ((equal verb "START_REPLICATION")
       (unless (and (<= 5 (length words))
                    (string-equal (second words) "SLOT")
                    (string-equal (fourth words) "LOGICAL"))
         (ereport "42601" "expected START_REPLICATION SLOT name LOGICAL lsn"))
       (let ((name (replication-command-identifier (third words))))
         (unless (wal-valid-replication-slot-name-p name)
           (ereport "42602" "invalid replication slot name ~s" name))
         (multiple-value-bind (version options)
             (parse-start-replication-options (nthcdr 5 words))
           (make-logical-replication-command
            :type :start :slot-name name
            :requested-lsn (parse-replication-start-lsn (fifth words))
            :protocol-version version :options options))))
      (t (ereport "42601" "unsupported replication command")))))

(defun replication-result-columns ()
  (mapcar (lambda (name)
            (make-result-column :name name :type-oid +textoid+ :typlen -1))
          '("slot_name" "consistent_point" "snapshot_name" "output_plugin")))

(defun identify-replication-system (stream)
  "Return system identity and a WAL position paired with its timeline.
On a standby, receipt ahead of replay is reported only on the replay timeline."
  (send-row-description
   stream (list (make-result-column :name "systemid" :type-oid +textoid+ :typlen -1)
                (make-result-column :name "timeline" :type-oid +int8oid+ :typlen 8)
                (make-result-column :name "xlogpos" :type-oid +textoid+ :typlen -1)
                (make-result-column :name "dbname" :type-oid +textoid+ :typlen -1)))
  (multiple-value-bind (flushed timeline)
      (if (recovery-in-progress-p) (physical-recovery-identify-position)
          (sb-thread:with-mutex (*wal-lock*) (values *wal-durable-lsn* *wal-insert-timeline*)))
    (send-data-row-text
     stream (list (format nil "~d" (catalog-system-identifier)) (format nil "~d" timeline)
                  (wal-format-lsn flushed)
                  (unless (eq (backend-replication-mode *backend*) :physical)
                    (backend-database *backend*)))))
  (send-command-complete stream "IDENTIFY_SYSTEM")
  (send-ready-for-query stream (transaction-status-char)))

(defun send-create-replication-slot-result (stream name boundary token &optional (plugin "pg_lisp"))
  (send-row-description stream (replication-result-columns))
  (send-data-row-text
   stream (list name (wal-format-lsn boundary) token plugin))
  (send-command-complete stream "CREATE_REPLICATION_SLOT")
  (send-ready-for-query stream (transaction-status-char)))

(defun replication-push-u64 (payload value)
  (unless (and (integerp value) (<= 0 value #xFFFFFFFFFFFFFFFF))
    (error "replication protocol integer is out of range: ~a" value))
  (loop for shift downfrom 56 to 0 by 8
        do (payload-push-byte payload (logand (ash value (- shift)) #xFF)))
  payload)

(defun replication-push-i64 (payload value)
  (replication-push-u64 payload (logand value #xFFFFFFFFFFFFFFFF)))

(defun replication-read-u64 (bytes offset)
  (unless (<= (+ offset 8) (length bytes))
    (ereport-fatal "08P01" "truncated logical replication protocol value"))
  (loop with value = 0
        for position from offset below (+ offset 8)
        do (setf value (logior (ash value 8) (aref bytes position)))
        finally (return value)))

(defun replication-read-i64 (bytes offset)
  (let ((value (replication-read-u64 bytes offset)))
    (if (logbitp 63 value) (- value (ash 1 64)) value)))

(defun replication-standby-status (stream &optional allow-copy-done feedback-handler (read-frame #'read-message-frame))
  "Read a standby status or NIL at EOF. With ALLOW-COPY-DONE, return NIL and T
for an empty CopyDone and signal EOF for an empty Terminate. When supplied,
FEEDBACK-HANDLER receives the data and catalog horizons of each interleaved
feedback message after READ-FRAME returns. Reserved XIDs become NIL."
  (loop
    (multiple-value-bind (type length-bytes payload) (funcall read-frame stream)
      (declare (ignore length-bytes))
      (cond
        ((null type) (return nil))
        ((and allow-copy-done (= type (char-code #\c))
              (typep payload '(vector (unsigned-byte 8))) (zerop (length payload)))
         (return (values nil t)))
        ((and allow-copy-done (= type (char-code #\X))
              (typep payload '(vector (unsigned-byte 8))) (zerop (length payload)))
         (error 'end-of-file :stream stream))
        ((and (= type (char-code #\d)) (= (length payload) 34)
              (= (aref payload 0) (char-code #\r)))
         (return (list :write (replication-read-u64 payload 1)
                       :flush (replication-read-u64 payload 9)
                       :apply (replication-read-u64 payload 17)
                       :reply-time (replication-read-i64 payload 25))))
        ((and feedback-handler (= type (char-code #\d)) (= (length payload) 25)
              (= (aref payload 0) (char-code #\h)))
         (flet ((horizon (offset)
                  (let* ((words (replication-read-u64 payload offset))
                         (xid (ldb (byte 32 32) words))
                         (epoch (ldb (byte 32 0) words)))
                    (when (>= xid 3)
                      (logior (ash epoch 32) xid)))))
           (funcall feedback-handler (horizon 9) (horizon 17))))
        (t
         (ereport-fatal "08P01" "expected a standby status update in CopyBoth mode"))))))

(defun send-copy-both-response (stream)
  ;; CopyBothResponse: text format and zero result columns.
  (write-message stream #\W #(0 0 0)))

(defun send-replication-copy-data (stream payload)
  (if *logical-copy-frame-writer*
      (funcall *logical-copy-frame-writer* stream payload)
      (write-message stream #\d payload)))

(defun send-logical-xlog-data (stream wal-start wal-end plugin-data)
  (let ((payload (make-payload)))
    (payload-push-byte payload (char-code #\w))
    (replication-push-u64 payload wal-start)
    (replication-push-u64 payload wal-end)
    (replication-push-i64 payload (postgres-current-timestamp))
    (payload-push payload plugin-data)
    (send-replication-copy-data stream payload)))

(defun send-logical-keepalive (stream wal-end)
  (let ((payload (make-payload)))
    (payload-push-byte payload (char-code #\k))
    (replication-push-u64 payload wal-end)
    (replication-push-i64 payload (postgres-current-timestamp))
    (payload-push-byte payload 1)
    (send-replication-copy-data stream payload)))

(defun pgoutput-type-oid (type)
  (unless (member type +logical-replication-types+)
    (error "unsupported pgoutput type ~a" type))
  (type-oid type))

(defun pgoutput-build-begin (transaction)
  ;; Compare with pgoutput_send_begin() and logicalrep_write_begin() in C.
  (let ((payload (make-payload)))
    (payload-push-byte payload (char-code #\B))
    (replication-push-u64 payload (logical-transaction-commit-lsn transaction))
    (replication-push-i64 payload 0)
    (payload-push-u32 payload (logical-transaction-xid transaction))
    payload))

(defun pgoutput-build-commit (transaction)
  ;; The source commit record is the transaction end LSN in this WAL format.
  (let ((lsn (logical-transaction-commit-lsn transaction))
        (payload (make-payload)))
    (payload-push-byte payload (char-code #\C))
    (payload-push-byte payload 0)
    (replication-push-u64 payload lsn)
    (replication-push-u64 payload lsn)
    (replication-push-i64 payload 0)
    payload))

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

(declaim (ftype function sql-array-output))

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
    (:jsonb
     (let ((counter (make-instance 'logical-utf8-output-stream :buffer nil)))
       (sql-jsonb-write value counter)
       (logical-flush-utf8-output counter)
       (pgoutput-emit-u32 sink (logical-utf8-size counter))
       (let ((writer (make-instance 'logical-utf8-output-stream :buffer sink)))
         (sql-jsonb-write value writer)
         (logical-flush-utf8-output writer))))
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

(defun call-with-pgoutput-buffered-sink (expected receiver producer)
  "Run PRODUCER with a bounded octet sink and require exactly EXPECTED bytes."
  (unless (and (integerp expected) (<= 0 expected #x7fffffff))
    (error "invalid pgoutput output length"))
  (let ((buffer (make-array 65536 :element-type '(unsigned-byte 8)))
        (used 0) (total 0))
    (labels ((flush-buffer ()
               (when (plusp used)
                 (funcall receiver buffer used)
                 (setf used 0)))
             (emit (part)
               (let ((length (if (integerp part) 1 (length part))))
                 (when (> (+ total length) expected)
                   (error "pgoutput row exceeded its measured size"))
                 (incf total length)
                 (if (integerp part)
                     (progn
                       (when (= used (length buffer)) (flush-buffer))
                       (setf (aref buffer used) part)
                       (incf used))
                     (loop for offset from 0 below length
                           for take = (min (- length offset) (- (length buffer) used))
                           do (replace buffer part :start1 used :start2 offset :end2 (+ offset take))
                              (incf used take)
                              (incf offset (1- take))
                              (when (= used (length buffer)) (flush-buffer)))))))
      (funcall producer #'emit)
      (unless (= total expected) (error "pgoutput row differed from its measured size"))
      (flush-buffer)))
  (values))

(defun pgoutput-xlog-envelope (wal-start wal-end timestamp)
  (let ((data (make-payload)))
    (payload-push-byte data (char-code #\w))
    (replication-push-u64 data wal-start)
    (replication-push-u64 data wal-end)
    (replication-push-i64 data timestamp)
    data))

(defun send-logical-row-xlog-data (stream wal-start wal-end change)
  "Send a single CopyData frame with a bounded row encoder."
  (let* ((size (pgoutput-row-change-size change))
         (envelope (pgoutput-xlog-envelope wal-start wal-end (postgres-current-timestamp)))
         (started nil) (complete nil))
    (when *logical-copy-frame-writer*
      (funcall *logical-copy-frame-writer* stream nil
               :payload-size (+ (length envelope) size)
               :producer (lambda (sink)
                           (funcall sink envelope)
                           (pgoutput-emit-row-change change sink)))
      (return-from send-logical-row-xlog-data (values)))
    (unwind-protect
         (progn
           (setf started t)
           (write-byte (char-code #\d) stream)
           (write-sequence (u32-to-bytes (+ 4 (length envelope) size)) stream)
           (write-sequence envelope stream)
           (call-with-pgoutput-buffered-sink
            size (lambda (buffer length) (write-sequence buffer stream :end length))
            (lambda (sink) (pgoutput-emit-row-change change sink)))
           (force-output stream)
           (setf complete t))
      (when (and started (not complete))
        (ignore-errors (close stream :abort t)))))
  (values))

(defun pgoutput-build-tuple (columns values &optional key-attnums unchanged-allowed-p)
  ;; logicalrep_write_tuple() preserves relation width for old key images.
  ;; ReorderBuffer's identity tuple has NULL in non-key attributes.
  (let ((payload (make-payload)))
    (unless (= (length values) (length columns))
      (error "logical row image no longer matches its relation schema"))
    (payload-push-u16 payload (length columns))
    (dolist (column columns)
      (let* ((attnum (getf column :attnum))
             (value (if (or (null key-attnums) (member attnum key-attnums))
                        (aref values (1- attnum))
                        +null+))
             (text (unless (eq value +logical-unchanged-toast+)
                     (pgoutput-value-text value (getf column :type)))))
        (cond ((eq value +logical-unchanged-toast+)
               (unless unchanged-allowed-p (error "invalid unchanged TOAST marker in pgoutput tuple"))
               (payload-push-byte payload (char-code #\u)))
              (text
               (let ((bytes (string->bytes text)))
                 (payload-push-byte payload (char-code #\t))
                 (payload-push-u32 payload (length bytes))
                 (payload-push payload bytes)))
              (t (payload-push-byte payload (char-code #\n))))))
    payload))

(defun pgoutput-build-row-change (change)
  (logical-validate-unchanged-toast change)
  (let* ((payload (make-payload))
         (keys (logical-change-key-attnums change))
         (relation-oid (logical-change-relation-oid change))
         (columns (logical-change-columns change)))
    (case (logical-change-kind change)
      (:insert
       (payload-push-byte payload (char-code #\I))
       (payload-push-u32 payload relation-oid)
       (payload-push-byte payload (char-code #\N))
       (payload-push payload
                     (pgoutput-build-tuple
                      columns (logical-change-new-values change))))
      (:update
       (payload-push-byte payload (char-code #\U))
       (payload-push-u32 payload relation-oid)
       (when (logical-change-old-values change)
         (payload-push-byte payload
                            (char-code (if keys #\K #\O)))
         (payload-push payload
                       (pgoutput-build-tuple
                        columns (logical-change-old-values change)
                        (and keys keys))))
       (payload-push-byte payload (char-code #\N))
       (payload-push payload
                     (pgoutput-build-tuple
                      columns (logical-change-new-values change) nil t)))
      (:delete
       (payload-push-byte payload (char-code #\D))
       (payload-push-u32 payload relation-oid)
       (payload-push-byte payload (char-code (if keys #\K #\O)))
       (payload-push payload
                     (pgoutput-build-tuple
                      columns (logical-change-old-values change)
                      (and keys keys))))
      (otherwise (error "unsupported logical change kind")))
    payload))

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

(defun send-logical-progress (stream lsn)
  "Send LSN only after the logical reader scanned through that safe boundary."
  (send-logical-xlog-data
   stream lsn lsn (pgoutput-build-safe-progress-message lsn)))

(defvar *pgoutput-transactional-ddl-p* nil
  "Whether the held native stream negotiated transactional DDL.")

(defun send-logical-transaction (stream transaction wal-end)
  ;; Validate the entire staged spool before emitting a transaction frame.
  (logical-transaction-map-send-changes
   transaction
   (lambda (change)
     (when (and (eq (logical-change-kind change) :transaction-ddl)
                (not *pgoutput-transactional-ddl-p*))
       (error "native stream has not negotiated transactional DDL"))
     (when (member (logical-change-kind change) '(:insert :update :delete))
       (pgoutput-build-relation change)
       (pgoutput-row-change-size change))))
  (if (zerop (logical-transaction-xid transaction))
      (let ((count 0))
        (logical-transaction-map-send-changes
         transaction
         (lambda (change)
           (incf count)
           (unless (and (= count 1)
                        (member (logical-change-kind change) '(:ddl :sequence-state)))
             (error "catalog logical transaction must contain one standalone event"))
           (send-logical-xlog-data
            stream (logical-transaction-commit-lsn transaction) wal-end
            (pgoutput-build-message change transaction))))
        (unless (= count 1)
          (error "catalog logical transaction must contain one standalone event")))
      (progn
        (send-logical-xlog-data stream (logical-transaction-commit-lsn transaction) wal-end
                                (pgoutput-build-begin transaction))
        (logical-transaction-map-send-changes
         transaction
         (lambda (change)
           (if (member (logical-change-kind change) '(:truncate :transaction-ddl))
               (send-logical-xlog-data
                stream (logical-transaction-commit-lsn transaction) wal-end
                (pgoutput-build-message change transaction))
               (progn
                 (send-logical-xlog-data
                  stream (logical-transaction-commit-lsn transaction) wal-end
                  (pgoutput-build-relation change))
                 (send-logical-row-xlog-data
                  stream (logical-transaction-commit-lsn transaction) wal-end change)))))
        (send-logical-xlog-data stream (logical-transaction-commit-lsn transaction) wal-end
                                (pgoutput-build-commit transaction)))))

(defun replication-status-position (status)
  (let ((write-lsn (getf status :write))
        (flush-lsn (getf status :flush))
        (apply-lsn (getf status :apply)))
    (unless (and (= write-lsn flush-lsn) (= flush-lsn apply-lsn))
      (ereport "22023"
               "subscriber write, flush, and apply LSNs must match in this worker"))
    flush-lsn))

(defun finalize-initial-replication-copy (slot-name slot-object requested-lsn status)
  (let ((position (replication-status-position status))
        (finalized nil))
    (unless (= position requested-lsn)
      (ereport "22023"
               "initial copy-complete status must equal the consistent LSN"))
    ;; Keep the exported snapshot registered on validation and pre-finalization
    ;; failures. Once the slot terminal is durable, every exit path can retire it.
    (unwind-protect
         (progn
           (logical-test-failpoint
            :before-copy-slot-finalization slot-name position)
           (sb-sys:without-interrupts
             (wal-finalize-replication-slot-copy
              slot-name position *wal-logical-slot-owner*)
             (setf finalized t))
           ;; This process-crash point is now inside the release scope.
           (logical-test-failpoint
            :after-copy-slot-finalization-before-snapshot-release
            slot-name position))
      (when finalized
        ;; The imported source transaction has ended by the time the subscriber
        ;; sends this status, so snapmgr's exported registration can be retired.
        (release-exported-logical-snapshot-for-slot slot-name slot-object)))
    (when finalized
      (logical-test-failpoint
       :after-snapshot-schema-lease-release slot-name position)
      (setf *wal-logical-slot-read-progress* position))
    position))

(defun validate-stream-status (slot-name sent-lsn status)
  (let ((position (replication-status-position status)))
    (sb-thread:with-mutex (*wal-lock*)
      (let ((slot (wal-find-usable-replication-slot-under-lock slot-name)))
        (unless slot (ereport "42704" "replication slot ~s does not exist" slot-name))
        (unless (<= (wal-replication-slot-confirmed-flush-lsn slot) position sent-lsn)
          (ereport "22023" "standby status is outside sent logical replication progress"))))
    (logical-test-failpoint :before-slot-acknowledgment slot-name position)
    (wal-logical-slot-acknowledge slot-name position)
    ;; LogicalConfirmReceivedLocation() makes the persisted consumer horizon
    ;; visible only after the slot file is durable.
    (logical-test-failpoint :after-slot-acknowledgment slot-name position)
    (wal-sender-note-reply *wal-sender* (getf status :write) (getf status :flush)
                           (getf status :apply) (getf status :reply-time 0))
    position))

(defun end-logical-copy-mode (stream)
  (write-message stream #\c (make-payload))
  (send-command-complete stream "START_REPLICATION")
  (send-ready-for-query stream #\I))

(defun stream-logical-replication-loop (stream slot-name initial-lsn &optional state)
  "Read through the shutdown target and wait for confirmed standby feedback.
The caller releases the slot before sending shutdown completion."
  (let ((sent-lsn initial-lsn))
    (loop
      (wal-sender-shutdown-observe)
      (unless
          (call-with-logical-reader-spools
           (lambda ()
             (multiple-value-bind (transactions progress-lsn exhausted)
                 (with-live-operation
                   (wal-logical-slot-read-transactions
                    slot-name :upto-lsn (wal-sender-shutdown-target)
                    :max-transactions 1
                    :max-scan-bytes (logical-stream-scan-budget-bytes)))
               (let ((advanced (or transactions (> progress-lsn sent-lsn))))
                 (cond
                   (transactions
                    (let* ((transaction (first transactions))
                           (commit-lsn (logical-transaction-commit-lsn transaction)))
                      (send-logical-transaction stream transaction progress-lsn)
                      (setf sent-lsn commit-lsn)
                      (wal-sender-note-sent *wal-sender* commit-lsn)))
                   ((> progress-lsn sent-lsn)
                    (send-logical-progress stream progress-lsn)
                    (setf sent-lsn progress-lsn)
                    (wal-sender-note-sent *wal-sender* progress-lsn))
                   (t
                    (when exhausted (wal-sender-set-state *wal-sender* "streaming"))
                    (send-logical-keepalive stream sent-lsn)))
                 (let ((status (logical-stream-read-status stream state)))
                   (when status
                     (let ((position (with-live-operation
                                       (validate-stream-status slot-name sent-lsn status))))
                       (when advanced (setf sent-lsn position)))
                     (when (logical-stream-acknowledge-shutdown state progress-lsn)
                       (return-from stream-logical-replication-loop :shutdown))
                     (unless advanced (sleep 0.05))
                     t))))))
        (return :disconnect)))))

(defun logical-command-option-boolean (command name)
  (let ((option (and command
                     (assoc name (logical-replication-command-options command) :test #'equal))))
    (and option (replication-option-boolean name (cdr option)))))

(defun start-logical-replication (stream slot-name requested-lsn &optional command)
  (when (and command
             (sb-thread:with-mutex (*wal-lock*)
               (let ((slot (wal-find-usable-replication-slot-under-lock slot-name)))
                 (and slot (equal (wal-replication-slot-plugin slot) "pgoutput")))))
    (when (assoc "transactional_ddl" (logical-replication-command-options command) :test #'equal)
      (ereport "42601" "transactional_ddl is a private replication option"))
    (return-from start-logical-replication
      (start-standard-logical-replication stream command)))
  (when (and command
             (assoc "publication_names" (logical-replication-command-options command)
                    :test #'equal))
    (ereport "0A000" "publication options require a pgoutput slot"))
  (call-with-wal-sender-stream
   (lambda ()
     (let ((copy-mode-p nil) (reason nil) (io-state nil))
       (handler-case-nonfatal
        (progn
          (wal-logical-slot-validate-start-position slot-name requested-lsn :validate-wal nil)
          (call-with-logical-replication-slot
           slot-name
           (lambda (slot)
             (let* ((plugin (wal-replication-slot-plugin slot))
                    (transactional (wal-transactional-ddl-slot-plugin-p plugin))
                    (requested (logical-command-option-boolean command "transactional_ddl"))
                    (binary (logical-command-option-boolean command "binary_bytea")))
               (unless (wal-native-slot-plugin-p plugin)
                 (ereport "0A000" "standard pgoutput streaming is not implemented"))
               (unless (eql requested transactional)
                 (if transactional
                     (ereport "0A000" "replication slot requires transactional DDL support")
                     (ereport "0A000" "replication slot does not support transactional DDL")))
               (when (and (eq (wal-slot-profile slot) :binary-bytea) (not binary))
                 (ereport "0A000" "replication slot requires binary bytea transport"))
               (let ((initial-copy-p
                       (null (wal-replication-slot-confirmed-flush-lsn slot))))
                 (wal-logical-slot-validate-start-position
                  slot-name requested-lsn)
                 (wal-sender-note-sent *wal-sender* (wal-replication-slot-restart-lsn slot))
                 (send-copy-both-response stream)
                 (setf copy-mode-p t)
                 (let ((first-status (replication-standby-status stream)))
                   (unless first-status
                     (return-from start-logical-replication nil))
                   (if initial-copy-p
                       (finalize-initial-replication-copy
                        slot-name slot requested-lsn first-status)
                       (let ((position (replication-status-position first-status)))
                         (unless (= position requested-lsn)
                           (ereport "22023"
                                    "first resumed standby status must equal the requested LSN"))
                         (wal-logical-slot-accept-resume-position
                          slot-name requested-lsn)))
                   (wal-sender-note-reply *wal-sender* (getf first-status :write)
                                          (getf first-status :flush) (getf first-status :apply)
                                          (getf first-status :reply-time 0)))
                 (let ((*pgoutput-binary-bytea* binary)
                       (*pgoutput-transactional-ddl-p* transactional))
                   (call-with-logical-stream-io
                    stream slot
                    (lambda (state)
                      (setf io-state state)
                      (wal-sender-stream-logical-ready slot)
                      (setf reason (stream-logical-replication-loop
                                    stream slot-name requested-lsn state))))))))
           :allow-initial-copy t)
          (case reason
            (:shutdown (standard-finish-shutdown io-state))
            (:disconnect (ignore-errors (close stream :abort t)))
            (otherwise (when copy-mode-p (end-logical-copy-mode stream)))))
        (condition
         (if (typep condition 'logical-stream-disconnect)
             (ignore-errors (close stream :abort t))
             (if copy-mode-p
                 (progn
                   (send-error-response stream condition)
                   (end-logical-copy-mode stream))
                 (progn
                   (send-error-response stream condition)
                   (send-ready-for-query stream #\I))))))))))

(defun logical-scan-budget-limit (override failpoint action)
  "Return the scan budget, permitting a narrow value only for crash tests."
  (if (null override)
      +max-logical-read-scan-bytes+
      (progn
        (unless (and (string-equal (or failpoint "")
                                   "after-scan-progress-before-feedback")
                     (string-equal (or action "") "crash"))
          (error "test scan budget requires the safe-progress crash failpoint"))
        (let ((limit (ignore-errors
                      (parse-integer override :junk-allowed nil))))
          (unless (and limit (<= 1 limit +max-logical-read-scan-bytes+))
            (error "PG_LISP_TEST_LOGICAL_SCAN_BYTES must be between 1 and ~d"
                   +max-logical-read-scan-bytes+))
          limit))))

(defun logical-stream-scan-budget-bytes ()
  (logical-scan-budget-limit
   (sb-ext:posix-getenv "PG_LISP_TEST_LOGICAL_SCAN_BYTES")
   (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT")
   (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT_ACTION")))

(defun create-replication-slot-command (stream command)
  (let* ((name (logical-replication-command-slot-name command))
         (plugin (logical-replication-command-plugin command))
         (snapshot (logical-replication-command-snapshot-action command))
         (*wal-new-slot-profile*
           (if (assoc "binary_bytea" (logical-replication-command-options command) :test #'equal)
               :binary-bytea :text))
         (replace-pending-p
           (not (null (assoc "replace_pending" (logical-replication-command-options command)
                             :test #'equal)))))
    ;; Drain before the lifecycle mutex: an older writer may need it to finish.
    (call-with-logical-capture-armed
     (lambda ()
       ;; Serialize DROP until the success row is sent.
       (sb-thread:with-mutex (*logical-slot-lifecycle-lock*)
         (when replace-pending-p
           (handler-case
               (wal-drop-replication-slot name nil
                                          (database-oid (current-database)))
             (pg-error (condition)
               (unless (string= "42704" (pg-error-sqlstate condition))
                 (error condition)))))
         (multiple-value-bind (boundary token)
             (if (wal-native-slot-plugin-p plugin)
                 (create-exported-logical-snapshot-slot name plugin)
                 (create-standard-logical-slot name snapshot))
           (send-create-replication-slot-result stream name boundary token plugin))))
     :activation (make-wal-logical-info-activation
                  :slot-name name :replace-pending-p replace-pending-p))))

(defun drop-replication-slot-command (stream command)
  (let ((name (logical-replication-command-slot-name command))
        (wait-p (assoc "wait" (logical-replication-command-options command)
                       :test #'equal)))
    (loop
      (check-for-interrupts)
      (when (handler-case
                (with-live-operation
                  ;; Never retain the lifecycle lock or reload admission while
                  ;; WAIT sleeps for an active sender to release its slot.
                  (sb-thread:with-mutex (*logical-slot-lifecycle-lock*)
                    (wal-drop-replication-slot name)
                    (release-exported-logical-snapshot-for-slot name))
                  t)
              (pg-error (condition)
                (unless (and wait-p (equal "55006" (pg-error-sqlstate condition)))
                  (error condition))
                nil))
        (return))
      (sleep 0.01))
    (with-live-operation
      (send-command-complete stream "DROP_REPLICATION_SLOT")
      (send-ready-for-query stream (transaction-status-char)))))

(defun require-physical-replication-command-privilege (backend command-type)
  (when (eq (backend-replication-mode backend) :physical)
    (let* ((user (backend-startup-user backend))
           (role (authentication-committed-role user)))
      (unless (or (if role (pg-role-replication-p role) (string= user "postgres"))
                  (and (role-can-rewind-native-p role)
                       (member command-type
                               '(:identify :timeline-history :show :physical-identify-rewind-origin
                                 :physical-lease-capture-rewind :physical-lease-replay-rewind
                                 :physical-lease-prove-rewind :physical-lease-status
                                 :physical-lease-prepare-follow :physical-lease-cancel-follow
                                 :physical-lease-handoff :physical-lease-abort
                                 :physical-lease-cleanup-selected))))
        (ereport "42501" "command is outside the native rewind replication scope")))))

(defun validate-replication-command-context (command)
  "Enforce transaction and recovery restrictions before touching replication state."
  (when (eq (backend-state *backend*) :aborted)
    (ereport "25P02"
             "current transaction is aborted, commands ignored until end of transaction block"))
  (require-physical-replication-command-privilege *backend* (logical-replication-command-type command))
  (check-recovery-available)
  (when (and (eq (backend-replication-mode *backend*) :physical)
             (member (logical-replication-command-type command) '(:create :start)))
    (ereport "55000" "logical decoding requires a database connection"))
  ;; Cleanup is admitted during recovery and still checks its exact owner.
  ;; Other guarded commands retain their recovery write guard.
  (unless (member (logical-replication-command-type command) '(:identify :timeline-history :show :physical-release :physical-bootstrap-release
                                                               :physical-lease-status :physical-lease-abort :physical-lease-cancel-follow
                                                               :physical-lease-cleanup-selected))
    (prevent-recovery-write "logical replication state change"))
  (when (and (eq (logical-replication-command-type command) :create)
             (eq (logical-replication-command-snapshot-action command) :export)
             (backend-explicit *backend*))
    (ereport "25001" "EXPORT_SNAPSHOT cannot run inside a transaction block"))
  (when (and (member (logical-replication-command-type command) '(:start :physical-start :physical-backup :physical-prepare :physical-prove :physical-release :physical-bootstrap-release :timeline-history
                                                                  :physical-lease-capture :physical-lease-status :physical-lease-abort :physical-lease-handoff
                                                                  :physical-lease-cleanup-selected
                                                                  :physical-lease-prepare-follow :physical-lease-cancel-follow
                                                                  :physical-lease-prove-rewind :physical-lease-capture-rewind :physical-lease-replay-rewind
                                                                  :physical-identify-rewind-origin))
             (backend-explicit *backend*))
    (ereport "25001" "~a cannot run inside a transaction block"
             (case (logical-replication-command-type command)
               (:timeline-history "TIMELINE_HISTORY")
               (:physical-backup "BASE_BACKUP_NATIVE")
               (:physical-lease-capture "CAPTURE_BACKUP_NATIVE")
               (:physical-lease-capture-rewind "CAPTURE_REWIND_NATIVE")
               (:physical-lease-replay-rewind "REPLAY_REWIND_NATIVE")
               (:physical-lease-status "BACKUP_LEASE_STATUS")
               (:physical-lease-abort "BACKUP_LEASE_ABORT")
               (:physical-lease-handoff "BACKUP_LEASE_HANDOFF")
               (:physical-lease-cleanup-selected "BACKUP_LEASE_CLEANUP_SELECTED")
               (:physical-lease-prepare-follow "BACKUP_LEASE_PREPARE_FOLLOW")
               (:physical-lease-cancel-follow "BACKUP_LEASE_CANCEL_FOLLOW")
               (:physical-lease-prove-rewind "BACKUP_LEASE_PROVE_REWIND")
               (:physical-prepare "PREPARE_FOLLOW")
               (:physical-prove "PROVE_RETAINED")
               (:physical-identify-rewind-origin "IDENTIFY_REWIND_ORIGIN")
               (:physical-release "RELEASE_FOLLOW")
               (:physical-bootstrap-release "RELEASE_BOOTSTRAP")
               (otherwise "START_REPLICATION")))))

(declaim (ftype function identify-native-rewind-origin))

(defun handle-replication-query-frame (stream type-byte length-bytes payload)
  (with-backend-query-execution (:backend *backend* :cleanup :query-state)
    (handler-case
        (let* ((query
                 (with-live-operation
                   (query-string (decode-frontend-message type-byte length-bytes payload)
                                 :compact-ascii-p nil)))
               (command (with-live-operation
                          (progn
                            (when (and (eq (backend-replication-mode *backend*) :physical)
                                       (not (replication-query-payload-p payload)))
                              (ereport "0A000" "cannot execute SQL in a physical replication connection"))
                            (parse-replication-command query)))))
          (with-live-operation (validate-replication-command-context command))
          (case (logical-replication-command-type command)
            (:identify
             (with-live-operation (identify-replication-system stream)))
            (:show
             (with-live-operation
               (let ((name (cdr (assoc "name" (logical-replication-command-options command) :test #'string=))))
                 (when (and (not (string= (backend-startup-user *backend*) "postgres"))
                            (not (member name '("wal_segment_size" "data_directory_mode") :test #'string-equal)))
                   (ereport "42501" "setting is outside the replication SQL scope"))
                 (exec-show stream (list :name name)))
               (send-ready-for-query stream (transaction-status-char))))
            (:timeline-history
             (with-live-operation
               (send-timeline-history stream
                                      (cdr (assoc "timeline" (logical-replication-command-options command)
                                                  :test #'string=)))))
            (:create
             (with-live-operation
               (create-replication-slot-command stream command)))
            (:drop (drop-replication-slot-command stream command))
            (:physical-start (start-native-physical-replication stream command))
            (:physical-backup (start-native-physical-backup stream command))
            ((:physical-lease-capture :physical-lease-capture-rewind)
             (start-native-backup-lease-capture stream command))
            (:physical-lease-replay-rewind (start-native-rewind-replay stream command))
            ((:physical-lease-status :physical-lease-abort :physical-lease-handoff
                                     :physical-lease-cleanup-selected
              :physical-lease-prepare-follow :physical-lease-cancel-follow :physical-lease-prove-rewind)
             (execute-native-backup-lease-command stream command))
            (:physical-prepare (prepare-native-physical-follow stream command))
            (:physical-prove (prove-native-physical-retained stream command))
            (:physical-identify-rewind-origin (identify-native-rewind-origin stream))
            (:physical-release (release-native-physical-follow stream command))
            (:physical-bootstrap-release (release-native-physical-bootstrap stream command))
            (:start
             (start-logical-replication
              stream (logical-replication-command-slot-name command)
              (logical-replication-command-requested-lsn command) command))))
      (pg-error (condition)
        (if (fatal-error-p condition)
            (error condition)
            (with-live-operation-captured-backend-cleanup
              (note-query-error)
              (send-error-response stream condition)
              (send-ready-for-query stream (transaction-status-char))))))))
