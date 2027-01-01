;;;; Checked binary and text decoding of bound parameter values.

(in-package #:pg)

(defvar *extended-binary-array-element-number* nil
  "One-based element index while a binary array delegates to a scalar receiver.")

(defun report-extended-binary-trailing-data (parameter-number)
  (cond (*extended-binary-array-element-number*
         (ereport "22P03" "improper binary format in array element ~d"
                  *extended-binary-array-element-number*))
        (parameter-number
         (ereport "22P03" "incorrect binary data format in bind parameter ~d" parameter-number))
        (t (ereport "22P03" "incorrect binary data format"))))

(defun check-extended-binary-exact-length (actual expected parameter-number
                                           &optional (short-message "insufficient data left in message"))
  (when (< actual expected)
    (ereport "08P01" "~a" short-message))
  (when (> actual expected)
    (report-extended-binary-trailing-data parameter-number)))

(defun extended-binary-numeric-input (bytes parameter-number &optional (start 0) (end (length bytes)))
  "Read numeric_recv's base-10000 representation, truncating to display scale."
  (declare (inline bytes-to-u16))
  (labels ((u16 (offset)
             (when (< (- end start) (+ offset 2))
               (ereport "08P01" "insufficient data left in message"))
             (bytes-to-u16 bytes (+ start offset)))
           (group-at (i)
             (let ((digit (u16 (+ 8 (* i 2)))))
               (when (>= digit 10000)
                 (ereport "22P03" "invalid digit in external \"numeric\" value"))
               digit)))
    (let* ((count (u16 0)) (encoded-weight (u16 2))
                           (weight (signed-word-value encoded-weight 16))
                           (sign (u16 4))
                           (scale (progn
                                    (unless (member sign '(#x0000 #x4000 #xc000 #xd000 #xf000))
                                      (ereport "22P03" "invalid sign in external \"numeric\" value"))
                                    (u16 6))))
      (when (> scale #x3fff) (ereport "22P03" "invalid scale in external \"numeric\" value"))
      ;; Validate all digits, including those discarded by trunc_var. Special
      ;; values have no coefficient, and a partial last group is truncated below.
      (let* ((keep (if (> sign #x4000) 0
                       (max 0 (min count (+ (1+ weight) (ceiling scale 4))))))
             (acc (combine-numeric-digits keep 4 #'group-at)))
        (loop for i from keep below count do (group-at i))
        (unless (= (- end start) (+ 8 (* 2 count)))
          (report-extended-binary-trailing-data parameter-number))
        (case sign
          (#xc000 :numeric-nan) (#xd000 :numeric-positive-infinity) (#xf000 :numeric-negative-infinity)
          (otherwise
           (decimal-from-numeric-groups acc keep weight scale (= sign #x4000))))))))

(defun extended-binary-temporal-input (bytes type parameter-number &optional (start 0) (end (length bytes)))
  "Decode temporal fields in C receiver order, checking range before trailing bytes."
  (let ((offset start))
    (flet ((read-field (integer-type)
             (let ((next (+ offset (sql-integer-byte-width integer-type))))
               (when (> next end)
                 (ereport "08P01" "insufficient data left in message"))
               (prog1 (read-wire-integer bytes offset integer-type)
                 (setf offset next)))))
      (let* ((value (read-field (if (eq type :date) :int4 :int8)))
             (result
               (ecase type
                 (:date
                  (unless (or (= value +int4-min+) (= value +int4-max+)
                              (<= (- +postgres-epoch-julian-day+) value
                                  (- 2147483493 +postgres-epoch-julian-day+)))
                    (ereport "22008" "date out of range"))
                  value)
                 ((:time :timetz)
                  (unless (<= 0 value +sql-microseconds-per-day+)
                    (ereport "22008" "time out of range"))
                  (if (eq type :time)
                      value
                      (let ((zone (read-field :int4)))
                        (unless (< -57600 zone 57600)
                          (ereport "22009" "time zone displacement out of range"))
                        (make-sql-timetz value zone))))
                 ((:timestamp :timestamptz)
                  (unless (or (= value +int8-min+) (= value +int8-max+)
                              (and (<= -211813488000000000 value)
                                   (< value 9223371331200000000)))
                    (ereport "22008" "timestamp out of range"))
                  value)
                 (:interval
                  (let* ((days (read-field :int4))
                         (months (read-field :int4)))
                    (make-sql-interval months days value))))))
        (when (< offset end)
          (report-extended-binary-trailing-data parameter-number))
        result))))

(defun extended-binary-bit-input (bytes parameter-number &optional (start 0) (end (length bytes)))
  "Decode PostgreSQL's bit count and MSB-first bytes, ignoring padding bits."
  (let ((size (- end start)))
    (when (< size 4)
      (ereport "08P01" "insufficient data left in message"))
    (let* ((count (bytes-to-u32 bytes start))
           (expected (+ 4 (ceiling count 8))))
      (when (> count +sql-bit-max-input-length+)
        (ereport "22P03" "invalid length in external bit string"))
      (when (< size expected)
        (ereport "08P01" "insufficient data left in message"))
      (when (> size expected)
        (report-extended-binary-trailing-data parameter-number))
      (unpack-sql-bit-bytes bytes (+ start 4) count))))

(defun report-missing-aclitem-binary-input ()
  (ereport "42883" "no binary input function available for type aclitem"))

(declaim (ftype (function (t t t &optional fixnum fixnum) *) extended-binary-input))

(defun extended-binary-array-input (bytes element-type parameter-number &key catalog-vector-type
                                                                          (start 0) (end (length bytes)))
  "Decode a PostgreSQL array using the scalar codec for each non-NULL element."
  (let ((offset start))
    (flet ((read-word (&optional signed-p)
             (when (> (+ offset 4) end)
               (ereport "08P01" "insufficient data left in message"))
             (let ((word (bytes-to-u32 bytes offset)))
               (incf offset 4)
               (if signed-p (signed-word-value word 32) word))))
      (let ((rank (read-word t)))
        (when (minusp rank)
          (ereport "22P03" "invalid number of dimensions: ~d" rank))
        (when (> rank 6)
          (ereport "54000" "number of array dimensions (~d) exceeds the maximum allowed (6)" rank))
        (unless (member (read-word t) '(0 1))
          (ereport "22P03" "invalid array flags"))
        (let ((received-oid (read-word))
              (expected-oid (type-oid element-type)))
          (when (and (< received-oid 10000) (< expected-oid 10000)
                     (/= received-oid expected-oid))
            (ereport "42804" "binary data has array element type ~d (~a) instead of expected ~d (~a)"
                     received-oid (sql-format-type received-oid -1)
                     expected-oid (sql-format-type expected-oid -1))))
        (let ((dimensions nil) (bounds nil) (count (if (zerop rank) 0 1)))
          (dotimes (axis rank)
            (push (read-word t) dimensions)
            (push (read-word t) bounds))
          (setf dimensions (nreverse dimensions)
                bounds (nreverse bounds))
          (dolist (dimension dimensions)
            (setf count (* count dimension))
            (when (or (minusp dimension) (> count +int4-max+))
              (ereport "54000" "array size exceeds the maximum allowed")))
          (when (> count (floor #x3fffffff 8))
            (ereport "54000" "array size exceeds the maximum allowed"))
          (loop for dimension in dimensions for bound in bounds
                when (> (+ dimension bound) +int4-max+)
                  do (ereport "54000" "array lower bound is too large: ~d" bound))
          ;; The array receiver validates its header before resolving the element codec.
          (when (eq element-type :aclitem)
            (report-missing-aclitem-binary-input))
          (let ((elements (make-array (min count 256) :adjustable t :fill-pointer 0)))
            (dotimes (index count)
              (let* ((length (read-word t))
                     (next (+ offset length)))
                (unless (and (>= length -1) (<= next end))
                  (ereport "22P03" "insufficient data left in message"))
                (vector-push-extend
                 (if (= length -1)
                     +null+
                     (let ((*extended-binary-array-element-number* (1+ index)))
                       (prog1 (extended-binary-input bytes element-type parameter-number offset next)
                         (setf offset next))))
                 elements)))
            (when (and catalog-vector-type
                       (or (/= rank 1) (zerop count) (not (eql (first bounds) 0))
                           (find +null+ elements :test #'eq)))
              (ereport "22P03" "invalid ~a data" (string-downcase catalog-vector-type)))
            (when (< offset end)
              (report-extended-binary-trailing-data parameter-number))
            (let ((values (coerce elements 'simple-vector)))
              (if (eq catalog-vector-type :oidvector)
                  (make-sql-oidvector values)
                  (make-sql-array :element-type-id element-type :elements values
                                  :dimensions (unless (zerop count) dimensions)
                                  :lower-bounds (unless (zerop count) bounds))))))))))

(defun extended-binary-inet-input (bytes parameter-number &optional (start 0) (end (length bytes)))
  "Read PostgreSQL network_recv's family, mask and address in wire order."
  (flet ((octet (index)
           (when (>= index (- end start))
             (ereport "08P01" "no data left in message"))
           (aref bytes (+ start index))))
    (let* ((size (case (octet 0)
                   (2 4)
                   (3 16)
                   (otherwise (ereport "22P03" "invalid address family in external \"inet\" value"))))
           (prefix (octet 1)))
      (when (> prefix (* size 8))
        (ereport "22P03" "invalid bits in external \"inet\" value"))
      (octet 2) ; The INET receiver ignores the CIDR flag.
      (unless (= (octet 3) size)
        (ereport "22P03" "invalid length in external \"inet\" value"))
      (let ((expected (+ 4 size)))
        (octet (1- expected))
        (when (> (- end start) expected)
          (report-extended-binary-trailing-data parameter-number))
        (make-sql-inet :address (subseq bytes (+ start 4) end) :prefix prefix)))))

(defun invalid-extended-utf8-input (bytes start end)
  "Report the first invalid UTF-8 sequence using PostgreSQL's byte spelling.
The decoder can report a position inside a multibyte character. The
logical-stream validator consumes bytes and permits NUL, so it cannot identify
the invalid span in a Bind field."
  (loop with offset = start
        with interrupt-at = (+ start 4096)
        while (< offset end)
        do (when (>= offset interrupt-at)
             (check-for-interrupts)
             (setf interrupt-at (+ offset 4096)))
           (let* ((lead (aref bytes offset))
                  (width (cond ((<= #xc0 lead #xdf) 2)
                               ((<= #xe0 lead #xef) 3)
                               ((<= #xf0 lead #xf7) 4)
                               (t 1)))
                  (next (+ offset width)))
             (unless (or (<= 1 lead #x7f)
                         (and (> width 1) (<= next end) (<= #xc2 lead #xf4)
                              (let ((second (aref bytes (1+ offset))))
                                (<= (case lead (#xe0 #xa0) (#xf0 #x90) (otherwise #x80))
                                    second
                                    (case lead (#xed #x9f) (#xf4 #x8f) (otherwise #xbf))))
                              (loop for index from (+ offset 2) below next
                                    always (<= #x80 (aref bytes index) #xbf))))
               (ereport "22021" "invalid byte sequence for encoding \"UTF8\": ~{0x~(~2,'0x~)~^ ~}"
                        (loop for index from offset below (min next end)
                              collect (aref bytes index))))
             (setf offset next)))
  (ereport "22021" "invalid UTF-8 in parameter"))

(defun decode-extended-parameter-text (bytes start end)
  "Decode the UTF-8 Bind field from START inclusive to END exclusive.
Reject malformed sequences and embedded NULs. Return an independent string
with compact storage for ASCII input."
  (let ((text (handler-case (bytes->string bytes :start start :end end :compact-ascii-p t)
                (sb-int:character-decoding-error ()
                  (invalid-extended-utf8-input bytes start end)))))
    (when (position (code-char 0) text)
      (invalid-extended-utf8-input bytes start end))
    text))

(defun extended-binary-input (bytes type parameter-number &optional (start 0 borrowed-p) (end (length bytes)))
  "Decode a binary Bind, COPY (no parameter number) or array field.
A supplied span is borrowed. Standalone fields read from the spool already
own their storage, so bytea can retain the complete field in that case."
  (declare (type fixnum start end))
  (let ((size (- end start)))
    (case type
      ((:int2 :int4 :int8)
       (check-extended-binary-exact-length size (sql-integer-byte-width type) parameter-number)
       (read-wire-integer bytes start type))
      (:float4
       (check-extended-binary-exact-length size 4 parameter-number)
       (sql-float-from-bits (bytes-to-u32 bytes start) type))
      ((:float8 :pg-lsn :oid8 :xid8)
       (check-extended-binary-exact-length size 8 parameter-number)
       (let ((bits (bytes-to-u64 bytes start)))
         (if (eq type :float8) (sql-float-from-bits bits type) bits)))
      ((:oid :xid :regclass :regtype :regnamespace :regcollation :regproc :regprocedure :regoperator)
       (check-extended-binary-exact-length size 4 parameter-number)
       (bytes-to-u32 bytes start))
      ((:bool :char)
       (check-extended-binary-exact-length size 1 parameter-number "no data left in message")
       (if (eq type :char) (aref bytes start) (not (zerop (aref bytes start)))))
      (:void
       (unless (zerop size)
         (report-extended-binary-trailing-data parameter-number))
       0)
      (:uuid
       (check-extended-binary-exact-length size +sql-uuid-size+ parameter-number)
       (sql-uuid-from-octets bytes start))
      ((:date :time :timetz :timestamp :timestamptz :interval)
       (extended-binary-temporal-input bytes type parameter-number start end))
      ((:int2vector :oidvector)
       (extended-binary-array-input bytes (sql-array-argument-element-type type) parameter-number
                                    :catalog-vector-type type :start start :end end))
      ((:bit :varbit) (extended-binary-bit-input bytes parameter-number start end))
      (:inet (extended-binary-inet-input bytes parameter-number start end))
      (:record (ereport "0A000" "input of anonymous composite types is not implemented"))
      (:bytea (if borrowed-p (subseq bytes start end) bytes))
      (:numeric (extended-binary-numeric-input bytes parameter-number start end))
      (otherwise
       (let ((element (sql-array-element-type type)))
         (when element
           (unless (extended-binary-format type)
             (ereport "0A000" "unsupported binary array element type"))
           (return-from extended-binary-input
             (extended-binary-array-input bytes element parameter-number :start start :end end))))
       (when (eq type :jsonb)
         (when (zerop size) (ereport "08P01" "insufficient data left in message"))
         (unless (= (aref bytes start) 1)
           (ereport "XX000" "unsupported jsonb version number ~d" (aref bytes start)))
         (incf start))
       (let ((text (decode-extended-parameter-text bytes start end)))
         (when (and (eq type :name) (>= size 64))
           (ereport "42622" "identifier too long"))
         (sql-cast-value text :text type -1))))))
