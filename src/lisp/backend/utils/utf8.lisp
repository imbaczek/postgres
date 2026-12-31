;;;; Count, copy and validate PostgreSQL UTF-8 strings and octet spans.

(in-package #:pg)

(defun string->bytes (string)
  (sb-ext:string-to-octets string :external-format :utf-8))

(declaim (inline utf8-span-size))

(defun utf8-span-size (string start end)
  "Count at most 4096 characters. Let the encoder diagnose invalid input."
  (or (and (stringp string) (%string-span-utf8-size string start end))
      (length (sb-ext:string-to-octets string :start start :end end :external-format :utf-8))))

(defun check-nul-free-span (string start end message)
  "Reject embedded NUL in one bounded protocol span without copying it."
  (when (find (code-char 0) string :start start :end end)
    (error "~a" message)))

(defun bounded-utf8-size (string &optional interruptible-p nul-message)
  "Count streamed text. Poll before inspecting each block when interruptible.
If NUL-MESSAGE is supplied, reject NULs after validating the same block."
  (loop with length = (length string)
        for start from 0 below length by 4096
        for end = (min length (+ start 4096))
        when interruptible-p do (check-for-interrupts)
          sum (utf8-span-size string start end)
        when nul-message do (check-nul-free-span string start end nul-message)))

(defun interruptible-utf8-size (string &optional nul-message)
  (bounded-utf8-size string t nul-message))

(defun sql-text-octet-length (text)
  "Count a SQL string, keeping the common short value on the direct path."
  (if (<= (length text) 4096)
      (utf8-span-size text 0 (length text))
      (bounded-utf8-size text)))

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

(defun write-ascii-span (data start end output)
  "Copy a verified ASCII span into bounded scratch for stream delivery."
  (declare (type (simple-array (unsigned-byte 8) (*)) data)
           (type fixnum start end)
           (type stream output))
  (let ((text (make-string 2048 :element-type 'base-char)))
    (declare (dynamic-extent text))
    (loop for index fixnum from start below end by 2048
          for next fixnum = (min end (+ index 2048))
          do (%octet-span-copy-ascii data index next text)
             (write-string text output :end (- next index)))))

(defun call-with-utf8-input (context receiver feed)
  "Decode one uninterrupted UTF-8 field across arbitrarily split blocks.
FEED borrows the byte and block consumers until it returns. RECEIVER may
be a function of character and position, a stream or NIL for validation only."
  (declare (type (or null stream function) receiver) (type function feed)
           (optimize (speed 3) (safety 1)))
  (let ((needed 0) (code 0) (minimum 0) (position 0))
    (declare (type fixnum needed code minimum position))
    (labels ((emit (value)
               (cond ((functionp receiver) (funcall receiver (code-char value) position))
                     (receiver (write-char (code-char value) receiver)))
               (incf position))
             (invalid ()
               (error "invalid UTF-8 in ~a" context))
             (consume (byte)
               (declare (type (unsigned-byte 8) byte))
               (if (zerop needed)
                   (cond ((< byte #x80) (emit byte))
                         ((<= #xc2 byte #xdf) (setf needed 1 code (logand byte #x1f) minimum #x80))
                         ((<= #xe0 byte #xef) (setf needed 2 code (logand byte #x0f) minimum #x800))
                         ((<= #xf0 byte #xf4) (setf needed 3 code (logand byte #x07) minimum #x10000))
                         (t (invalid)))
                   (progn
                     (unless (<= #x80 byte #xbf) (invalid))
                     (setf code (logior (ash code 6) (logand byte #x3f)))
                     (decf needed)
                     (when (zerop needed)
                       (unless (and (<= minimum code #x10ffff) (not (<= #xd800 code #xdfff)))
                         (invalid))
                       (emit code)))))
             (block-input (data &optional (start 0) (end (length data)))
               (declare (type vector data) (type fixnum start end))
               (unless (<= 0 start end (length data))
                 (error "invalid UTF-8 input span"))
               ;; A pending scalar must read its next continuation, even
               ;; when all the remaining input is ASCII.
               (loop while (and (plusp needed) (< start end))
                     do (consume (aref data start)) (incf start))
               (when (and (not (functionp receiver)) (typep data '(simple-array (unsigned-byte 8) (*))))
                 (cond ((%octet-span-ascii-p data start end)
                        (when receiver (write-ascii-span data start end receiver))
                        (return-from block-input (incf position (- end start))))
                       ((and (null receiver) (%multibyte-utf8-span-valid-p data start end))
                        (return-from block-input
                          (incf position (%utf8-span-scalar-count data start end))))))
               (loop for index fixnum from start below end do (consume (aref data index)))))
      (declare (inline emit consume)
               (dynamic-extent #'consume #'block-input))
      (funcall feed #'consume #'block-input)
      (unless (zerop needed) (error "truncated UTF-8 in ~a" context))
      position)))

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
