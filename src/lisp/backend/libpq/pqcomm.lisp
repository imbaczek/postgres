;;;; pqcomm.lisp -- frontend/backend message framing.

(in-package #:pg)

(defstruct (frontend-message (:constructor make-frontend-message (type payload)))
  type
  payload)

;;; ---- byte helpers (network/big-endian, per the PostgreSQL wire protocol) ----

(declaim (sb-ext:maybe-inline bytes-to-u16))

(defun bytes-to-u16 (b off)
  (logior (ash (aref b off) 8)
          (aref b (1+ off))))

(declaim (sb-ext:maybe-inline bytes-to-u32))

(defun bytes-to-u32 (b off)
  (logior (ash (aref b off) 24)
          (ash (aref b (+ off 1)) 16)
          (ash (aref b (+ off 2)) 8)
          (aref b (+ off 3))))

(declaim (inline store-wire-u16))

(defun store-wire-u16 (buffer position value)
  "Store VALUE in network byte order in two bytes starting at POSITION."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum position)
           (type (unsigned-byte 16) value))
  (setf (aref buffer position) (ldb (byte 8 8) value)
        (aref buffer (1+ position)) (ldb (byte 8 0) value)))

(defun u16-to-bytes (v)
  (let ((b (make-array 2 :element-type '(unsigned-byte 8))))
    (store-wire-u16 b 0 (ldb (byte 16 0) v))
    b))

(declaim (inline store-wire-u32))
(defun store-wire-u32 (buffer position value)
  "Store VALUE in network byte order in four bytes starting at POSITION.
The caller must provide enough space in BUFFER."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum position)
           (type (unsigned-byte 32) value))
  (setf (aref buffer position) (ldb (byte 8 24) value)
        (aref buffer (+ position 1)) (ldb (byte 8 16) value)
        (aref buffer (+ position 2)) (ldb (byte 8 8) value)
        (aref buffer (+ position 3)) (ldb (byte 8 0) value)))

(defun u32-to-bytes (v)
  (let ((bytes (make-array 4 :element-type '(unsigned-byte 8))))
    (store-wire-u32 bytes 0 (ldb (byte 32 0) v))
    bytes))

(defun string->bytes (string)
  (sb-ext:string-to-octets string :external-format :utf-8))

(defun sql-text-octet-length (text)
  "Count UTF-8 bytes, using the encoder to report invalid input."
  (or (when (stringp text)
        (let ((end (length text)))
          (if (<= end 4096)
              (%string-span-utf8-size text 0 end)
              (loop for start from 0 below end by 4096
                    for span = (%string-span-utf8-size text start (min end (+ start 4096)))
                    unless span return nil
                      sum span))))
      (length (string->bytes text))))

(defun %decode-utf8-span (bytes start end &optional reuse)
  "Decode a bounded UTF-8 span into an owned string.
REUSE may supply private storage of the exact size. Return NIL on malformed input."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end)
           (type (or null (simple-array character (*))) reuse)
           (optimize (speed 3) (safety 1)))
  ;; Every output scalar starts at a byte outside the continuation range.
  (let* ((size (%utf8-span-scalar-count bytes start end))
         (output (if (and reuse (= (length reuse) size))
                     reuse
                     (make-string size :element-type 'character))))
    (and (%walk-short-utf8-octets bytes start end output) output)))

#+x86-64
(defvar *terminal-utf8-avx2-p* nil)

#+x86-64
(defun refresh-terminal-utf8-avx2 ()
  "Recheck the SIMD capability when a saved backend image starts."
  (setf *terminal-utf8-avx2-p*
        #+pg-utf8-avx2
        (and (fboundp 'pg-are::are-avx2-supported-p)
             (funcall (symbol-function 'pg-are::are-avx2-supported-p)))
        #-pg-utf8-avx2 nil))

#+x86-64
(progn
  (refresh-terminal-utf8-avx2)
  (pushnew 'refresh-terminal-utf8-avx2 sb-ext:*init-hooks*))

(defun %multibyte-utf8-span-valid-p (bytes start end)
  "Validate a checked span after the ASCII test has already failed."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end))
  (%walk-short-utf8-octets
   bytes
   #+x86-64
   (let ((position (if (>= (- end start) 32)
                       (%utf8-packed-prefix-end bytes start end)
                       start)))
     #+pg-utf8-avx2
     (if (and *terminal-utf8-avx2-p* (>= (- end position) 32))
         (%utf8-avx2-prefix-end bytes position end)
         position)
     #-pg-utf8-avx2 position)
   #-x86-64 start
   end nil))

(defun %utf8-span-valid-p (bytes start end)
  "Validate a checked octet span without constructing its characters."
  (or (%octet-span-ascii-p bytes start end)
      (%multibyte-utf8-span-valid-p bytes start end)))

(defun copy-validated-utf8-span (bytes start end &optional receiver)
  "Return an owned copy of valid UTF-8 or a non-NIL result from RECEIVER.
The receiver borrows the validated span only for the duration of its call."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end))
  (when (%utf8-span-valid-p bytes start end)
    (or (when receiver (funcall receiver bytes start end))
        (subseq bytes start end))))

(defun bytes->string (bytes &key (start 0) (end (length bytes)) compact-ascii-p reuse)
  "Decode UTF-8 from the byte span [START, END) to an owned string.
BYTES must remain stable during decoding.
Simple ASCII spans use the direct copy. Bounded compact spans can decode valid
UTF-8 into a single allocation. SBCL handles invalid spans and other inputs.
COMPACT-ASCII-P stores verified ASCII in a base string for callers that accept it.
REUSE may supply private storage of the chosen element type and exact length."
  (when (and (typep bytes '(simple-array (unsigned-byte 8) (*)))
             (typep start 'fixnum)
             (or (null end) (typep end 'fixnum)))
    (let ((limit (or end (length bytes))))
      (when (and (<= 0 start limit (length bytes))
                 (%octet-span-ascii-p bytes start limit))
        (return-from bytes->string
          (%octet-span-copy-ascii
           bytes start limit
           (if (and compact-ascii-p (typep reuse 'simple-base-string)
                    (= (length reuse) (- limit start)))
               reuse
               (make-string (- limit start) :element-type
                            (if compact-ascii-p 'base-char 'character))))))
      (when (and compact-ascii-p (<= 0 start limit (length bytes))
                 ;; Validate larger spans before allocating an output string.
                 ;; Small spans can afford to discard a failed decode.
                 (or (typep (- limit start) '(unsigned-byte 16))
                     (%multibyte-utf8-span-valid-p bytes start limit)))
        (let ((decoded (%decode-utf8-span
                        bytes start limit
                        (and (typep reuse '(simple-array character (*))) reuse))))
          (when decoded (return-from bytes->string decoded))))))
  (sb-ext:octets-to-string bytes :start start :end end :external-format :utf-8))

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

(defun payload-push (payload bytes)
  "Append octets to a message payload, reserving room for the full field."
  (let* ((start (fill-pointer payload))
         (end (+ start (length bytes)))
         (capacity (array-dimension payload 0)))
    (when (> end capacity)
      (adjust-array payload (max end (* 2 capacity))))
    (setf (fill-pointer payload) end)
    (replace payload bytes :start1 start :end1 end))
  payload)

(defun payload-push-u16 (p v) (payload-push p (u16-to-bytes v)) p)
(defun payload-push-u32 (p v) (payload-push p (u32-to-bytes v)) p)
(defun payload-push-byte (p v) (vector-push-extend v p) p)
(defun payload-push-string (p s) (payload-push p (string->bytes s)) p)

(defun payload-push-cstring (p s)
  (payload-push-string p s)
  (vector-push-extend 0 p)
  p)
