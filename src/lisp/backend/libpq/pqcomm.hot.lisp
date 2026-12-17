;;; Allocation-free ASCII span kernels. The caller validates the simple octet
;;; vector and fixnum bounds and keeps inputs stable throughout both calls.
(in-package #:pg)

(declaim (optimize (speed 3) (safety 0) (debug 0)))

(defun %octet-span-ascii-p (bytes start end)
  "Test a stable, validated simple octet span for ASCII without allocation."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end))
  #+x86-64
  (when (>= (- end start) 32)
    (sb-sys:with-pinned-objects (bytes)
      (let ((sap (sb-sys:vector-sap bytes))
            (last (the fixnum (- end 32))))
        ;; Overlap the last group to cover the tail without reading past END.
        (loop for i fixnum = start then (min last (the fixnum (+ i 32)))
              for bits of-type (unsigned-byte 64) =
                                                  (logior (sb-sys:sap-ref-64 sap i)
                                                          (sb-sys:sap-ref-64 sap (the fixnum (+ i 8)))
                                                          (sb-sys:sap-ref-64 sap (the fixnum (+ i 16)))
                                                          (sb-sys:sap-ref-64 sap (the fixnum (+ i 24))))
              unless (zerop (logand #x8080808080808080 bits))
                do (return-from %octet-span-ascii-p nil)
              when (= i last) do (return-from %octet-span-ascii-p t)))))
  (loop for index fixnum from start below end
        always (< (aref bytes index) 128)))

#+(and x86-64 sb-unicode)
(defun %copy-ascii-byte-span (source source-start destination destination-start size)
  "Copy a checked nonoverlapping span between octets and Unicode SBCL base strings.
Only the supplied span is touched. x86-64 permits unaligned word access."
  (declare (type (or simple-base-string (simple-array (unsigned-byte 8) (*))) source destination)
           (type fixnum source-start destination-start size))
  (sb-sys:with-pinned-objects (source destination)
    (let ((input (sb-sys:vector-sap source))
          (output (sb-sys:vector-sap destination)))
      (loop for index fixnum from 0 below (- size 7) by 8
            do (setf (sb-sys:sap-ref-64 output (the fixnum (+ destination-start index)))
                     (sb-sys:sap-ref-64 input (the fixnum (+ source-start index))))
            finally
               (loop for tail fixnum from index below size
                     do (setf (sb-sys:sap-ref-8 output (the fixnum (+ destination-start tail)))
                              (sb-sys:sap-ref-8 input (the fixnum (+ source-start tail)))))))))

(defun %octet-span-copy-ascii (bytes start end output)
  "Copy a stable, validated ASCII span into a preallocated simple string."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end))
  (etypecase output
    (simple-base-string
     #+(and x86-64 sb-unicode)
     (when (>= (- end start) 16)
       (%copy-ascii-byte-span bytes start output 0 (- end start))
       (return-from %octet-span-copy-ascii output))
     (loop for index fixnum from start below end
           for destination fixnum from 0
           do (setf (aref output destination) (code-char (aref bytes index)))))
    ((simple-array character (*))
     (loop for index fixnum from start below end
           for destination fixnum from 0
           do (setf (aref output destination) (code-char (aref bytes index))))))
  output)

(defun try-copy-ascii-string-to-octets (string buffer start limit)
  "Copy an ASCII prefix and return the end, or NIL and the first non-ASCII character index."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start limit))
  (let ((end (+ start (length string))))
    (when (<= end limit)
      (flet ((copy-ascii (string)
               (loop for index fixnum from start below end
                     for offset fixnum from 0
                     for code = (char-code (char string offset))
                     when (> code 127)
                       do (return-from try-copy-ascii-string-to-octets (values nil offset))
                     do (setf (aref buffer index) code))))
        (declare (inline copy-ascii))
        (etypecase string
          (simple-base-string
           #+(and x86-64 sb-unicode)
           (when (>= (- end start) 16)
             (%copy-ascii-byte-span string 0 buffer start (- end start))
             (return-from try-copy-ascii-string-to-octets end))
           (copy-ascii string))
          ((simple-array character (*)) (copy-ascii string))
          (string (copy-ascii string))))
      end)))

(defun try-copy-utf8-string-to-octets (string buffer start limit)
  "Encode STRING into private scratch and return its end, or NIL for the general encoder."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start limit)
           (optimize (speed 3) (safety 1)))
  (multiple-value-bind (end first-wide) (try-copy-ascii-string-to-octets string buffer start limit)
    (when end (return-from try-copy-utf8-string-to-octets end))
    (unless first-wide (return-from try-copy-utf8-string-to-octets nil))
    (flet ((encode-rest (string check-capacity-p)
             (let ((position (+ start first-wide)))
               (declare (type fixnum position))
               (loop for index fixnum from first-wide below (length string)
                     for code fixnum = (char-code (char string index))
                     for width fixnum = (cond ((< code #x80) 1) ((< code #x800) 2)
                                              ((< code #x10000) 3) (t 4))
                     do (when (or (and check-capacity-p (> (+ position width) limit))
                                  (<= #xd800 code #xdfff) (> code #x10ffff))
                          (return-from try-copy-utf8-string-to-octets nil))
                        (ecase width
                          (1 (setf (aref buffer position) code))
                          (2 (setf (aref buffer position) (logior #xc0 (ash code -6))
                                   (aref buffer (+ position 1)) (logior #x80 (ldb (byte 6 0) code))))
                          (3 (setf (aref buffer position) (logior #xe0 (ash code -12))
                                   (aref buffer (+ position 1)) (logior #x80 (ldb (byte 6 6) code))
                                   (aref buffer (+ position 2)) (logior #x80 (ldb (byte 6 0) code))))
                          (4 (setf (aref buffer position) (logior #xf0 (ash code -18))
                                   (aref buffer (+ position 1)) (logior #x80 (ldb (byte 6 12) code))
                                   (aref buffer (+ position 2)) (logior #x80 (ldb (byte 6 6) code))
                                   (aref buffer (+ position 3)) (logior #x80 (ldb (byte 6 0) code)))))
                        (incf position width))
               position)))
      (declare (inline encode-rest))
      (typecase string
        ((simple-array character (*))
         ;; Four bytes per remaining character leave room for every scalar.
         (if (<= (- (length string) first-wide) (ash (- limit (+ start first-wide)) -2))
             (encode-rest string nil)
             (encode-rest string t)))
        (t (encode-rest string t))))))

(defun %utf8-span-scalar-count (bytes start end)
  "Count non-continuation bytes in a bounded span. This is the scalar count
for valid UTF-8 and bounds the number of writes before a malformed sequence
is rejected. The decoder must still validate each scalar."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end))
  (let ((count 0))
    (declare (type fixnum count))
    #+x86-64
    (when (>= (- end start) 32)
      (sb-sys:with-pinned-objects (bytes)
        (let ((sap (sb-sys:vector-sap bytes))
              (last-word (the fixnum (- end 8))))
          (loop while (<= start last-word)
                for word = (sb-sys:sap-ref-64 sap start)
                ;; A byte is a continuation exactly when its high bits are 10.
                for continuations = (logand #x8080808080808080 word
                                            (lognot (ash (logand word #x4040404040404040) 1)))
                do (incf count (- 8 (logcount continuations)))
                   (incf start 8)))))
    (loop for index fixnum from start below end
          unless (= (logand (aref bytes index) #xc0) #x80)
            do (incf count))
    count))

(declaim (inline %walk-short-utf8-octets))

(defun %walk-short-utf8-octets (bytes start end output &optional (output-start 0))
  "Validate a bounded UTF-8 span, optionally writing scalars from OUTPUT-START."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end output-start)
           (type (or null (simple-array character (*))) output)
           (optimize (speed 3) (safety 1)))
  (let ((position start))
    (declare (type fixnum position))
    (flet ((digit ()
             (when (>= position end) (return-from %walk-short-utf8-octets nil))
             (let ((byte (aref bytes position)))
               (incf position)
               (unless (<= #x80 byte #xbf) (return-from %walk-short-utf8-octets nil))
               (logand byte #x3f))))
      (declare (inline digit))
      (loop for count fixnum from output-start
            while (< position end)
            for lead = (aref bytes position)
            do (incf position)
               (let ((code
                       (cond ((<= lead #x7f) lead)
                             ((<= #xc2 lead #xdf)
                              (logior (ash (logand lead #x1f) 6) (digit)))
                             ((<= #xe0 lead #xef)
                              (let ((code (logior (ash (logand lead #xf) 12)
                                                  (ash (digit) 6) (digit))))
                                (if (or (< code #x800) (<= #xd800 code #xdfff))
                                    (return-from %walk-short-utf8-octets nil) code)))
                             ((<= #xf0 lead #xf4)
                              (let ((code (logior (ash (logand lead 7) 18)
                                                  (ash (digit) 12) (ash (digit) 6) (digit))))
                                (if (<= #x10000 code #x10ffff) code
                                    (return-from %walk-short-utf8-octets nil))))
                             (t (return-from %walk-short-utf8-octets nil)))))
                 (when output (setf (schar output count) (code-char code))))))
    t))

#+x86-64
(defun %utf8-packed-prefix-end (bytes start end)
  "Return the first boundary that cannot be validated a word at a time.
BYTES must be stable and START and END must already be bounds-checked.
The terminal wire reader only needs to validate these octets. Processing
complete groups here lets the scalar walker skip reconstructing each code
point, while that walker still handles mixed groups and short tails."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end)
           (optimize (speed 3) (safety 1)))
  (sb-sys:with-pinned-objects (bytes)
    (let ((sap (sb-sys:vector-sap bytes)))
      (loop with limit = (the fixnum (- end 8))
            while (<= start limit)
            for word = (sb-sys:sap-ref-64 sap start)
            for step =
                     (cond
                       ((zerop (logand word #x8080808080808080)) 8)
                       ;; Each two-byte leader must have a low five-bit value of at least two.
                       ;; Adding 30 to each isolated lane carries into bit five exactly then.
                       ((and (= (logand word #xc0e0c0e0c0e0c0e0) #x80c080c080c080c0)
                             (= (logand (+ (logand word #x001f001f001f001f)
                                           #x001e001e001e001e)
                                        #x0020002000200020)
                                #x0020002000200020)) 8)
                       ;; F0 and F4 impose opposite bounds on their second byte.
                       ((= (logand word #xc0c0c0f8c0c0c0f8) #x808080f0808080f0)
                        (flet ((valid-lead-and-second-p (lead second)
                                 (case lead
                                   (0 (>= second #x10))
                                   (4 (< second #x10))
                                   (otherwise (<= 1 lead 3)))))
                          (declare (inline valid-lead-and-second-p))
                          (when (and (valid-lead-and-second-p (ldb (byte 3 0) word) (ldb (byte 6 8) word))
                                     (valid-lead-and-second-p (ldb (byte 3 32) word) (ldb (byte 6 40) word)))
                            8)))
                       ;; Six low bytes hold two scalars. E0 and ED need a second-byte test.
                       ((= (logand word #xc0c0f0c0c0f0) #x8080e08080e0)
                        (flet ((valid-lead-and-second-p (lead second)
                                 (case lead
                                   (0 (>= second #x20))
                                   (13 (< second #x20))
                                   (otherwise t))))
                          (declare (inline valid-lead-and-second-p))
                          (when (and (valid-lead-and-second-p (ldb (byte 4 0) word) (ldb (byte 6 8) word))
                                     (valid-lead-and-second-p (ldb (byte 4 24) word) (ldb (byte 6 32) word)))
                            6))))
            while step
            do (incf start (the (member 6 8) step)))))
  start)

#+pg-utf8-avx2
(defun %utf8-avx2-prefix-end (bytes start end)
  "Validate complete mixed-width groups in a stable, checked UTF-8 span.
The caller confirms AVX2 and OS support. Each continuation must be justified
by a lead inside the block. Retry an unfinished final scalar at its lead."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end)
           (optimize (speed 3) (safety 1)))
  ;; In particular, short probes do not execute any AVX instruction.
  (when (< (- end start) 32)
    (return-from %utf8-avx2-prefix-end start))
  (sb-sys:with-pinned-objects (bytes)
    (let ((data (sb-sys:vector-sap bytes))
          (limit (the fixnum (- end 32))))
      (prog1
          (loop while (<= start limit)
                for vector = (sb-simd-avx2:s8.32-sap-ref data start)
                for high = (sb-simd-avx2:s8.32-movemask vector)
                do (if (zerop high)
                       (incf start 32)
                       ;; Compare signed lanes. Bytes 80–FF therefore use
                       ;; their negative signed representations as thresholds.
                       (flet ((above (threshold)
                                (sb-simd-avx2:u8.32-movemask
                                 (sb-simd-avx2:s8.32> vector (sb-simd-avx2:s8.32-broadcast threshold))))
                              (at (byte)
                                (sb-simd-avx2:u8.32-movemask
                                 (sb-simd-avx2:s8.32= vector (sb-simd-avx2:s8.32-broadcast byte)))))
                         (declare (inline above at))
                         (let* ((lead2 (logand high (above -65)))
                                (lead3 (logand high (above -33)))
                                (lead4 (logand high (above -17)))
                                ;; Lead masks overlap by construction. Shifting each
                                ;; one demands the next lane at that scalar width.
                                (continuations (logxor high lead2))
                                (required (logior (ash lead2 1) (ash lead3 2) (ash lead4 3))))
                           (unless (and (= continuations (ldb (byte 32 0) required))
                                        (zerop (logandc2 lead2 (above -63)))
                                        (zerop (logand high (above -12))))
                             (return start))
                           ;; Exceptional leads constrain the next continuation.
                           ;; Mask the second-byte checks to the loaded lanes.
                           (let* ((at-least-a0 (above -97))
                                  (at-least-90 (above -113))
                                  (invalid-second
                                    (logior (logandc2 (ash (at -32) 1) at-least-a0)
                                            (logand (ash (at -19) 1) at-least-a0)
                                            (logandc2 (ash (at -16) 1) at-least-90)
                                            (logand (ash (at -12) 1) at-least-90))))
                             (unless (zerop (ldb (byte 32 0) invalid-second))
                               (return start)))
                           ;; If continuation bits extend past the block, the
                           ;; highest lead is the unfinished scalar.
                           (incf start (if (> required #xffffffff)
                                           (the fixnum (1- (integer-length lead2)))
                                           32)))))
                finally (return start))
        (sb-simd-avx:vzeroupper)))))

(defun %string-span-utf8-size (string start end)
  "Count UTF-8 bytes without allocation, or return NIL for an invalid scalar.
The caller supplies a stable string and valid fixnum span of at most 4096 characters.
WITH-ARRAY-DATA resolves displaced storage; BASE-CHAR data uses ASCII width."
  (declare (type string string)
           (type fixnum start end))
  (sb-kernel:with-array-data ((data string) (begin start) (finish end))
    (if (typep data 'simple-base-string)
        (- finish begin)
        (locally
            (declare (type (simple-array character (*)) data))
          (let ((size 0))
            (declare (type fixnum size))
            (loop for index fixnum from begin below finish
                  for code fixnum = (char-code (schar data index))
                  do (incf size
                           (cond ((< code #x80) 1)
                                 ((< code #x800) 2)
                                 ((<= #xd800 code #xdfff)
                                  (return-from %string-span-utf8-size nil))
                                 ((< code #x10000) 3)
                                 ((<= code #x10ffff) 4)
                                 (t (return-from %string-span-utf8-size nil)))))
            size)))))
