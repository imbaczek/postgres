;;;; pqcomm.lisp -- frontend/backend message framing.

(in-package #:pg)

(defstruct (frontend-message (:constructor make-frontend-message (type payload)))
  type
  payload)

;;; ---- byte helpers (network/big-endian, per the PostgreSQL wire protocol) ----

(defun bytes-to-u16 (b off)
  (logior (ash (aref b off) 8)
          (aref b (1+ off))))

(defun bytes-to-u32 (b off)
  (logior (ash (aref b off) 24)
          (ash (aref b (+ off 1)) 16)
          (ash (aref b (+ off 2)) 8)
          (aref b (+ off 3))))

(defun u16-to-bytes (v)
  (let ((b (make-array 2 :element-type '(unsigned-byte 8))))
    (setf (aref b 0) (logand (ash v -8) #xFF)
          (aref b 1) (logand v #xFF))
    b))

(defun u32-to-bytes (v)
  (let ((b (make-array 4 :element-type '(unsigned-byte 8))))
    (setf (aref b 0) (logand (ash v -24) #xFF)
          (aref b 1) (logand (ash v -16) #xFF)
          (aref b 2) (logand (ash v -8) #xFF)
          (aref b 3) (logand v #xFF))
    b))

(defun string->bytes (string)
  (sb-ext:string-to-octets string :external-format :utf-8))

(defun %decode-short-utf8-octets (bytes start end &optional reuse)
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

(defun %utf8-span-valid-p (bytes start end)
  "Validate a checked octet span without constructing its characters."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end))
  (or (%octet-span-ascii-p bytes start end)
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
       end nil)))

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
                 (<= (- limit start) 4096))
        (let ((decoded (%decode-short-utf8-octets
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

(defun decode-frontend-message (type-byte length-bytes payload)
  "Validate raw frame fields and construct a frontend message.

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
      (when (= type-byte (char-code #\Q))
        (let ((terminator (position 0 payload)))
          (unless (and terminator
                       (= terminator (1- (length payload))))
            (reject
             "simple query message must contain one trailing null byte"))))
      (make-frontend-message (code-char type-byte) payload))))

;;; ---- writing ----

(declaim (ftype (function (t) t) backend-frontend-output-suppressed-p))

(defvar *before-frontend-message* nil
  "Drain pending output for the destination stream before writing a protocol frame.")

(defun write-message (stream type payload)
  "Write a frame to the frontend unless this backend has suppressed output."
  (when (backend-frontend-output-suppressed-p stream)
    (return-from write-message nil))
  (when *before-frontend-message*
    (funcall *before-frontend-message* stream))
  (write-byte (char-code type) stream)
  (write-sequence (u32-to-bytes (+ 4 (length payload))) stream)
  (write-sequence payload stream)
  (force-output stream))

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
