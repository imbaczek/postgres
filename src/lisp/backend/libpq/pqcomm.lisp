;;;; pqcomm.lisp -- frontend/backend message framing.

(in-package #:pg)

(defstruct (frontend-message (:constructor make-frontend-message (type payload)))
  type
  payload)


(declaim (sb-ext:maybe-inline read-wire-cstring))

(defun read-wire-cstring (bytes start &key (errorp t) compact-ascii-p)
  "Read one UTF-8 field and return the offset after its terminator.
Startup reports a distinct protocol error for a missing name or value.
An empty portal or statement name needs no conversion."
  (when (and (< start (length bytes)) (zerop (aref bytes start)))
    (return-from read-wire-cstring (values "" (1+ start))))
  (let ((end (position 0 bytes :start start)))
    (cond (end (values (bytes->string bytes :start start :end end
                                            :compact-ascii-p compact-ascii-p)
                       (1+ end)))
          (errorp (error "unterminated PostgreSQL frontend string"))
          (t (values nil nil)))))

;;; ---- reading ----

(defun read-exact-bytes (stream n)
  "Read exactly N bytes. Return bytes and N, or NIL and the count on EOF."
  (when (zerop n)
    (return-from read-exact-bytes
      (values (make-array 0 :element-type '(unsigned-byte 8)) 0)))
  (let ((buf (make-array n :element-type '(unsigned-byte 8))))
    (let ((got (read-sequence buf stream)))
      (when (< got n)
        (return-from read-exact-bytes (values nil got)))
      (values buf got))))

(defun malformed-protocol-message (message)
  (ereport-fatal "08P01" message))

(defun read-startup-packet (stream &key before-body bypass-code)
  "Read an untyped startup packet and optionally classify its request code.

BEFORE-BODY runs after reading the code except for BYPASS-CODE, which returns
a true second value. Incomplete packets and invalid lengths close without a
wire error, as in PostgreSQL's ProcessStartupPacket."
  (flet ((reject (message)
           (admin-log "~a" message)
           (return-from read-startup-packet nil)))
    (multiple-value-bind (length-bytes got) (read-exact-bytes stream 4)
      (unless length-bytes
        (when (plusp got) (reject "incomplete startup packet"))
        (return-from read-startup-packet nil))
      (let ((length (bytes-to-u32 length-bytes 0)))
        (unless (<= 8 length +max-startup-message-size+)
          (reject "invalid length of startup packet"))
        (let ((code-bytes (read-exact-bytes stream 4)))
          (unless code-bytes (reject "incomplete startup packet"))
          (let ((bypass-p (and bypass-code
                               (= (bytes-to-u32 code-bytes 0) bypass-code))))
            (when (and before-body (not bypass-p)) (funcall before-body))
            (let ((tail (read-exact-bytes stream (- length 8))))
              (unless tail (reject "incomplete startup packet"))
              (values (concatenate '(vector (unsigned-byte 8)) code-bytes tail)
                      bypass-p))))))))

(defun read-message-frame (stream &optional (maximum +max-query-message-size+) expected-type)
  "Read one bounded raw frame without validating or constructing a message.

Frontend decoding belongs under live-operation admission; client readers
validate their own response schema. MAXIMUM bounds the length word, including
its four bytes. If a supplied EXPECTED-TYPE differs from the type byte, return
the type and two NIL values immediately, leaving the length and body unread."
  (let ((type-byte (read-byte stream nil nil)))
    (when (null type-byte)
      (return-from read-message-frame (values nil nil nil)))
    (when (and expected-type (/= type-byte expected-type))
      (return-from read-message-frame (values type-byte nil nil)))
    (multiple-value-bind (length-bytes got) (read-exact-bytes stream 4)
      (declare (ignore got))
      (unless length-bytes
        (return-from read-message-frame (values type-byte nil nil)))
      (let* ((length (logior (ash (aref length-bytes 0) 24)
                             (ash (aref length-bytes 1) 16)
                             (ash (aref length-bytes 2) 8)
                             (aref length-bytes 3))))
        (if (<= 4 length maximum)
            (multiple-value-bind (payload body-got)
                (read-exact-bytes stream (- length 4))
              (declare (ignore body-got))
              (values type-byte length-bytes payload))
            ;; Invalid lengths are returned for admitted validation without
            ;; allocating or attempting to consume an unbounded body.
            (values type-byte length-bytes nil))))))

(defun zero-octet-position (bytes)
  "Return the first zero's index in the active sequence, or NIL.
The identical POSITION forms let SBCL specialize the simple octet vector
branch while the general branch respects fill pointers."
  (if (typep bytes '(simple-array (unsigned-byte 8) (*)))
      (position 0 bytes)
      (position 0 bytes)))

(defun simple-query-terminator (payload)
  "Return the sole trailing NUL's offset, or NIL for a malformed query."
  (let ((end (zero-octet-position payload)))
    (and end (= end (1- (length payload))) end)))

(defun simple-query-payload-starts-with-word-p
    (payload words &optional (end (and payload
                                       (or (zero-octet-position payload) (length payload)))) (sql-trivia-p t))
  "Classify a raw query's first word before reload admission and full decoding."
  (unless payload
    (return-from simple-query-payload-starts-with-word-p nil))
  (let ((start 0))
    (labels ((whitespace-byte-p (byte)
               (member byte '(9 10 11 12 13 32)))
             (word-byte-p (byte)
               (or (<= 65 byte 90) (<= 97 byte 122)
                   (<= 48 byte 57) (= byte 95) (= byte 36)
                   (>= byte 128)))
             (skip-line-comment ()
               (loop while (and (< start end) (/= (aref payload start) 10))
                     do (incf start)))
             (skip-block-comment ()
               (incf start 2)
               (loop while (< start end)
                     do (if (and (< (1+ start) end)
                                 (= (aref payload start) 42)
                                 (= (aref payload (1+ start)) 47))
                            (progn (incf start 2) (return))
                            (incf start))))
             (skip-leading-trivia ()
               (loop
                 (cond
                   ((and (< start end) (whitespace-byte-p (aref payload start)))
                    (incf start))
                   ((and (< (1+ start) end)
                         (and sql-trivia-p (= (aref payload start) 45))
                         (= (aref payload (1+ start)) 45))
                    (skip-line-comment))
                   ((and (< (1+ start) end)
                         (and sql-trivia-p (= (aref payload start) 47))
                         (= (aref payload (1+ start)) 42))
                    (skip-block-comment))
                   ((and sql-trivia-p (< start end) (= (aref payload start) 59))
                    (incf start))
                   (t (return)))))
             (matches-word-p (word from to)
               (and (= (- to from) (length word))
                    (loop for index from from below to
                          for expected across word
                          for byte = (aref payload index)
                          for upper = (if (<= 97 byte 122) (- byte 32) byte)
                          always (= upper (char-code expected))))))
      (skip-leading-trivia)
      (let ((word-start start))
        (loop while (and (< start end) (word-byte-p (aref payload start)))
              do (incf start))
        (some (lambda (word) (matches-word-p word word-start start)) words)))))

(defun simple-query-payload-starts-with-transaction-end-p
    (payload &optional (end (and payload
                                 (or (zero-octet-position payload) (length payload)))))
  "Recognize a possible transaction end; the SQL parser remains authoritative."
  (simple-query-payload-starts-with-word-p
   payload '("COMMIT" "ROLLBACK" "END" "ABORT") end))

(defun validate-frontend-frame (type-byte length-bytes payload)
  "Check the envelope and type-specific constraints before using PAYLOAD.

Production callers run this inside the live-operation gate."
  (labels ((reject (message)
             (malformed-protocol-message message)))
    (unless length-bytes
      (reject "incomplete frontend message length"))
    (let ((length (bytes-to-u32 length-bytes 0)))
      (when (< length 4)
        (reject "frontend message length is too short"))
      (when (> length +max-query-message-size+)
        (reject "frontend message exceeds the size limit"))
      (when (and (= type-byte (char-code #\X)) (/= length 4))
        (reject "terminate message must not contain a payload"))
      (unless (and payload (= (length payload) (- length 4)))
        (reject "incomplete frontend message body"))
      (when (and (= type-byte (char-code #\Q))
                 (not (simple-query-terminator payload)))
        (reject "simple query message must contain one trailing null byte"))
      payload)))

(defun query-string (message &key (compact-ascii-p t))
  "Decode the payload of an already validated Simple Query message.
Validation guarantees a single trailing NUL, which the decoder omits.
Replication requests the full character representation for command parsing."
  (let ((payload (frontend-message-payload message)))
    (bytes->string payload :end (1- (length payload)) :compact-ascii-p compact-ascii-p)))

(defun decode-frontend-message (type-byte length-bytes payload)
  "Construct a message for callers that consume both the type and payload."
  (validate-frontend-frame type-byte length-bytes payload)
  (make-frontend-message (code-char type-byte) payload))

;;; ---- writing ----

(declaim (ftype (function (t) t) backend-frontend-output-suppressed-p))

(defvar *before-frontend-message* nil
  "Drain pending output for the destination stream before writing a protocol frame.")

(defvar *buffered-select-stream* nil
  "Destination whose result frames can wait for Flush, Sync or ReadyForQuery.")

(defun write-message (stream type payload &key (flush t))
  "Write a frame to the frontend unless this backend has suppressed output.
Small frames use one stream write. Larger ones use the temporary buffer only
for the header and send the active payload directly. Callers deferring a
flush must follow the buffered frames with a flushing message."
  (when (backend-frontend-output-suppressed-p stream)
    (return-from write-message nil))
  (when *before-frontend-message*
    (funcall *before-frontend-message* stream))
  (let ((frame (make-array 64 :element-type '(unsigned-byte 8)))
        (size (length payload)))
    (declare (dynamic-extent frame))
    (setf (aref frame 0) (char-code type))
    (store-wire-u32 frame 1 (+ 4 size))
    (if (<= size (- (length frame) 5))
        (progn
          (replace frame payload :start1 5)
          (write-sequence frame stream :end (+ 5 size)))
        (progn
          (write-sequence frame stream :end 5)
          (write-sequence payload stream))))
  ;; Keep BindComplete, RowDescription and CommandComplete in the socket buffer. Errors,
  ;; notices, suspension and ReadyForQuery still flush all preceding frames.
  (when (and flush (not (and (eq stream *buffered-select-stream*) (member type '(#\2 #\T #\C)))))
    (force-output stream)))

(defun make-payload ()
  (make-array 0 :adjustable t :fill-pointer 0
                :element-type '(unsigned-byte 8)))

(declaim (inline payload-push-span))
(declaim (inline ensure-payload-capacity))
(defun ensure-payload-capacity (payload end)
  "Reserve octets without publishing a field before its encoder succeeds."
  (let ((capacity (array-dimension payload 0)))
    (when (> end capacity)
      (adjust-array payload (max end (* 2 capacity)))))
  (sb-ext:array-storage-vector payload))
(defun payload-push-span (payload bytes begin limit)
  "Copy a frame slice directly into the payload without allocating a subsequence."
  (let* ((start (fill-pointer payload))
         (end (+ start (- limit begin))))
    (ensure-payload-capacity payload end)
    (setf (fill-pointer payload) end)
    (replace payload bytes :start1 start :end1 end :start2 begin :end2 limit))
  payload)

(defun payload-push (payload bytes)
  "Append octets to a message payload, reserving room for the full field."
  (payload-push-span payload bytes 0 (length bytes)))

(defun payload-push-u16 (p v) (payload-push p (u16-to-bytes v)) p)
(defun payload-push-u32 (p v) (payload-push p (u32-to-bytes v)) p)
(defun payload-push-byte (p v) (vector-push-extend v p) p)
(defun payload-push-u64 (payload value)
  "Append a checked unsigned word in network byte order without a temporary vector."
  (declare (type (unsigned-byte 64) value) (type (vector (unsigned-byte 8)) payload))
  (loop for shift downfrom 56 to 0 by 8
        do (vector-push-extend (ldb (byte 8 shift) value) payload))
  payload)
(defun payload-push-string (p s) (payload-push p (string->bytes s)) p)

(defun payload-push-cstring (p s)
  (payload-push-string p s)
  (vector-push-extend 0 p)
  p)
