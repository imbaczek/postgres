(in-package #:pg)

(defun physical-libpq-print-private-object (object stream depth)
  (declare (ignore depth))
  (print-unreadable-object (object stream :type t :identity t)))

;; The helper owns libpq in an isolated child used by saved receiver profiles.
;; Lisp remains responsible for WAL validation,
;; durability, and deciding when feedback and frontend CopyDone may be sent.
;; The largest COPY payload admits stock 128 KiB WAL data plus its 25-byte
;; header (and the smaller 65561-byte native payload).
(defconstant +physical-libpq-copy-maximum+ (+ (* 128 1024) 25))

(defun physical-libpq-header (session request kind size)
  (check-type session (unsigned-byte 64))
  (check-type request (unsigned-byte 64))
  (check-type size (unsigned-byte 32))
  (let ((payload (make-payload)))
    (loop for byte across #(80 71 76 81) do (vector-push-extend byte payload))
    (pg-client-push-u64 payload session)
    (pg-client-push-u64 payload request)
    (vector-push-extend (char-code kind) payload)
    (payload-push-u32 payload size)
    payload))

(defun physical-libpq-check-header (header session request kinds maximum)
  (unless (and (= 25 (length header))
               (equalp (subseq header 0 4) #(80 71 76 81))
               (= session (pg-client-u64 header 4))
               (= request (pg-client-u64 header 12))
               (member (code-char (aref header 20)) kinds)
               (<= (bytes-to-u32 header 21)
                   (min maximum +physical-client-proof-frame-maximum+)))
    (pg-client-native-reject "invalid libpq helper response header"))
  (values (code-char (aref header 20)) (bytes-to-u32 header 21)))

(defstruct (physical-libpq-profile
            (:constructor %make-physical-libpq-profile (conninfo fallback mode))
            (:conc-name %physical-libpq-profile-)
            (:print-function physical-libpq-print-private-object))
  "Copied connection settings; printing the profile does not expose secrets.
CONNINFO is copied as a string or as raw octets. FALLBACK supplies libpq's
fallback application name. Libpq resolves service and environment settings on
each connection attempt. MODE is immutable: :DATABASE is the default, and
:PHYSICAL requests physical replication. The helper does not support effective
multihost connections."
  (conninfo "" :type (or string (vector (unsigned-byte 8))) :read-only t)
  (fallback "" :type string :read-only t)
  (mode :database :type (member :database :physical) :read-only t))

(defun physical-libpq-default-fallback ()
  "Use cluster_name as the application name fallback, or walreceiver if empty."
  (let ((name (startup-setting-show-value "cluster_name")))
    (if (and name (plusp (length name))) name "walreceiver")))

(defun make-physical-libpq-profile (conninfo &key (fallback (physical-libpq-default-fallback)) (mode :database))
  "Copy settings and reject NULs or a helper open body over 1 MiB.
The bound includes both encoded values and their length fields. Errors are
opaque because the supplied settings may contain credentials."
  (unless (and (typep conninfo '(or string (vector (unsigned-byte 8)))) (stringp fallback)
               (member mode '(:database :physical)))
    (error "invalid libpq connection profile"))
  (let ((conninfo-size (length conninfo)) (fallback-size (length fallback)))
    (unless (<= (+ 8 conninfo-size fallback-size) 1048576)
      (error "invalid libpq connection profile"))
    (handler-case
        (let* ((saved-conninfo (subseq conninfo 0 conninfo-size))
               (saved-fallback (subseq fallback 0 fallback-size))
               (bytes (etypecase saved-conninfo
                        (string (string->bytes saved-conninfo))
                        ((vector (unsigned-byte 8)) saved-conninfo))))
          (unless (and (not (find 0 bytes))
                       (not (find (code-char 0) saved-fallback))
                       (<= (+ 8 (length bytes) (length (string->bytes saved-fallback))) 1048576))
            (error "invalid libpq connection profile"))
          (%make-physical-libpq-profile saved-conninfo saved-fallback mode))
      (error () (error "invalid libpq connection profile")))))

(defun physical-libpq-profile-conninfo (profile)
  "Return a copy in the original string or octet representation."
  (copy-seq (%physical-libpq-profile-conninfo profile)))

(defun physical-libpq-profile-conninfo-octets (profile)
  "Return copied raw octets, encoding a legacy string with STRING->BYTES."
  (let ((conninfo (%physical-libpq-profile-conninfo profile)))
    (etypecase conninfo
      (string (string->bytes conninfo))
      ((vector (unsigned-byte 8)) (copy-seq conninfo)))))

(defun physical-libpq-profile-fallback (profile)
  (copy-seq (%physical-libpq-profile-fallback profile)))

(defun physical-libpq-profile-mode (profile)
  (%physical-libpq-profile-mode profile))

(defstruct (physical-libpq-connection-info
            (:constructor %make-physical-libpq-connection-info)
            (:print-function physical-libpq-print-private-object))
  host hostaddr port database user parameters)

(defun physical-libpq-decode-connection-info (body)
  "Decode private connection metadata as bytes, preserving null and empty values."
  (let ((position 0))
    (labels ((take-bytes (size)
               (unless (<= 0 size (- (length body) position))
                 (pg-client-native-reject "truncated libpq connection metadata"))
               (prog1 (subseq body position (+ position size))
                 (incf position size)))
             (number () (bytes-to-u32 (take-bytes 4) 0))
             (octets (&optional nullable)
               (let ((size (number)))
                 (unless (and nullable (= size #xffffffff))
                   (let ((value (take-bytes size)))
                     (when (find 0 value)
                       (pg-client-native-reject "null character in libpq metadata"))
                     value))))
             (keyword-text ()
               (let ((bytes (octets)))
                 (unless (and (<= 1 (length bytes) 64)
                              (every (lambda (byte)
                                       (or (<= 97 byte 122) (<= 48 byte 57) (= byte 95)))
                                     bytes))
                   (pg-client-native-reject "invalid libpq option name"))
                 (map 'string #'code-char bytes))))
      (let* ((host (octets)) (hostaddr (octets)) (port (octets))
                             (database (octets)) (user (octets)) (count (number)))
        (unless (and (<= count 128) (<= 1 (length host) 4096)
                     (<= 1 (length port) 5) (every (lambda (byte) (<= 48 byte 57)) port))
          (pg-client-native-reject "invalid libpq selected endpoint"))
        (let ((port-number (parse-integer (map 'string #'code-char port)))
              (parameters (loop repeat count collect (list (keyword-text) (octets t)))))
          (unless (and (<= 1 port-number 65535) (= position (length body))
                       (= count (length (remove-duplicates parameters :key #'first :test #'equal))))
            (pg-client-native-reject "invalid or duplicate libpq connection metadata"))
          (%make-physical-libpq-connection-info
           :host host :hostaddr hostaddr :port port-number
           :database database :user user :parameters parameters))))))

(defun physical-libpq-public-connection-info (info)
  "Render safe status options, including the passfile path Patroni compares.
The receiver status function restricts these details to pg_read_all_stats."
  (with-output-to-string (out)
    (loop with firstp = t
          for (key value) in (physical-libpq-connection-info-parameters info)
          when (and value
                    (member key '("host" "hostaddr" "port" "dbname" "user" "application_name"
                                  "fallback_application_name"
                                  "sslmode" "sslnegotiation" "channel_binding" "gssencmode"
                                  "connect_timeout" "target_session_attrs" "load_balance_hosts" "passfile")
                            :test #'equal))
            do (unless firstp (write-char #\Space out))
               (setf firstp nil)
               (format out "~a='" key)
               (loop for byte across value
                     do (cond
                          ((member byte '(39 92))
                           (write-char #\\ out) (write-char (code-char byte) out))
                          ((<= 32 byte 126) (write-char (code-char byte) out))
                          (t (format out "\\x~(~2,'0x~)" byte))))
               (write-char #\' out))))

(defstruct (physical-libpq-frozen-profile
            (:constructor %make-physical-libpq-frozen-profile (parameters))
            (:conc-name %physical-libpq-frozen-profile-)
            (:print-function physical-libpq-print-private-object))
  "Private effective options and selected route for retiring the original pin."
  (parameters nil :read-only t))

(defun physical-libpq-push-octets (payload bytes)
  (unless (and (typep bytes '(vector (unsigned-byte 8))) (not (find 0 bytes)))
    (error "invalid frozen libpq option bytes"))
  (payload-push-u32 payload (length bytes))
  (loop for byte across bytes do (vector-push-extend byte payload))
  payload)

(defun physical-libpq-octets-datum (bytes)
  "Encode bytes as lowercase hex for private durable metadata, not encryption."
  (when bytes
    (list :bytes
          (let ((text (make-string (* 2 (length bytes))))
                (digits "0123456789abcdef"))
            (loop for byte across bytes for index from 0 by 2
                  do (setf (char text index) (char digits (ash byte -4))
                           (char text (1+ index)) (char digits (logand byte 15))))
            text))))

(defun physical-libpq-check-byte-datum (datum &optional (maximum 16384))
  "Check canonical hex and its byte bound; frozen options default to 16 KiB."
  (when datum
    (unless (and (consp datum) (eq (first datum) :bytes)
                 (consp (cdr datum)) (null (cddr datum)) (stringp (second datum))
                 (<= (length (second datum)) (* 2 maximum))
                 (evenp (length (second datum)))
                 (every (lambda (char) (find char "0123456789abcdef")) (second datum)))
      (error "invalid frozen libpq byte datum")))
  datum)

(defun physical-libpq-check-profile-datum (datum)
  "Validate the private profile and its 32 KiB durable representation budget."
  (let ((tail datum) (seen nil) (size 2))
    (loop repeat 128
          while (consp tail)
          for entry = (pop tail)
          do (unless (and (consp entry) (consp (cdr entry)) (null (cddr entry))
                          (stringp (first entry)) (<= 1 (length (first entry)) 64)
                          (every (lambda (char)
                                   (find char "abcdefghijklmnopqrstuvwxyz0123456789_"))
                                 (first entry))
                          (not (equal (first entry) "service"))
                          (not (member (first entry) seen :test #'equal)))
               (error "invalid frozen libpq profile datum"))
             (physical-libpq-check-byte-datum (second entry))
             (push (first entry) seen)
             (incf size (+ 24 (length (first entry))
                           (if (second entry) (length (second (second entry))) 0)))
             (when (> size 32768) (error "frozen libpq profile exceeds its durable bound")))
    (unless (null tail) (error "frozen libpq profile has an invalid option list")))
  datum)

(defun physical-libpq-datum-octets (datum &optional (maximum 16384))
  "Decode checked canonical hex without changing its bytes."
  (physical-libpq-check-byte-datum datum maximum)
  (when datum
    (let* ((text (second datum))
           (bytes (make-array (/ (length text) 2) :element-type '(unsigned-byte 8))))
      (loop for index from 0 below (length bytes)
            do (setf (aref bytes index)
                     (+ (ash (digit-char-p (char text (* 2 index)) 16) 4)
                        (digit-char-p (char text (1+ (* 2 index))) 16))))
      bytes)))

(defun physical-libpq-profile-conninfo-datum (profile)
  "Keep legacy strings and encode raw conninfo as private byte metadata."
  (let ((conninfo (%physical-libpq-profile-conninfo profile)))
    (if (stringp conninfo) (copy-seq conninfo) (physical-libpq-octets-datum conninfo))))

(defun physical-libpq-profile-from-conninfo-datum (datum fallback &key (mode :database))
  "Restore either legacy string or raw byte conninfo and validate the profile."
  (make-physical-libpq-profile
   (if (stringp datum) datum (physical-libpq-datum-octets datum 1048576))
   :fallback fallback :mode mode))

(defun physical-libpq-frozen-profile-datum (profile)
  "Return a bounded, EQUAL-stable private datum for durable cleanup.
Its canonical hexadecimal bytes are reversible, not encrypted; treat as secret."
  (physical-libpq-check-profile-datum
   (loop for (key value) in (%physical-libpq-frozen-profile-parameters profile)
         collect (list (copy-seq key) (physical-libpq-octets-datum value)))))

(defun physical-libpq-parameters-mode (parameters)
  "Derive mode from saved options and require the physical passfile database.
Missing replication is the legacy database mode."
  (let ((replication (second (assoc "replication" parameters :test #'equal))))
    (cond
      ((or (null replication) (equalp replication (string->bytes "database"))) :database)
      ((equalp replication (string->bytes "true"))
       (unless (equalp (second (assoc "dbname" parameters :test #'equal))
                       (string->bytes "replication"))
         (error "invalid physical libpq database"))
       :physical)
      (t (error "invalid libpq replication mode")))))

(defun physical-libpq-frozen-profile-mode (profile)
  (physical-libpq-parameters-mode (%physical-libpq-frozen-profile-parameters profile)))

(defun physical-libpq-check-connection-mode (info mode)
  "Check mode independently of the selected route, including physical dbname."
  (unless (and (eq mode (physical-libpq-parameters-mode
                         (physical-libpq-connection-info-parameters info)))
               (or (eq mode :database)
                   (equalp (physical-libpq-connection-info-database info)
                           (string->bytes "replication"))))
    (error "libpq connection mode changed"))
  info)

(defun physical-libpq-check-frozen-route (parameters)
  (let ((host (second (assoc "host" parameters :test #'equal)))
        (address (second (assoc "hostaddr" parameters :test #'equal)))
        (port (second (assoc "port" parameters :test #'equal)))
        (database (second (assoc "dbname" parameters :test #'equal)))
        (user (second (assoc "user" parameters :test #'equal))))
    (unless (and (typep host '(vector (unsigned-byte 8))) (<= 1 (length host) 4096)
                 (not (find 44 host))
                 (or (null address)
                     (and (typep address '(vector (unsigned-byte 8)))
                          (<= (length address) 255) (not (find 44 address))))
                 (if (member (aref host 0) '(47 64))
                     (not (and address (plusp (length address))))
                     (and address (plusp (length address))))
                 (typep port '(vector (unsigned-byte 8))) (<= 1 (length port) 5)
                 (every (lambda (byte) (<= 48 byte 57)) port)
                 (<= 1 (parse-integer (map 'string #'code-char port)) 65535)
                 (typep database '(vector (unsigned-byte 8))) (plusp (length database))
                 (typep user '(vector (unsigned-byte 8))) (plusp (length user)))
      (error "invalid frozen libpq selected route"))))

(defun physical-libpq-frozen-profile-body (profile)
  (let* ((parameters (%physical-libpq-frozen-profile-parameters profile))
         (body (make-payload)))
    (physical-libpq-check-frozen-route parameters)
    (physical-libpq-frozen-profile-mode profile)
    (unless (<= (length parameters) 128)
      (error "frozen libpq profile has too many options"))
    (payload-push-u32 body (length parameters))
    (dolist (parameter parameters)
      (physical-libpq-push-text body (first parameter))
      (if (second parameter)
          (physical-libpq-push-octets body (second parameter))
          (payload-push-u32 body #xffffffff)))
    (unless (<= (length body) 32768)
      (error "frozen libpq profile exceeds its durable bound"))
    body))

(defun physical-libpq-copy-profile-datum (datum)
  (let ((tail datum) (result nil))
    (loop repeat 128
          while (consp tail)
          for entry = (pop tail)
          do (unless (and (consp entry) (consp (cdr entry)) (null (cddr entry))
                          (stringp (first entry)) (<= (length (first entry)) 64))
               (error "invalid frozen libpq profile datum"))
             (let ((value (second entry)))
               (when value
                 (unless (and (consp value) (eq (first value) :bytes)
                              (consp (cdr value)) (null (cddr value))
                              (stringp (second value)) (<= (length (second value)) 32768))
                   (error "invalid frozen libpq byte datum")))
               (push (list (copy-seq (first entry))
                           (when value (list :bytes (copy-seq (second value))))) result)))
    (unless (null tail) (error "frozen libpq profile has an invalid option list"))
    (nreverse result)))

(defun physical-libpq-frozen-profile-from-datum (datum)
  (let ((saved (physical-libpq-copy-profile-datum datum)))
    (physical-libpq-check-profile-datum saved)
    (let ((profile
            (%make-physical-libpq-frozen-profile
             (loop for (key value) in saved
                   collect (list key (physical-libpq-datum-octets value))))))
      (physical-libpq-frozen-profile-body profile)
      profile)))

(defun make-physical-libpq-frozen-profile (info)
  (let ((parameters
          (loop for (key value) in (physical-libpq-connection-info-parameters info)
                unless (equal key "service")
                  collect (list (copy-seq key) (when value (copy-seq value))))))
    (flet ((replace-option (key value)
             (let ((entry (assoc key parameters :test #'equal)))
               (if entry (setf (second entry) (copy-seq value))
                   (push (list key (copy-seq value)) parameters)))))
      (replace-option "host" (physical-libpq-connection-info-host info))
      (replace-option "hostaddr" (physical-libpq-connection-info-hostaddr info))
      (replace-option "port" (string->bytes (format nil "~d" (physical-libpq-connection-info-port info))))
      (replace-option "dbname" (physical-libpq-connection-info-database info))
      (replace-option "user" (physical-libpq-connection-info-user info))
      (replace-option "target_session_attrs" (string->bytes "any"))
      (replace-option "load_balance_hosts" (string->bytes "disable")))
    (let ((profile (%make-physical-libpq-frozen-profile parameters)))
      (physical-libpq-frozen-profile-body profile)
      (physical-libpq-frozen-profile-datum profile)
      profile)))

(defstruct physical-libpq-result
  "A bounded helper result, including metadata to check against the expected schema."
  kind status tag columns rows)

(defun physical-libpq-decode-result (kind body)
  (unless (member kind '(#\T #\C))
    (pg-client-native-reject "unexpected libpq result kind"))
  (let ((position 0))
    (labels ((take-bytes (count)
               (unless (<= 0 count (- (length body) position))
                 (pg-client-native-reject "truncated libpq result"))
               (prog1 (subseq body position (+ position count))
                 (incf position count)))
             (number () (bytes-to-u32 (take-bytes 4) 0))
             (text ()
               (handler-case (bytes->string (take-bytes (number)))
                 (error () (pg-client-native-reject "invalid libpq result text")))))
      (let* ((status (aref (take-bytes 1) 0))
             (tag (text))
             (fields (number))
             (count (number)))
        (unless (and (<= fields 64) (<= count 1))
          (pg-client-native-reject "libpq result exceeds row or column bound"))
        (let* ((columns (loop repeat fields
                              collect (cons (text) (loop repeat 6 collect (number)))))
               (rows (loop repeat count
                           collect (coerce
                                    (loop repeat fields
                                          for size = (number)
                                          collect (if (= size #xffffffff) +null+
                                                      (handler-case
                                                          (bytes->string (take-bytes size))
                                                        (error ()
                                                          (pg-client-native-reject
                                                           "invalid libpq row text")))))
                                    'vector))))
          (unless (= position (length body))
            (pg-client-native-reject "libpq result has trailing bytes"))
          (make-physical-libpq-result :kind kind :status status :tag tag
                                      :columns columns :rows rows))))))

(defun physical-libpq-check-result (result schema tag &key command-only)
  "Check result shape and metadata, then apply the shared schema null rules."
  (unless (and (zerop (physical-libpq-result-status result))
               (equal tag (physical-libpq-result-tag result))
               (char= (physical-libpq-result-kind result) (if command-only #\C #\T))
               (= (length schema) (length (physical-libpq-result-columns result)))
               (= (length (physical-libpq-result-rows result)) (if command-only 0 1)))
    (pg-client-native-reject "unexpected libpq result shape or completion"))
  (loop for expected in schema
        for actual in (physical-libpq-result-columns result)
        unless (equal actual
                      (list (first expected) 0 0 (second expected)
                            (if (= (second expected) +int8oid+) 8 #xffffffff)
                            #xffffffff 0))
          do (pg-client-native-reject "unexpected libpq column metadata"))
  (physical-client-check-row (first (physical-libpq-result-rows result)) schema))

(defstruct (physical-libpq-channel (:constructor %make-physical-libpq-channel))
  "One child and its request stream. The owning transport API performs I/O and
close; a controller may stop it using PIDFD. Session and request identities bind each
reply to its exchange. A stopped channel cannot be reused; failed exchanges close it."
  process
  pidfd
  owner
  info
  (session 0 :type (unsigned-byte 64))
  (request 0 :type (unsigned-byte 64))
  (stopped nil)
  (closed nil)
  (lock (sb-thread:make-mutex :name "libpq channel")))

(defun physical-libpq-read-exactly (stream size &optional channel)
  "Read a complete helper frame part. Explicit stop is distinct from an
unsolicited EOF, which is a protocol violation."
  (let ((bytes (make-array size :element-type '(unsigned-byte 8))))
    (loop with position = 0
          while (< position size)
          for next = (read-sequence bytes stream :start position)
          do (when (= next position)
               (if (and channel (physical-libpq-channel-stopped channel))
                   (error 'physical-client-stopped)
                   (pg-client-native-reject "libpq helper closed its response pipe")))
             (setf position next))
    bytes))

(defun physical-libpq-read-reply (channel request kinds maximum)
  (let* ((stream (sb-ext:process-output (physical-libpq-channel-process channel)))
         (header (physical-libpq-read-exactly stream 25 channel)))
    (multiple-value-bind (kind size)
        (physical-libpq-check-header header (physical-libpq-channel-session channel)
                                     request (cons #\! kinds) (max maximum 512))
      (unless (<= size (if (char= kind #\!) 512 maximum))
        (pg-client-native-reject "libpq helper response exceeds its command bound"))
      (let ((body (physical-libpq-read-exactly stream size channel)))
        (when (physical-libpq-channel-stopped channel)
          (error 'physical-client-stopped))
        (when (char= kind #\!)
          (unless (and (>= size 9) (= (- size 9) (bytes-to-u32 body 5))
                       (every (lambda (byte) (or (<= 48 byte 57) (<= 65 byte 90)))
                              (subseq body 0 5))
                       (every (lambda (byte) (<= 32 byte 126)) (subseq body 9)))
            (pg-client-native-reject "invalid libpq helper error"))
          (error 'pg-client-error :sqlstate (bytes->string (subseq body 0 5))
                                  :message (bytes->string (subseq body 9))))
        (values kind body)))))

(defun physical-libpq-write-request (channel kind body)
  (unless (<= (length body) 1048576)
    (error "libpq helper request exceeds its bound"))
  (when (physical-libpq-channel-stopped channel)
    (error 'physical-client-stopped))
  (when (= (physical-libpq-channel-request channel) #xffffffffffffffff)
    (error "libpq helper request identity exhausted"))
  (let* ((request (incf (physical-libpq-channel-request channel)))
         (stream (sb-ext:process-input (physical-libpq-channel-process channel))))
    (write-sequence (physical-libpq-header (physical-libpq-channel-session channel)
                                           request kind (length body)) stream)
    (write-sequence body stream)
    (finish-output stream)
    request))

(sb-alien:define-alien-routine ("pidfd_open" physical-libpq-pidfd-open) sb-alien:int
  (pid sb-alien:int) (flags sb-alien:unsigned-int))

(sb-alien:define-alien-routine ("pidfd_send_signal" physical-libpq-pidfd-signal) sb-alien:int
  (fd sb-alien:int) (signal sb-alien:int) (info sb-alien:system-area-pointer)
  (flags sb-alien:unsigned-int))

(defvar *physical-libpq-channels* (make-hash-table :test #'eq))

(defvar *physical-libpq-channels-lock*
  (sb-thread:make-mutex :name "libpq helper capacity"))

(defconstant +physical-libpq-channel-limit+ 3
  "One receiver, one transition and one asynchronous retirement may overlap.")

(defun physical-libpq-reserve-channel ()
  "Reserve capacity for a receiver, transition, or cleanup child.
Stopping a child does not free its slot; close releases it only after reaping."
  (sb-thread:with-mutex (*physical-libpq-channels-lock*)
    (when (>= (hash-table-count *physical-libpq-channels*) +physical-libpq-channel-limit+)
      (error "libpq helper capacity exhausted"))
    (let ((channel (%make-physical-libpq-channel :owner sb-thread:*current-thread*)))
      (setf (gethash channel *physical-libpq-channels*) t)
      channel)))

(defun physical-libpq-require-owner (channel)
  (unless (eq (physical-libpq-channel-owner channel) sb-thread:*current-thread*)
    (error "libpq helper operation requires its owning thread")))

(defun physical-libpq-stop (channel)
  "Mark CHANNEL stopped and signal its child through the stable process handle."
  (sb-thread:with-mutex ((physical-libpq-channel-lock channel))
    (setf (physical-libpq-channel-stopped channel) t)
    (when (physical-libpq-channel-pidfd channel)
      (unless (zerop (physical-libpq-pidfd-signal
                      (physical-libpq-channel-pidfd channel) 9 (sb-sys:int-sap 0) 0))
        (unless (= sb-posix:esrch (sb-alien:get-errno))
          (error "could not signal owned libpq helper")))))
  (values))

(defun physical-libpq-close (channel)
  "Stop and reap CHANNEL from its owner. Repeated close is harmless.
Cleanup runs without interrupts. The capacity slot is retained if child death
cannot be established, so another child cannot silently exceed the limit."
  (physical-libpq-require-owner channel)
  (sb-sys:without-interrupts
    (unless (physical-libpq-channel-closed channel)
      (physical-libpq-stop channel)
      (let ((process (physical-libpq-channel-process channel)))
        (when process
          (loop repeat 200
                until (member (sb-ext:process-status process) '(:exited :signaled))
                do (sleep 0.01))
          (unless (member (sb-ext:process-status process) '(:exited :signaled))
            (error "owned libpq helper has not exited"))
          (sb-ext:process-wait process)
          (sb-ext:process-close process))
        (sb-thread:with-mutex ((physical-libpq-channel-lock channel))
          (when (physical-libpq-channel-pidfd channel)
            (sb-posix:close (physical-libpq-channel-pidfd channel))
            (setf (physical-libpq-channel-pidfd channel) nil)))
        (sb-thread:with-mutex (*physical-libpq-channels-lock*)
          (remhash channel *physical-libpq-channels*))
        (setf (physical-libpq-channel-closed channel) t))))
  (values))

(defun physical-libpq-check-copy-out-format (bytes)
  "Require the binary, zero-column COPY OUT format used by backup streams."
  (unless (and (= 5 (length bytes)) (= 1 (aref bytes 0))
               (zerop (bytes-to-u32 bytes 1)))
    (pg-client-native-reject "native backup requires binary COPY OUT with no columns"))
  :copy-out)

(defun physical-libpq-check-success (kind body)
  (unless (case kind
            (#\H (= 16 (length body)))
            (#\O (<= 24 (length body) 1048576))
            ((#\A #\F #\I) (zerop (length body)))
            (#\B (equalp body #(0 0 0 0 0)))
            (#\U (physical-libpq-check-copy-out-format body))
            (#\D (<= 1 (length body) +physical-libpq-copy-maximum+))
            ((#\T #\C) t)
            (otherwise nil))
    (pg-client-native-reject "invalid libpq helper success payload")))

(defmacro with-physical-libpq-operation ((channel) &body body)
  (let ((owned (gensym "CHANNEL")) (complete (gensym "COMPLETE")))
    `(let ((,owned ,channel) (,complete nil))
       (physical-libpq-require-owner ,owned)
       (unwind-protect
            (multiple-value-prog1 (progn ,@body)
              (setf ,complete t))
         (unless ,complete (physical-libpq-close ,owned))))))

(defun physical-libpq-exchange (channel kind body kinds maximum &key (timeout 12))
  "Send one bounded request and validate its matching typed reply.
On failure or timeout, close the channel instead of reusing a partial exchange."
  (with-physical-libpq-operation (channel)
    (sb-ext:with-timeout timeout
      (let ((request (physical-libpq-write-request channel kind body)))
        (multiple-value-bind (reply bytes)
            (physical-libpq-read-reply channel request kinds maximum)
          (physical-libpq-check-success reply bytes)
          (values reply bytes))))))

(declaim (ftype function random-cancel-key))

(defun physical-libpq-process-arguments (pid)
  (with-open-file (stream (format nil "/proc/~d/cmdline" pid)
                          :element-type '(unsigned-byte 8))
    (let ((bytes (make-payload)))
      (loop for byte = (read-byte stream nil nil)
            while byte
            do (when (>= (length bytes) 16384)
                 (error "libpq helper argument inventory exceeds its bound"))
               (vector-push-extend byte bytes))
      (bytes->string bytes))))

(defun physical-libpq-acquire-owned-process-handle (process receive &key allow-terminal)
  (let ((failure nil))
    (sb-int:with-system-mutex (sb-impl::*active-processes-lock*)
      (if (and (member process sb-impl::*active-processes* :test #'eq)
               (not (sb-impl::process-closed-p process))
               (member (sb-impl::process-%status process) '(:running :stopped)))
          (let ((fd (physical-libpq-pidfd-open (sb-ext:process-pid process) 0)))
            (if (minusp fd)
                (progn
                  (sb-unix:unix-kill (sb-ext:process-pid process) 9)
                  (setf failure "could not open libpq helper process handle"))
                (funcall receive fd)))
          (unless (and allow-terminal
                       (member (sb-impl::process-%status process) '(:exited :signaled)))
            (setf failure "libpq helper exited before process handle acquisition"))))
    (when failure (error failure))))

(defun physical-libpq-acquire-process-handle (channel)
  "Acquire a pidfd while SBCL's process reaper lock protects the child identity."
  (physical-libpq-acquire-owned-process-handle
   (physical-libpq-channel-process channel)
   (lambda (fd) (setf (physical-libpq-channel-pidfd channel) fd))))

(defstruct physical-helper-resolution process pidfd (closed nil))

(defvar *physical-helper-resolutions* (make-hash-table :test #'eq))

(defvar *physical-helper-resolutions-lock* (sb-thread:make-mutex :name "libpq helper discovery"))

(defun physical-helper-resolution-reserve ()
  ;; Discovery has its own three-owner limit, separate from live channels.
  (sb-thread:with-mutex (*physical-helper-resolutions-lock*)
    (when (>= (hash-table-count *physical-helper-resolutions*) 3)
      (error "libpq helper discovery capacity exhausted"))
    (let ((owner (make-physical-helper-resolution)))
      (setf (gethash owner *physical-helper-resolutions*) t)
      owner)))

(defun physical-helper-resolution-signal (owner signal)
  (sb-thread:with-mutex (*physical-helper-resolutions-lock*)
    (let ((fd (physical-helper-resolution-pidfd owner)))
      (when fd
        (unless (zerop (physical-libpq-pidfd-signal fd signal (sb-sys:int-sap 0) 0))
          (unless (= sb-posix:esrch (sb-alien:get-errno))
            (error "could not signal owned helper resolver")))))))

(defun physical-helper-resolution-close (owner)
  ;; Stop and reap the owned resolver before releasing its handle and quota.
  ;; Escalate after bounded waits; repeated close is harmless.
  (sb-sys:without-interrupts
    (unless (physical-helper-resolution-closed owner)
      (let ((process (physical-helper-resolution-process owner)))
        (when process
          (unless (member (sb-ext:process-status process) '(:exited :signaled))
            (physical-helper-resolution-signal owner 15)
            (loop repeat 300
                  until (member (sb-ext:process-status process) '(:exited :signaled))
                  do (sleep 0.01)))
          (unless (member (sb-ext:process-status process) '(:exited :signaled))
            (physical-helper-resolution-signal owner 9)
            (loop repeat 200
                  until (member (sb-ext:process-status process) '(:exited :signaled))
                  do (sleep 0.01)))
          (unless (member (sb-ext:process-status process) '(:exited :signaled))
            (error "owned helper resolver has not exited"))
          (sb-ext:process-wait process)
          (sb-ext:process-close process))
        (sb-thread:with-mutex (*physical-helper-resolutions-lock*)
          (when (physical-helper-resolution-pidfd owner)
            (sb-posix:close (physical-helper-resolution-pidfd owner))
            (setf (physical-helper-resolution-pidfd owner) nil))))
      (setf (physical-helper-resolution-closed owner) t)
      (sb-thread:with-mutex (*physical-helper-resolutions-lock*)
        (remhash owner *physical-helper-resolutions*))))
  (values))

(defmethod physical-client-stop ((owner physical-helper-resolution))
  (sb-thread:with-mutex (*physical-helper-resolutions-lock*)
    (when (gethash owner *physical-helper-resolutions*)
      (setf (gethash owner *physical-helper-resolutions*) :stopped)))
  (physical-helper-resolution-signal owner 15)
  (values))

(defmethod physical-client-close ((owner physical-helper-resolution))
  (physical-helper-resolution-close owner))

(defun physical-helper-resolve (resolver &key on-spawn)
  ;; Publish the owner after acquiring its process handle, before waiting, so
  ;; cancellation can stop discovery.  The resolver bounds its worker group;
  ;; also bound the wait and returned path, and release the owner on every exit.
  (sb-sys:without-interrupts
    (let ((owner (physical-helper-resolution-reserve)))
      (unwind-protect
           (progn
             (setf (physical-helper-resolution-process owner)
                   (sb-ext:run-program resolver nil :search nil :wait nil
                                                    :output :stream :error t :external-format :utf-8))
             (physical-libpq-acquire-owned-process-handle
              (physical-helper-resolution-process owner)
              (lambda (fd) (setf (physical-helper-resolution-pidfd owner) fd))
              :allow-terminal t)
             (when on-spawn (funcall on-spawn owner))
             (sb-sys:with-local-interrupts
               (sb-ext:with-timeout 65
                 (let* ((process (physical-helper-resolution-process owner))
                        (stream (sb-ext:process-output process))
                        (output (make-array 0 :element-type 'character :adjustable t :fill-pointer 0)))
                   (loop for char = (read-char stream nil nil) while char
                         do (when (>= (length output) 16384)
                              (error "libpq helper resolver output exceeds its bound"))
                            (vector-push-extend char output))
                   (sb-ext:process-wait process)
                   (sb-thread:with-mutex (*physical-helper-resolutions-lock*)
                     (when (eq :stopped (gethash owner *physical-helper-resolutions*))
                       (error 'physical-client-stopped)))
                   (unless (and (eq :exited (sb-ext:process-status process))
                                (zerop (sb-ext:process-exit-code process)))
                     (error "libpq helper resolver failed"))
                   (let ((path (string-right-trim '(#\Newline #\Return) output)))
                     (unless (and (plusp (length path)) (char= #\/ (char path 0))
                                  (not (find #\Newline path)) (not (find #\Return path)))
                       (error "libpq helper resolver did not return one absolute path"))
                     (namestring (truename path)))))))
        (physical-helper-resolution-close owner)))))

(defun physical-libpq-helper-path (&key on-spawn)
  ;; An explicit helper takes precedence.  Otherwise the shared resolver finds
  ;; an installed helper or prepares the private cached build.
  (let ((path (uiop:getenv "PG_LIBPQ_HELPER")))
    (if (and path (plusp (length path)))
        (namestring (truename path))
        (physical-helper-resolve
         (namestring (merge-pathnames "bin/pg-libpq-helper-path"
                                      (asdf:system-source-directory "pg")))
         :on-spawn on-spawn))))

(defun physical-libpq-display-octets (bytes)
  (with-output-to-string (out)
    (loop for byte across bytes
          do (cond
               ((= byte 92) (write-string (format nil "~c~c" (code-char 92) (code-char 92)) out))
               ((<= 32 byte 126) (write-char (code-char byte) out))
               (t (format out "~c~c~(~2,'0x~)" (code-char 92) #\x byte))))))

(defun physical-libpq-frozen-display-endpoint (profile)
  (let* ((parameters (%physical-libpq-frozen-profile-parameters profile))
         (host (physical-libpq-display-octets (second (assoc "host" parameters :test #'equal))))
         (port (map 'string #'code-char (second (assoc "port" parameters :test #'equal)))))
    (values (subseq host 0 (min 255 (length host))) (parse-integer port))))

(defun physical-libpq-route-key (host address port database user)
  (list (physical-libpq-octets-datum host)
        (physical-libpq-octets-datum (or address (make-array 0 :element-type '(unsigned-byte 8))))
        port (physical-libpq-octets-datum database) (physical-libpq-octets-datum user)))

(defun physical-libpq-connection-route (info)
  (physical-libpq-route-key
   (physical-libpq-connection-info-host info) (physical-libpq-connection-info-hostaddr info)
   (physical-libpq-connection-info-port info) (physical-libpq-connection-info-database info)
   (physical-libpq-connection-info-user info)))

(defun physical-libpq-frozen-route (profile)
  (let ((parameters (%physical-libpq-frozen-profile-parameters profile)))
    (flet ((value (key) (second (assoc key parameters :test #'equal))))
      (physical-libpq-route-key (value "host") (value "hostaddr")
                                (parse-integer (map 'string #'code-char (value "port")))
                                (value "dbname") (value "user")))))

(defun physical-libpq-open-channel (helper &key on-spawn)
  "Reserve a bounded slot, spawn HELPER, and verify its identity and hello.
Ownership assumes RUN-PROGRAM returns normally. This project installs no process
status hooks; an unrelated hook that throws before RUN-PROGRAM returns is not
supported. A failed open attempts to close the reserved channel."
  (let* ((path (namestring (truename helper)))
         (parent (format nil "~d" (sb-posix:getpid)))
         (session (loop for value = (logior (ash (random-cancel-key) 32)
                                            (random-cancel-key))
                        when (plusp value) return value))
         (nonce (format nil "~16,'0x" session)))
    (sb-sys:without-interrupts
      (let ((channel (physical-libpq-reserve-channel))
            (complete nil))
        (setf (physical-libpq-channel-session channel) session)
        (unwind-protect
             (progn
               (setf (physical-libpq-channel-process channel)
                     (sb-ext:run-program path (list parent nonce)
                                         :wait nil :input :stream :output :stream :error :stream))
               (physical-libpq-acquire-process-handle channel)
               (sb-sys:with-local-interrupts
                 (sb-ext:with-timeout 5
                   (let ((pid (sb-ext:process-pid (physical-libpq-channel-process channel))))
                     (when on-spawn (funcall on-spawn channel))
                     (multiple-value-bind (kind body)
                         (physical-libpq-read-reply channel 0 '(#\H) 16)
                       (physical-libpq-check-success kind body)
                       (unless (equal (physical-libpq-process-arguments pid)
                                      (format nil "~a~c~a~c~a~c"
                                              path (code-char 0) parent (code-char 0)
                                              nonce (code-char 0)))
                         (error "libpq helper process identity differs"))
                       (unless (and (= pid (bytes-to-u32 body 0))
                                    (= (sb-posix:getpid) (bytes-to-u32 body 4))
                                    (>= (bytes-to-u32 body 8) 170000)
                                    (= (* 256 1024 1024) (bytes-to-u32 body 12)))
                         (pg-client-native-reject "libpq helper handshake differs"))))))
               (setf complete t)
               channel)
          (unless complete
            (physical-libpq-close channel)))))))

(defun physical-libpq-push-text (payload text)
  (when (find (code-char 0) text)
    (error "libpq request text contains a null character"))
  (let ((bytes (string->bytes text)))
    (payload-push-u32 payload (length bytes))
    (loop for byte across bytes do (vector-push-extend byte payload)))
  payload)

(defun physical-libpq-connect (helper profile &key on-spawn)
  "Open with W for physical mode or O for database mode, then check metadata."
  (let ((channel (physical-libpq-open-channel helper :on-spawn on-spawn)))
    (with-physical-libpq-operation (channel)
      (let ((body (make-payload)))
        (physical-libpq-push-octets body (physical-libpq-profile-conninfo-octets profile))
        (physical-libpq-push-text body (%physical-libpq-profile-fallback profile))
        (multiple-value-bind (kind bytes)
            (physical-libpq-exchange channel (if (eq :physical (physical-libpq-profile-mode profile)) #\W #\O) body '(#\O) 1048576)
          (declare (ignore kind))
          (setf (physical-libpq-channel-info channel)
                (physical-libpq-check-connection-mode
                 (physical-libpq-decode-connection-info bytes) (physical-libpq-profile-mode profile))))
        channel))))

(defun physical-libpq-connect-frozen (helper profile &key on-spawn)
  "Connect to the saved cleanup route without service or environment redirects."
  (let ((channel (physical-libpq-open-channel helper :on-spawn on-spawn)))
    (with-physical-libpq-operation (channel)
      (multiple-value-bind (kind bytes)
          (physical-libpq-exchange channel #\P (physical-libpq-frozen-profile-body profile)
                                   '(#\O) 1048576)
        (declare (ignore kind))
        (setf (physical-libpq-channel-info channel)
              (physical-libpq-check-connection-mode
               (physical-libpq-decode-connection-info bytes) (physical-libpq-frozen-profile-mode profile))))
      channel)))

(defun physical-libpq-query (channel query schema tag &key (maximum 4096) command-only)
  "Run a command and require its bounded result to match SCHEMA and TAG."
  (with-physical-libpq-operation (channel)
    (let ((body (make-payload)))
      (payload-push-u32 body maximum)
      (physical-libpq-push-text body query)
      (multiple-value-bind (kind bytes)
          (physical-libpq-exchange channel #\Q body '(#\T #\C) maximum)
        (physical-libpq-check-result (physical-libpq-decode-result kind bytes)
                                     schema tag :command-only command-only)))))

(defmethod physical-client-query ((client physical-libpq-channel) query schema tag
                                  &key (maximum 4096) command-only)
  (physical-libpq-query client query schema tag :maximum maximum :command-only command-only))

(defun physical-libpq-switch-result (kind bytes)
  (let* ((row (physical-libpq-check-result
               (physical-libpq-decode-result kind bytes)
               '(("next_tli" 20) ("next_tli_startpos" 25)) "START_STREAMING"))
         (next (pg-client-native-u64 (aref row 0) t))
         (fork (pg-client-native-lsn (aref row 1))))
    (unless (> next 1)
      (pg-client-native-reject "native switch lacks a child timeline"))
    (list :switch next fork)))

(defun physical-libpq-start (channel query)
  "Start streaming, returning :COPY-BOTH or the validated timeline switch."
  (with-physical-libpq-operation (channel)
    (let ((body (make-payload)))
      (payload-push-u32 body 4096)
      (physical-libpq-push-text body query)
      (multiple-value-bind (kind bytes)
          (physical-libpq-exchange channel #\Q body '(#\B #\T) 4096)
        (if (char= kind #\B) :copy-both
            (physical-libpq-switch-result kind bytes))))))

(defun physical-libpq-start-copy-out (channel query)
  "Start QUERY as binary COPY OUT and return :COPY-OUT after format validation.
The eventual command result is bounded to 4096 bytes and checked on receive."
  (with-physical-libpq-operation (channel)
    (let ((body (make-payload)))
      (payload-push-u32 body 4096)
      (physical-libpq-push-text body query)
      (multiple-value-bind (kind bytes)
          (physical-libpq-exchange channel #\Q body '(#\U) 4096)
        (declare (ignore kind))
        (physical-libpq-check-copy-out-format bytes)))))

(defun physical-libpq-receive-frame (channel kinds wait-ms maximum reply-maximum)
  "Request one COPY reply with bounded wait, payload, and overall reply sizes."
  (unless (and (typep wait-ms '(integer 0 10000))
               (typep maximum '(integer 1 131097)))
    (error "invalid libpq copy receive bound"))
  (let ((body (make-payload)))
    (payload-push-u32 body maximum)
    (payload-push-u32 body wait-ms)
    (physical-libpq-exchange channel #\R body kinds reply-maximum
                             :timeout (+ 12 (/ wait-ms 1000)))))

(defun physical-libpq-receive (channel &key (wait-ms 1000) (maximum +physical-libpq-copy-maximum+))
  "Receive COPY data, server completion, or an idle indication within the bounds."
  (physical-libpq-receive-frame channel '(#\D #\F #\I) wait-ms maximum maximum))

(defun physical-libpq-receive-copy-out (channel tag &key (wait-ms 1000) (maximum +physical-libpq-copy-maximum+))
  "Receive COPY OUT data, idle, or command completion as kind and bytes.
D carries at most MAXIMUM bytes; I means no complete reply was available
within WAIT-MS.
C has no returned bytes and requires a command-only result matching TAG. The
helper has drained the result and checked idle before the channel can be reused.
COPY BOTH continues to use PHYSICAL-LIBPQ-RECEIVE and its own finish path."
  (with-physical-libpq-operation (channel)
    (multiple-value-bind (kind bytes)
        (physical-libpq-receive-frame channel '(#\D #\C #\I) wait-ms maximum (max maximum 4096))
      (case kind
        (#\D (when (> (length bytes) maximum)
               (pg-client-native-reject "native COPY OUT payload exceeds its bound")))
        (#\C (physical-libpq-check-result (physical-libpq-decode-result kind bytes)
                                          nil tag :command-only t)
         (setf bytes nil)))
      (values kind bytes))))

(defun physical-libpq-feedback (channel body)
  "Send feedback chosen by the caller from its own WAL and durability state."
  (unless (<= 1 (length body) 65532)
    (error "invalid libpq feedback length"))
  (physical-libpq-exchange channel #\S body '(#\A) 0)
  (values))

(defun physical-libpq-finish (channel next fork)
  "Send frontend CopyDone and verify the resulting switch against NEXT and FORK.
The caller must first flush local receipt and send truthful durability feedback."
  (with-physical-libpq-operation (channel)
    (let ((body (make-payload)))
      (payload-push-u32 body 4096)
      (multiple-value-bind (kind bytes)
          (physical-libpq-exchange channel #\E body '(#\T) 4096)
        (let ((result (physical-libpq-switch-result kind bytes)))
          (unless (equal result (list :switch next fork))
            (pg-client-native-reject "native switch differs from preparation"))
          result)))))

(defmethod physical-client-start ((client physical-libpq-channel) query)
  (physical-libpq-start client query))

(defmethod physical-client-finish ((client physical-libpq-channel) next fork)
  (physical-libpq-finish client next fork))

(defmethod physical-client-receive ((client physical-libpq-channel))
  (multiple-value-bind (kind body) (physical-libpq-receive client)
    (ecase kind
      (#\D (values :data body))
      (#\F (values :done nil))
      (#\I (values :idle nil)))))

(defmethod physical-client-feedback ((client physical-libpq-channel) payload)
  (physical-libpq-feedback client payload))

(defmethod physical-client-stop ((client physical-libpq-channel))
  (physical-libpq-stop client))

(defmethod physical-client-close ((client physical-libpq-channel))
  (physical-libpq-close client))
