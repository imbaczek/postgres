;;;; General spill values, detached datum provenance and compact frame codecs.

(in-package #:pg)

(defparameter +query-spill-eof+ (gensym "QUERY-SPILL-EOF-"))

(defun datum-origins-for-spill (origins)
  "Represent detached origins with ordinary vectors and lists for sort/spill."
  (when origins
    (map 'vector
         (lambda (origin)
           (when origin
             (list (datum-origin-external-p origin)
                   (and (datum-origin-compressed origin)
                        (heap-compressed-varlena-payload (datum-origin-compressed origin)))
                   (datum-origin-descriptor origin))))
         origins)))

(defun datum-origins-from-spill (origins)
  "Restore owned detached origins after a row has been copied or spilled."
  (when origins
    (map 'vector
         (lambda (origin)
           (when origin
             (make-owned-datum-origin (first origin) (second origin) (third origin))))
         origins)))

(defun make-query-spill-inet (address prefix)
  "Restore an INET value from a replay-owned address and validate its prefix.
Adopt a simple compact address and normalize an adjustable general address."
  (unless (and (typep address '(vector (unsigned-byte 8)))
               (member (length address) '(4 16))
               (integerp prefix) (<= 0 prefix (* 8 (length address))))
    (error "Invalid spill inet"))
  (make-sql-inet :address (if (typep address '(simple-array (unsigned-byte 8) (*)))
                              address
                              (make-array (length address) :element-type '(unsigned-byte 8)
                                                           :initial-contents address))
                 :prefix prefix))

(defun query-spill-decode (value)
  (cond
    ((and (consp value) (eq (first value) :pg-query-spill-jsonb))
     (make-sql-jsonb (query-spill-decode (second value))))
    ((and (consp value) (eq (first value) :pg-query-spill-uuid))
     (sql-uuid-input (second value)))
    ((and (consp value) (eq (first value) :pg-query-spill-inet))
     (make-query-spill-inet (query-spill-decode (second value)) (third value)))
    ((and (consp value) (eq (first value) :pg-query-spill-timetz))
     (make-sql-timetz (second value) (third value)))
    ((and (consp value) (eq (first value) :pg-query-spill-interval))
     (make-sql-interval (second value) (third value) (fourth value)))
    ((and (consp value) (eq (first value) :pg-query-spill-float))
     (sql-float-from-bits (third value) (second value)))
    ((and (consp value) (eq (first value) :pg-query-spill-numeric))
     (make-sql-decimal (second value) (third value)))
    ((and (consp value) (eq (first value) :pg-query-spill-oidvector))
     (make-sql-oidvector (query-spill-decode (second value))))
    ((and (consp value) (eq (first value) :pg-query-spill-array))
     (make-sql-array :element-type-id (query-spill-decode (second value))
                     :elements (query-spill-decode (third value))
                     :dimensions (query-spill-decode (fourth value))
                     :lower-bounds (query-spill-decode (fifth value))))
    ((and (consp value) (eq (first value) :pg-query-spill-record))
     (make-sql-record :fields (query-spill-decode (second value))
                      :values (query-spill-decode (third value))))
    ((and (consp value) (eq (first value) :pg-query-spill-vector))
     (let* ((element-type (second value))
            (elements (third value)))
       (if (equal (array-element-type elements) element-type)
           (progn
             (dotimes (index (length elements))
               (setf (aref elements index)
                     (query-spill-decode (aref elements index))))
             elements)
           (make-array (length elements)
                       :element-type element-type
                       :initial-contents
                       (map 'vector #'query-spill-decode elements)))))
    ((consp value)
     ;; Copy long list spines without consuming one control-stack frame per
     ;; element. A tagged cdr must still be decoded as a whole value, just as
     ;; in the recursive implementation; keep these tags in sync with above.
     (let ((head nil) (last nil) (tail value) (count 0))
       (loop while (and (consp tail)
                        (not (member (car tail)
                                     '(:pg-query-spill-jsonb :pg-query-spill-timetz
                                       :pg-query-spill-uuid :pg-query-spill-inet :pg-query-spill-interval :pg-query-spill-float
                                       :pg-query-spill-numeric :pg-query-spill-array
                                       :pg-query-spill-record :pg-query-spill-vector))))
             do (when (zerop (mod count 4096)) (check-for-interrupts))
                (let ((cell (cons (query-spill-decode (car tail)) nil)))
                  (if last (setf (cdr last) cell) (setf head cell))
                  (setf last cell))
                (incf count)
                (setf tail (cdr tail)))
       (setf (cdr last) (query-spill-decode tail))
       head))
    (t value)))

(defun query-spill-write-value (stream value)
  ;; Preserve coefficient and display scale across spill and replay, including
  ;; decimals nested in composite rows, without evaluating reader forms.
  (cond
    ;; Spill the parsed tree recursively, preserving nested decimal scale for
    ;; replay; this temporary encoding is distinct from JSONB's storage bytes.
    ((sql-jsonb-p value)
     (write-string "(:pg-query-spill-jsonb " stream)
     (query-spill-write-value stream (sql-jsonb-value value))
     (write-char #\) stream))
    ((sql-uuid-p value)
     (format stream "(:pg-query-spill-uuid ~s)" (sql-uuid-output value)))
    ((pg.sql-types::sql-inet-p value)
     (multiple-value-bind (address prefix) (sql-inet-parts value)
       (write-string "(:pg-query-spill-inet " stream)
       (query-spill-write-value stream address)
       (format stream " ~d)" prefix)))
    ((sql-timetz-p value)
     (format stream "(:pg-query-spill-timetz ~d ~d)" (sql-timetz-microseconds value) (sql-timetz-zone-west value)))
    ((sql-interval-p value)
     (format stream "(:pg-query-spill-interval ~d ~d ~d)" (sql-interval-months value)
             (sql-interval-days value) (sql-interval-microseconds value)))
    ((floatp value)
     (let ((type (if (typep value 'single-float) :float4 :float8)))
       (format stream "(:pg-query-spill-float ~s ~d)" type (sql-float-bits value type))))
    ((sql-decimal-p value)
     (format stream "(:pg-query-spill-numeric ~d ~d)" (sql-decimal-coefficient value) (sql-decimal-scale value)))
    ((sql-oidvector-p value)
     (write-string "(:pg-query-spill-oidvector " stream)
     (query-spill-write-value stream (sql-array-elements value))
     (write-char #\) stream))
    ;; Preserve the complete array shape, element type and contents for replay.
    ((sql-array-p value)
     (write-string "(:pg-query-spill-array " stream)
     (query-spill-write-value stream (sql-array-element-type-id value))
     (write-char #\Space stream)
     (query-spill-write-value stream (sql-array-elements value))
     (write-char #\Space stream)
     (query-spill-write-value stream (sql-array-dimensions value))
     (write-char #\Space stream)
     (query-spill-write-value stream (sql-array-lower-bounds value))
     (write-char #\) stream))
    ((sql-record-p value)
     (write-string "(:pg-query-spill-record " stream)
     (query-spill-write-value stream (sql-record-fields value))
     (write-char #\Space stream)
     (query-spill-write-value stream (sql-record-values value))
     (write-char #\) stream))
    ((stringp value)
     (write value :stream stream))
    ((vectorp value)
     (write-string "(:pg-query-spill-vector " stream)
     (write (array-element-type value) :stream stream)
     (write-char #\Space stream)
     (if (typep value '(vector (unsigned-byte 8)))
         (progn
           (write-string "#U8(" stream)
           (loop with digits = "0123456789ABCDEF"
                 for byte across value
                 do (write-char (char digits (ash byte -4)) stream)
                    (write-char (char digits (logand byte #x0f)) stream))
           (write-char #\) stream))
         (progn
           (write-string "#(" stream)
           (loop for element across value
                 for first-p = t then nil
                 do (unless first-p (write-char #\Space stream))
                    (query-spill-write-value stream element))
           (write-char #\) stream)))
     (write-char #\) stream))
    ((consp value)
     (write-char #\( stream)
     (loop for tail = value then (cdr tail)
           for first-p = t then nil
           do (unless first-p (write-char #\Space stream))
              (query-spill-write-value stream (car tail))
           when (not (consp (cdr tail)))
             do (unless (null (cdr tail))
                  (write-string " . " stream)
                  (query-spill-write-value stream (cdr tail)))
                (return))
     (write-char #\) stream))
    (t
     (write value :stream stream))))

(defun query-spill-hex-digit (character)
  (position (char-upcase character) "0123456789ABCDEF"))

(defun read-query-spill-byte-vector (stream subchar argument)
  (declare (ignore subchar argument))
  (unless (char= (read-char stream) #\8)
    (error "Malformed query spill byte vector"))
  (unless (char= (read-char stream) #\()
    (error "Malformed query spill byte vector"))
  (let ((bytes (make-array 0 :element-type '(unsigned-byte 8)
                             :adjustable t :fill-pointer 0))
        (high-nibble nil))
    (loop for character = (read-char stream nil nil)
          do (cond
               ((null character)
                (error "Unterminated query spill byte vector"))
               ((char= character #\))
                (when high-nibble
                  (error "Odd number of hex digits in query spill byte vector"))
                (return))
               ((find character '(#\Space #\Tab #\Newline #\Return)))
               ((null high-nibble)
                (setf high-nibble (query-spill-hex-digit character))
                (unless high-nibble
                  (error "Invalid hex digit in query spill byte vector")))
               (t
                (let ((low-nibble (query-spill-hex-digit character)))
                  (unless low-nibble
                    (error "Invalid hex digit in query spill byte vector"))
                  (vector-push-extend (+ (ash high-nibble 4) low-nibble) bytes)
                  (setf high-nibble nil)))))
    bytes))

(defparameter *query-spill-readtable*
  (let ((readtable (copy-readtable nil)))
    (set-dispatch-macro-character #\# #\u
                                  #'read-query-spill-byte-vector readtable)
    (set-dispatch-macro-character #\# #\U
                                  #'read-query-spill-byte-vector readtable)
    readtable))

;; A sort run uses bivalent streams so compact and readable records can share
;; a file. A compact record starts with its two-byte big-endian total length.
;; The leading byte #xff selects a newline-terminated general spill record.
;; Compact values use one-byte tags, little-endian signed 32-bit integers,
;; UTF-8 strings, simple vectors, and cons cells. The fixed buffer bounds each
;; compact record; other values and larger records use the general format.
(defconstant +query-sort-spill-buffer-size+ 4096)

(defconstant +query-compact-spill-max-frame-size+ #xfeff
  "The two-byte size includes its header. A leading #xff introduces a text record.")

(defun make-query-sort-spill-buffer (&optional (capacity +query-sort-spill-buffer-size+))
  (make-array capacity :element-type '(unsigned-byte 8)))

(defun encode-query-sort-spill-item (value buffer &optional (start 0) (limit (length buffer)) wire-text-slots)
  "Encode VALUE into BUFFER and return the frame size.
Return NIL if the value, nesting depth, or encoded size needs the general format.
Write within [START, LIMIT) and leave the frame length relative to START.
WIRE-TEXT-SLOTS is an exact-width top-level row mask. Octets in marked
fields are validated UTF-8 supplied by the terminal producer."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start limit))
  (unless (<= 0 start (+ start 3) limit (length buffer))
    (return-from encode-query-sort-spill-item nil))
  (when (> (- limit start) +query-compact-spill-max-frame-size+)
    (setf limit (+ start +query-compact-spill-max-frame-size+)))
  (let ((position (+ start 2)))
    (declare (type fixnum position))
    (labels ((put-byte (byte)
               (declare (type (unsigned-byte 8) byte))
               (when (= position limit)
                 (return-from encode-query-sort-spill-item nil))
               (setf (aref buffer position) byte)
               (incf position))
             (put-size (size)
               (declare (type (unsigned-byte 16) size))
               (put-byte (ash size -8))
               (put-byte (logand size #xff)))
             (put-string (value)
               (let* ((start (+ position 3))
                      (end (try-copy-utf8-string-to-octets value buffer start limit)))
                 ;; The general writer handles an oversized or unencodable string.
                 (unless end (return-from encode-query-sort-spill-item nil))
                 (put-byte 5)
                 (put-size (- end start))
                 (setf position end)))
             (put-value (value depth &optional wire-text-p)
               (declare (type (integer 0 33) depth))
               (when (> depth 32) (return-from encode-query-sort-spill-item nil))
               (cond
                 ((null value) (put-byte 0))
                 ((eq value +null+) (put-byte 1))
                 ((eq value t) (put-byte 3))
                 ((typep value '(signed-byte 32))
                  (when (> (+ position 5) limit)
                    (return-from encode-query-sort-spill-item nil))
                  (setf (aref buffer position) 4)
                  (page-set-u32 buffer (1+ position) value)
                  (incf position 5))
                 ((typep value '(signed-byte 64))
                  (when (> (+ position 9) limit)
                    (return-from encode-query-sort-spill-item nil))
                  (setf (aref buffer position) 9)
                  (page-set-u64 buffer (1+ position) value)
                  (incf position 9))
                 ((stringp value) (put-string value))
                 ((typep value '(vector (unsigned-byte 8)))
                  (let ((size (length value)))
                    (when (> (+ position 3 size) limit)
                      (return-from encode-query-sort-spill-item nil))
                    (put-byte (if wire-text-p 5 8))
                    (put-size size)
                    (replace buffer value :start1 position)
                    (incf position size)))
                 ((simple-vector-p value)
                  (when (> (length value) (- limit position 3))
                    (return-from encode-query-sort-spill-item nil))
                  (put-byte 6)
                  (put-size (length value))
                  (if (and wire-text-slots (zerop depth))
                      (loop for element across value
                            for slot from 0
                            do (put-value element 1 (= 1 (sbit wire-text-slots slot))))
                      (loop for element across value do (put-value element (1+ depth)))))
                 ((and (eq (type-of value) 'sql-array)
                       (sql-array-type (sql-array-element-type-id value)))
                  (put-byte 10)
                  (put-value (type-oid (sql-array-element-type-id value)) (1+ depth))
                  (put-value (sql-array-dimensions value) (1+ depth))
                  (put-value (sql-array-lower-bounds value) (1+ depth))
                  (put-value (sql-array-elements value) (1+ depth)))
                 ((pg.sql-types::sql-inet-p value)
                  (multiple-value-bind (address prefix) (sql-inet-parts value)
                    (put-byte 11)
                    (put-byte prefix)
                    (put-value address (1+ depth))))
                 ((sql-uuid-p value)
                  (when (> (+ position 1 +sql-uuid-size+) limit)
                    (return-from encode-query-sort-spill-item nil))
                  (put-byte 12)
                  (replace buffer (sql-uuid-bytes value) :start1 position)
                  (incf position +sql-uuid-size+))
                 ((consp value)
                  (put-byte 7)
                  (put-value (car value) (1+ depth))
                  (put-value (cdr value) (1+ depth)))
                 (t (return-from encode-query-sort-spill-item nil)))))
      (declare (inline put-byte put-size))
      (put-value value 0)
      (let ((size (- position start)))
        (setf (aref buffer start) (ash size -8)
              (aref buffer (1+ start)) (logand size #xff))
        size))))

(defun query-spill-octet-field (buffer start end borrow-p &optional reuse)
  "Read octets, borrowing wide fields only for a terminal replay consumer."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start end))
  (let ((size (- end start)))
    (cond ((and borrow-p (>= size 64))
           (make-array size :element-type '(unsigned-byte 8)
                            :displaced-to buffer :displaced-index-offset start))
          ((and (not borrow-p)
                (typep reuse '(simple-array (unsigned-byte 8) (*)))
                (= size (length reuse)))
           (replace reuse buffer :start2 start :end2 end))
          (t (subseq buffer start end)))))

(defun decode-query-sort-spill-item (buffer end &optional wire-text-slots (start 0)
                                                  projected-key-slots projected-keys reusable-vector (reuse-depth 2))
  "Decode a compact frame in BUFFER spanning [START, END).
WIRE-TEXT-SLOTS marks terminal result fields that may borrow bytes until the next decode.
A mixed terminal spool can supply masks for multiple record widths.
REUSE-DEPTH zero recycles only REUSABLE-VECTOR. The default also recycles
its child vectors and their payloads when the consumer has released them.
For an intermediate merge, fill PROJECTED-KEYS and return the sequence without
materializing the other fields. Return NIL for an envelope that needs ordinary replay."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start end))
  (unless (<= 0 start (+ start 3) end (length buffer))
    (error "Invalid sort spill frame bounds"))
  (let ((position (+ start 2)))
    (declare (type fixnum position))
    (labels ((take-byte ()
               (when (= position end) (error "Truncated sort spill item"))
               (prog1 (aref buffer position) (incf position)))
             (take-size ()
               (logior (ash (take-byte) 8) (take-byte)))
             (take-vector-length ()
               (let ((length (take-size)))
                 (when (> length (- end position)) (error "Truncated spill vector"))
                 length))
             (take-value (&optional text-slots wire-text-p discard-p reuse (reuse-depth 0))
               (ecase (take-byte)
                 (0 nil)
                 (1 +null+)
                 (3 t)
                 (4 (when (> (+ position 4) end) (error "Truncated sort spill integer"))
                  (let ((value (page-u32 buffer position)))
                    (incf position 4)
                    (if (logbitp 31 value) (- value #x100000000) value)))
                 (5 (let* ((size (take-size))
                           (last (+ position size)))
                      (when (> last end) (error "Truncated sort spill string"))
                      (prog1 (if (and (or discard-p wire-text-p)
                                      (%utf8-span-valid-p buffer position last))
                                 (unless discard-p
                                   (query-spill-octet-field buffer position last t))
                                 (bytes->string buffer :start position :end last
                                                       :compact-ascii-p t :reuse reuse))
                        (setf position last))))
                 (6 (let* ((length (take-vector-length))
                           (text-slots (if (consp text-slots)
                                           (find length text-slots :key #'length)
                                           text-slots))
                           (reusing-p (and (simple-vector-p reuse) (= length (length reuse))))
                           (reuse-elements-p (and reusing-p (plusp reuse-depth)))
                           (child-depth (if reuse-elements-p (1- reuse-depth) 0))
                           (value (if reusing-p reuse (make-array length))))
                      (if (and text-slots (= length (length text-slots)))
                          (dotimes (index length value)
                            (setf (svref value index)
                                  (take-value nil (= 1 (sbit text-slots index)) nil
                                              (when reuse-elements-p (svref value index)) child-depth)))
                          (dotimes (index length value)
                            (setf (svref value index)
                                  (take-value nil nil nil
                                              (when reuse-elements-p (svref value index)) child-depth))))))
                 (7 (cons (take-value) (take-value)))
                 (8 (let* ((length (take-size))
                           (last (+ position length)))
                      (when (> last end) (error "Truncated sort spill bytes"))
                      (prog1 (unless discard-p
                               (query-spill-octet-field buffer position last wire-text-p reuse))
                        (setf position last))))
                 (9 (when (> (+ position 8) end) (error "Truncated sort spill bigint"))
                  (prog1 (heap-read-int8 buffer position)
                    (incf position 8)))
                 (10 (let* ((element-type (sql-type-from-oid (take-value)))
                            (dimensions (take-value))
                            (bounds (take-value))
                            (elements (take-value)))
                       (unless (and element-type (sql-array-type element-type)
                                    (listp dimensions) (listp bounds) (vectorp elements))
                         (error "Invalid sort spill array"))
                       (make-sql-array :element-type-id element-type :dimensions dimensions
                                       :lower-bounds bounds :elements elements)))
                 (11 (let ((prefix (take-byte)))
                       (make-query-spill-inet (take-value) prefix)))
                 (12 (when (> (+ position +sql-uuid-size+) end)
                       (error "Truncated sort spill uuid"))
                  (prog1 (sql-uuid-from-octets buffer position)
                    (incf position +sql-uuid-size+))))))
      (declare (inline take-byte take-size take-vector-length))
      (if projected-key-slots
          (block projected
            ;; Only the three-field #(sequence nil row) envelope is forwarded.
            (unless (and (= (take-byte) 6) (= (take-vector-length) 3))
              (return-from projected nil))
            (let ((sequence (take-value)))
              (unless (and (typep sequence '(integer 0 *))
                           (= (take-byte) 0) (= (take-byte) 6))
                (return-from projected nil))
              (let ((length (take-vector-length))
                    (remaining (length projected-keys)))
                (dotimes (index length)
                  (let* ((key-indices (and (< index (length projected-key-slots))
                                           (svref projected-key-slots index)))
                         (value (take-value nil nil (not key-indices))))
                    (when key-indices
                      (unless (or (integerp value) (eq value +null+))
                        (return-from projected nil))
                      (dolist (key key-indices)
                        (setf (svref projected-keys key) value)
                        (decf remaining)))))
                (unless (= position end) (error "Invalid sort spill item length"))
                (when (zerop remaining) sequence))))
          ;; The sort envelope and its row and key vectors own their decoded fields.
          (let ((value (take-value wire-text-slots nil nil reusable-vector reuse-depth)))
            (unless (= position end) (error "Invalid sort spill item length"))
            value)))))
