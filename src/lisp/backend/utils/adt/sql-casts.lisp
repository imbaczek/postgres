;;;; SQL runtime casts and text input/output.
(in-package #:pg.sql-runtime)

(defun sql-name-input (text &optional (max-bytes 63))
  "Clip TEXT at a UTF-8 boundary, defaulting to C namein's NAMEDATALEN-1 limit."
  (if (<= (length (string->bytes text)) max-bytes)
      text
      (subseq text 0
              (loop with bytes = 0
                    for index from 0 below (length text)
                    for width = (length (string->bytes (subseq text index (1+ index))))
                    when (> (+ bytes width) max-bytes) return index
                      do (incf bytes width)
                    finally (return (length text))))))

(defun sql-cast-allowed-p (source target)
  "Supported explicit casts from pg_cast and CoerceViaIO's string rules."
  (or (eq source target)
      (pg.sql-types::sql-routine-oid-alias-cast-p source target)
      (and (member source '(:bit :varbit)) (member target '(:bit :varbit)))
      (and (pg.sql-types::sql-oid-alias-type-p target) (member source '(:int2 :int4 :int8 :oid)))
      (and (pg.sql-types::sql-oid-alias-type-p source) (member target '(:int4 :int8 :oid)))
      (and (eq target :oid8) (member source '(:int2 :int4 :int8 :oid)))
      (and (eq source :oid8) (eq target :int8))
      (and (eq source :xid8) (eq target :xid))
      (and (eq source :jsonb)
           (member target '(:bool :numeric :int2 :int4 :int8 :float4 :float8)))
      (and (member source '(:json :jsonb)) (member target '(:json :jsonb)))
      (and (eq source :bytea) (member target '(:int2 :int4 :int8 :uuid)))
      (and (eq target :bytea) (member source '(:int2 :int4 :int8 :uuid)))
      (and (eq source :oidvector) (eq target :oid-array))
      (and (eq source :int2vector) (sql-array-element-type target)
           (sql-cast-allowed-p :int2 (sql-array-element-type target)))
      (and (sql-array-element-type source) (sql-array-element-type target)
           (sql-cast-allowed-p (sql-array-element-type source)
                               (sql-array-element-type target)))
      (member target '(:text :varchar :name))
      (member source '(:text :varchar :name))
      (and (member source '(:int2 :int4 :int8 :oid))
           (member target '(:int2 :int4 :int8 :oid)))
      (and (member source '(:int2 :int4 :int8 :numeric :float4 :float8))
           (member target '(:int2 :int4 :int8 :numeric :float4 :float8)))
      (and (member source '(:date :timestamp :timestamptz))
           (member target '(:date :timestamp :timestamptz)))
      (and (member source '(:timestamp :timestamptz :timetz :interval)) (eq target :time))
      (and (eq source :time) (member target '(:interval :timetz)))
      (and (eq source :timestamptz) (eq target :timetz))
      (and (eq source :bit) (member target '(:int4 :int8)))
      (and (eq target :bit) (member source '(:int4 :int8)))
      (and (eq source :numeric) (member target '(:int2 :int4 :int8)))
      (and (eq source :int4) (member target '(:bool :char)))
      (and (eq target :int4) (member source '(:bool :char)))))

(defun sql-cast-integer-input (text type)
  "Read signed integer input with C pg_strtoint's radix and underscore rules.
Diagnostics retain the original TEXT, including surrounding whitespace.  As in
numutils.c, accumulation can report range before later invalid syntax, while
syntax is checked before the final signed-width range check for TYPE."
  (let* ((input (string-trim (mapcar #'code-char '(9 10 11 12 13 32)) text))
         (size (length input)) (position 0) (sign 1) (radix 10)
         (prefixed nil) (digits 0) (number 0)
         (minimum (ecase type (:int2 -32768) (:int4 +int4-min+) (:int8 +int8-min+)))
         (maximum (ecase type (:int2 32767) (:int4 +int4-max+) (:int8 +int8-max+)))
         (type-name (ecase type (:int2 "smallint") (:int4 "integer") (:int8 "bigint"))))
    (labels ((invalid ()
               (ereport "22P02" "invalid input syntax for type ~a: \"~a\"" type-name text))
             (out-of-range ()
               (ereport "22003" "value \"~a\" is out of range for type ~a" text type-name))
             (digit-at (index)
               (when (< index size)
                 (let ((character (char input index)))
                   (when (< (char-code character) 128)
                     (digit-char-p character radix))))))
      (when (and (< position size) (find (char input position) "+-"))
        (when (char= (char input position) #\-) (setf sign -1))
        (incf position))
      (when (and (< (1+ position) size) (char= (char input position) #\0))
        (let ((base (case (char-downcase (char input (1+ position)))
                      (#\x 16) (#\o 8) (#\b 2))))
          (when base (setf radix base prefixed t) (incf position 2))))
      (loop while (< position size)
            for character = (char input position)
            for digit = (digit-at position)
            do (cond
                 (digit
                  (when (> number (floor (- minimum) radix))
                    (out-of-range))
                  (setf number (+ (* number radix) digit))
                  (incf digits))
                 ((char= character #\_)
                  (unless (and (or prefixed (plusp digits))
                               (digit-at (1+ position)))
                    (invalid)))
                 (t (invalid)))
               (incf position))
      (when (zerop digits) (invalid))
      (setf number (* sign number))
      (unless (<= minimum number maximum)
        (out-of-range))
      number)))

(defun sql-cast-boolean-input (text &key (trim-whitespace t))
  "Parse Boolean text. Relation options preserve edge whitespace, unlike SQL casts."
  (let* ((input (string-downcase
                 (if trim-whitespace
                     (string-trim (mapcar #'code-char '(9 10 11 12 13 32)) text)
                     text)))
         (yes (member input '("true" "tru" "tr" "t" "yes" "ye" "y" "on" "1") :test #'string=))
         (no (member input '("false" "fals" "fal" "fa" "f" "no" "n" "off" "of" "0") :test #'string=)))
    (unless (or yes no) (ereport "22P02" "invalid input syntax for type boolean: ~s" text))
    (not (null yes))))

(defun sql-char-input (text)
  "Internal char is one unsigned byte; preserve C charin's octal notation."
  (cond
    ((and (= 4 (length text)) (char= (char text 0) (code-char 92))
          (every (lambda (character) (digit-char-p character 8)) (subseq text 1)))
     (mod (parse-integer text :start 1 :radix 8) 256))
    ((zerop (length text)) 0)
    (t (aref (string->bytes text) 0))))

(defun sql-char-output (value)
  (cond ((zerop value) "")
        ((< value 128) (string (code-char value)))
        (t (concatenate 'string (string (code-char 92)) (format nil "~3,'0o" value)))))

(defun sql-int2vector-input (text)
  "Follow int2vectorin: decimal int16 values with a literal space after each."
  (let ((position 0) (size (length text)) (values nil))
    (labels ((digit-at (index)
               (and (< index size) (char<= #\0 (char text index) #\9)
                    (digit-char-p (char text index))))
             (invalid () (ereport "22P02" "invalid input syntax for smallint: ~s" text)))
      (loop
        (loop while (and (< position size)
                         (find (char text position) (mapcar #'code-char '(9 10 11 12 13 32))))
              do (incf position))
        (when (= position size) (return (coerce (nreverse values) 'vector)))
        (let ((sign 1) (number 0) (digits 0))
          (when (find (char text position) "+-")
            (when (char= (char text position) #\-) (setf sign -1))
            (incf position))
          (loop for digit = (digit-at position) while digit
                do (setf number (+ (* number 10) digit))
                   (incf position) (incf digits))
          (when (zerop digits) (invalid))
          (setf number (* sign number))
          (unless (<= -32768 number 32767) (ereport "22003" "smallint out of range"))
          (when (and (< position size) (not (char= (char text position) #\Space)))
            (invalid))
          (push number values))))))

(defun sql-inet-groups (text separator limit)
  (loop for start = 0 then (1+ end)
        for end = (position separator text :start start)
        for count from 1
        when (and end (= count limit)) do (throw 'invalid-inet nil)
        collect (subseq text start end)
        while end))

(defun sql-inet-number (text radix limit)
  (unless (plusp (length text))
    (throw 'invalid-inet nil))
  (loop with value = 0
        for character across text
        for digit = (and (< (char-code character) 128)
                         (digit-char-p character radix))
        unless digit do (throw 'invalid-inet nil)
        do (setf value (+ (* value radix) digit))
           (when (> value limit) (throw 'invalid-inet nil))
        finally (return value)))

(defun sql-inet-v4-address (text prefix)
  ;; C permits a final dot before the prefix or end of the input.
  (let* ((end (length text))
         (address-text (if (and (plusp end) (char= (char text (1- end)) #\.))
                           (subseq text 0 (1- end))
                           text))
         (groups (sql-inet-groups address-text #\. 4))
         (count (length groups)))
    (unless (<= (floor prefix 8) count 4)
      (throw 'invalid-inet nil))
    (let ((address (make-array 4 :element-type '(unsigned-byte 8)
                                :initial-element 0)))
      (loop for group in groups for index from 0
            do (setf (aref address index) (sql-inet-number group 10 255)))
      address)))

(defun sql-inet-v6-dotted-words (text explicit-prefix-p)
  "Read C getv4's embedded IPv4 syntax, including omitted trailing octets."
  (let ((groups (sql-inet-groups text #\. 4))
        (address (make-array 4 :element-type '(unsigned-byte 8)
                               :initial-element 0)))
    (loop for (group . tail) on groups for index from 0
          do (when (and (> (length group) 1) (char= (char group 0) #\0))
               (throw 'invalid-inet nil))
             ;; getv4 writes zero when a separator follows an empty octet.
             (unless (and (or tail explicit-prefix-p) (zerop (length group)))
               (setf (aref address index) (sql-inet-number group 10 255))))
    (loop for i from 0 below 4 by 2
          collect (+ (ash (aref address i) 8) (aref address (1+ i))))))

(defun sql-inet-v6-words (text dotted-tail-p explicit-prefix-p)
  (unless (zerop (length text))
    (loop for (group . tail) on (sql-inet-groups text #\: 8)
          if (and dotted-tail-p (null tail) (find #\. group))
            append (sql-inet-v6-dotted-words group explicit-prefix-p)
          else collect (if (<= (length group) 4)
                           (sql-inet-number group 16 65535)
                           (throw 'invalid-inet nil)))))

(defun sql-inet-v6-address (text explicit-prefix-p)
  (let* ((gap (search "::" text))
         (left (sql-inet-v6-words (subseq text 0 gap) (null gap) explicit-prefix-p))
         (right (when gap
                  (sql-inet-v6-words (subseq text (+ gap 2)) t explicit-prefix-p)))
         (missing (- 8 (length left) (length right))))
    (unless (if gap (plusp missing) (zerop missing))
      (throw 'invalid-inet nil))
    (let ((address (make-array 16 :element-type '(unsigned-byte 8)
                                 :initial-element 0)))
      (loop for word in left for i from 0 by 2
            do (setf (aref address i) (ldb (byte 8 8) word)
                     (aref address (1+ i)) (ldb (byte 8 0) word)))
      (loop for word in right for i from (- 16 (* 2 (length right))) by 2
            do (setf (aref address i) (ldb (byte 8 8) word)
                     (aref address (1+ i)) (ldb (byte 8 0) word)))
      address)))

(defun sql-inet-input (text)
  "Read PostgreSQL inet input, retaining host bits and the address prefix."
  (or (catch 'invalid-inet
        (let* ((slash (position #\/ text))
               (address-text (subseq text 0 slash))
               (ipv6-p (find #\: address-text))
               (width (if ipv6-p 128 32))
               (prefix-text (when slash (subseq text (1+ slash))))
               (prefix (if slash (sql-inet-number prefix-text 10 width) width)))
          (when (and ipv6-p slash (> (length prefix-text) 1)
                     (char= (char prefix-text 0) #\0))
            (throw 'invalid-inet nil))
          ;; C consumes a colon after a hextet even when the prefix starts next.
          (when (and ipv6-p slash (> slash 1)
                     (char= (char text (1- slash)) #\:)
                     (char/= (char text (- slash 2)) #\:)
                     (not (find #\. address-text)))
            (setf address-text (subseq address-text 0 (1- slash))))
          (make-sql-inet :address (if ipv6-p
                                      (sql-inet-v6-address address-text (not (null slash)))
                                      (sql-inet-v4-address address-text prefix))
                         :prefix prefix)))
      (ereport "22P02" "invalid input syntax for type inet: ~s" text)))

(defun sql-cast-string-value (value source target)
  (cond ((eq source :bool)
         (if (eq target :name) (if value "t" "f") (if value "true" "false")))
        ((and (eq source :inet) (member target '(:text :varchar)))
         (multiple-value-bind (address prefix) (sql-inet-parts value)
           (format nil "~a/~d" (authentication-peer-text address) prefix)))
        (t (value->text value source))))

(defun parse-wal-lsn (text)
  "Parse an LSN as two groups of one to eight ASCII hex digits, or return NIL."
  (let ((slash (position #\/ text)))
    (when (and slash (<= 1 slash 8) (<= 1 (- (length text) slash 1) 8)
               (loop for character across text for position from 0
                     always (or (= position slash)
                                (find character "0123456789abcdefABCDEF"))))
      (logior (ash (parse-integer text :end slash :radix 16) 32)
              (parse-integer text :start (1+ slash) :radix 16)))))

(defun sql-pg-lsn-input (text)
  (or (parse-wal-lsn text)
      (ereport "22P02" "invalid input syntax for type pg_lsn: ~s" text)))

(defun sql-oid-input (text &optional (type :oid) start)
  "Read an unsigned OID using C's base-zero rules.
When START is supplied, return the position after the integer as a second value."
  (labels ((space-p (character) (member (char-code character) '(9 10 11 12 13 32)))
           (ascii-digit (character radix)
             (and (< (char-code character) 128) (digit-char-p character radix))))
    (let* ((length (length text))
           (position (or (position-if-not #'space-p text :start (or start 0)) length))
           (sign 1) (radix 10) (digits 0) (value 0))
      (when (and (< position length) (find (char text position) "+-"))
        (when (char= (char text position) #\-) (setf sign -1))
        (incf position))
      (when (and (< position length) (char= (char text position) #\0))
        (setf radix 8)
        (when (< (+ position 2) length)
          (let ((prefix-radix (case (char text (1+ position))
                                ((#\x #\X) 16) ((#\b #\B) 2))))
            (when (and prefix-radix (ascii-digit (char text (+ position 2)) prefix-radix))
              (setf radix prefix-radix)
              (incf position 2)))))
      (loop while (< position length)
            for digit = (ascii-digit (char text position) radix)
            while digit
            do (when (> value (floor (- #xffffffffffffffff digit) radix))
                 (ereport "22003" "value ~s is out of range for type ~a" text (string-downcase type)))
               (setf value (+ (* value radix) digit))
               (incf position) (incf digits))
      (unless (and (plusp digits) (or start (every #'space-p (subseq text position))))
        (ereport "22P02" "invalid input syntax for type ~a: ~s" (string-downcase type) text))
      (let* ((converted (mod (* sign value) (ash 1 64)))
             (result (logand converted #xffffffff))
             (signed (if (>= result #x80000000) (- result (ash 1 32)) result)))
        (when (member type '(:oid8 :xid8)) (return-from sql-oid-input converted))
        (unless (or (= converted result) (= converted (mod signed (ash 1 64))))
          (ereport "22003" "value ~s is out of range for type ~a" text (string-downcase type)))
        (if start (values result position) result)))))

(defun sql-oidvector-input (text)
  "Read consecutive unsigned OID inputs using PostgreSQL's base-zero rules."
  (let ((position 0)
        (elements nil))
    (loop
      (setf position
            (position-if-not (lambda (character) (member (char-code character) '(9 10 11 12 13 32)))
                             text :start position))
      (unless position (return (pg::make-sql-oidvector (coerce (nreverse elements) 'vector))))
      (multiple-value-bind (value end) (sql-oid-input text :oid position)
        (push value elements)
        (setf position end)))))

(defun sql-oid8-input (text)
  "Read scalar oid8 text with the unsigned 64-bit input rules."
  (sql-oid-input text :oid8))

(defun sql-array-space-p (character)
  (and character (find (char-code character) '(9 10 11 12 13 32))))

(defun sql-text-array-element (text position)
  "ReadArrayToken's quoted/unquoted element rules, for one-dimensional text[]."
  (let* ((length (length text))
         (quoted (and (< position length) (char= (char text position) #\")))
         (escaped nil) (end 0)
         (buffer (make-array 0 :element-type 'character :adjustable t :fill-pointer 0)))
    (when quoted (incf position))
    (loop
      (when (>= position length) (ereport "22P02" "malformed array literal: ~s" text))
      (let ((character (char text position)))
        (cond
          ((char= character #\\)
           (setf escaped t)
           (incf position)
           (when (>= position length) (ereport "22P02" "malformed array literal: ~s" text))
           (vector-push-extend (char text position) buffer)
           (setf end (length buffer)))
          ((and quoted (char= character #\"))
           (return-from sql-text-array-element (values (coerce buffer 'simple-string) (1+ position))))
          ((and (not quoted) (find character ",}"))
           (when (zerop end) (ereport "22P02" "malformed array literal: ~s" text))
           (let ((value (subseq buffer 0 end)))
             (return-from sql-text-array-element
               (values (if (and (not escaped) (string-equal value "NULL")) +null+ value)
                       position))))
          ((and (not quoted) (find character "{\""))
           (ereport "22P02" "malformed array literal: ~s" text))
          (t
           (vector-push-extend character buffer)
           (unless (and (not quoted) (sql-array-space-p character)) (setf end (length buffer))))))
      (incf position))))

(defun sql-text-array-input (text)
  "Read the supported one-dimensional array type; reject unsupported dimensions."
  (let ((position 0) (length (length text)) (values nil))
    (labels ((skip-space ()
               (loop while (and (< position length) (sql-array-space-p (char text position)))
                     do (incf position)))
             (peek () (and (< position length) (char text position)))
             (fail () (ereport "22P02" "malformed array literal: ~s" text)))
      (skip-space)
      (when (eql (peek) #\[) (ereport "0A000" "explicit array dimensions are not supported"))
      (unless (eql (peek) #\{) (fail))
      (incf position)
      (skip-space)
      (unless (eql (peek) #\})
        (loop
          (when (eql (peek) #\{) (ereport "0A000" "multidimensional arrays are not supported"))
          (multiple-value-bind (value next) (sql-text-array-element text position)
            (push value values) (setf position next))
          (skip-space)
          (cond ((eql (peek) #\}) (return))
                ((eql (peek) #\,) (incf position) (skip-space))
                (t (fail)))))
      (incf position)
      (skip-space)
      (unless (= position length) (fail))
      (coerce (nreverse values) 'vector))))

(defun sql-array-input (text element-type &optional (typmod -1))
  "Read a rectangular array literal, retaining dimensions and lower bounds.
Convert each element using ELEMENT-TYPE and TYPMOD. Explicit bounds must
match the contents; empty arrays have no dimensions. At most six dimensions
are supported."
  (let ((position 0) (size (length text)) (bounds nil) (values nil) (item-count 0)
                     (stored-p (heap-varlena-array-element-type (sql-array-type element-type))))
    (labels ((space () (loop while (and (< position size) (sql-array-space-p (char text position)))
                             do (incf position)))
             (peek () (and (< position size) (char text position)))
             (fail () (ereport "22P02" "malformed array literal: ~s" text))
             (integer-part ()
               (let ((start position))
                 (when (member (peek) '(#\+ #\-)) (incf position))
                 (loop while (and (peek) (digit-char-p (peek))) do (incf position))
                 (or (ignore-errors (parse-integer text :start start :end position)) (fail))))
             (read-level (depth)
               (when (> depth 6)
                 (ereport "54000" "number of array dimensions exceeds the maximum allowed"))
               (unless (eql (peek) #\{) (fail))
               (incf position) (space)
               (when (eql (peek) #\}) (incf position) (return-from read-level nil))
               (let ((count 0) (child-shape nil) (nested (eql (peek) #\{)))
                 (loop
                   (if nested
                       (let ((shape (read-level (1+ depth))))
                         (when (and (plusp count) (not (equal shape child-shape))) (fail))
                         (setf child-shape shape))
                       (progn
                         (when (eql (peek) #\{) (fail))
                         (multiple-value-bind (value next) (sql-text-array-element text position)
                           (incf item-count)
                           (when (zerop (logand item-count 4095)) (check-for-interrupts))
                           (when (and stored-p (> item-count +max-varlena-array-elements+))
                             (ereport "54000" "array element count exceeds supported maximum"))
                           (push (sql-cast-value value :text element-type typmod) values)
                           (setf position next))))
                   (incf count) (space)
                   (cond ((eql (peek) #\}) (incf position) (return))
                         ((eql (peek) #\,) (incf position) (space))
                         (t (fail))))
                 (cons count child-shape))))
      (space)
      (loop while (eql (peek) #\[) do
        (incf position)
        (let ((first (integer-part)))
          (multiple-value-bind (lower upper)
              (if (eql (peek) #\:)
                  (progn (incf position) (values first (integer-part)))
                  (values 1 first))
            (unless (eql (peek) #\]) (fail)) (incf position) (space)
            (unless (and (<= +int4-min+ lower +int4-max+)
                         (<= +int4-min+ upper (1- +int4-max+))
                         (<= (1+ (- upper lower)) +int4-max+))
              (ereport "54000" "array dimensions exceed the maximum allowed"))
            (unless (<= lower upper) (ereport "2202E" "invalid array dimensions"))
            (push (cons lower upper) bounds)
            (when (> (length bounds) 6) (ereport "54000" "number of array dimensions exceeds the maximum allowed")))))
      (when bounds (unless (eql (peek) #\=) (fail)) (incf position))
      (space)
      (let* ((dimensions (read-level 1)) (declared (nreverse bounds)))
        (space) (unless (= position size) (fail))
        (when (> (length dimensions) 6)
          (ereport "54000" "number of array dimensions exceeds the maximum allowed"))
        (when (null values) (setf dimensions nil))
        (when declared
          (unless (equal dimensions (mapcar (lambda (bound) (1+ (- (cdr bound) (car bound)))) declared))
            (fail)))
        (make-sql-array :element-type-id element-type :elements (coerce (nreverse values) 'vector)
                        :dimensions dimensions
                        :lower-bounds (if declared (mapcar #'car declared)
                                          (make-list (length dimensions) :initial-element 1)))))))

(defun sql-session-date-order ()
  "Return the current DateStyle input field order."
  (let ((setting (if *backend* (sql-setting-value "datestyle") "ISO, MDY")))
    (cond ((search "DMY" setting :test #'char-equal) :dmy)
          ((search "YMD" setting :test #'char-equal) :ymd)
          (t :mdy))))

(defun sql-session-date-style ()
  "Return the output style selected by DateStyle."
  (let ((setting (if *backend* (sql-setting-value "datestyle") "ISO, MDY")))
    (cond ((search "German" setting :test #'char-equal) :german)
          ((search "Postgres" setting :test #'char-equal) :postgres)
          ((search "SQL" setting :test #'char-equal) :sql)
          (t :iso))))

(defun sql-session-timezone ()
  "Resolve the current backend's zone, defaulting to UTC outside a session."
  (sql-load-timezone (if *backend* (sql-setting-value "timezone") "UTC")))

(defun sql-session-unix-microseconds ()
  "Return the current transaction's start instant, or wall time outside a transaction."
  (or (and *backend* (backend-transaction-start-unix-microseconds *backend*))
      (multiple-value-bind (seconds micros) (sb-ext:get-time-of-day)
        (+ (* seconds 1000000) micros))))

(defun sql-session-local-microseconds ()
  (sql-current-local-microseconds (sql-session-timezone) (sql-session-unix-microseconds)))

(defun sql-bytea-input (text)
  "Decode hex or traditional escaped bytea input into fresh octets. Hex whitespace is accepted between byte pairs; escape input accepts doubled backslashes and three-digit octal bytes."
  (let* ((input (string->bytes text))
         (length (length input))
         (out (make-array 0 :element-type '(unsigned-byte 8)
                            :adjustable t :fill-pointer 0)))
    (labels ((digit (byte base)
               (digit-char-p (code-char byte) base))
             (put (byte) (vector-push-extend byte out)))
      (if (and (>= length 2) (= (aref input 0) 92) (= (aref input 1) 120))
          (loop with i = 2
                while (< i length)
                for byte = (aref input i)
                do (if (member byte '(32 9 10 13))
                       (incf i)
                       (let ((high (digit byte 16)))
                         (unless high (ereport "22023" "invalid hexadecimal digit"))
                         (incf i)
                         (when (= i length)
                           (ereport "22023" "invalid hexadecimal data: odd number of digits"))
                         (let ((low (digit (aref input i) 16)))
                           (unless low (ereport "22023" "invalid hexadecimal digit"))
                           (put (+ (* 16 high) low))
                           (incf i)))))
          (loop with i = 0
                while (< i length)
                for byte = (aref input i)
                do (cond
                     ((/= byte 92) (put byte) (incf i))
                     ((and (< (+ i 3) length)
                           (<= 48 (aref input (1+ i)) 51)
                           (<= 48 (aref input (+ i 2)) 55)
                           (<= 48 (aref input (+ i 3)) 55))
                      (put (+ (* 64 (- (aref input (1+ i)) 48))
                              (* 8 (- (aref input (+ i 2)) 48))
                              (- (aref input (+ i 3)) 48)))
                      (incf i 4))
                     ((and (< (1+ i) length) (= (aref input (1+ i)) 92))
                      (put 92) (incf i 2))
                     (t (ereport "22P02" "invalid input syntax for type bytea")))))
      (coerce out '(simple-array (unsigned-byte 8) (*))))))

(defun sql-bytea-concat-size (left-size right-size)
  "Check byteacat's varlena allocation size before constructing the result."
  (let ((allocation (+ left-size right-size 4)))
    (when (> allocation #x3fffffff)
      (ereport "XX000" "invalid memory alloc request size ~d" allocation))
    (- allocation 4)))

(defun sql-bytea-concat (left right)
  "Concatenate bytea values after enforcing PostgreSQL's allocation limit."
  (let* ((size (sql-bytea-concat-size (length left) (length right)))
         (result (make-array size :element-type '(unsigned-byte 8))))
    (replace result left)
    (replace result right :start1 (length left))
    result))

(defun fill-sql-bytea-hex-span (bytes start end result offset)
  "Encode byte pairs into an already allocated ASCII span."
  (declare (type (vector (unsigned-byte 8)) bytes)
           (type simple-base-string result)
           (type fixnum start end offset))
  (loop for index fixnum from start below end
        for position fixnum from offset by 2
        for byte = (aref bytes index)
        do (setf (schar result position)
                 (the base-char (char "0123456789abcdef" (ash byte -4)))
                 (schar result (the fixnum (1+ position)))
                 (the base-char (char "0123456789abcdef" (logand byte 15))))))

(defun write-sql-bytea-escape (stream bytes)
  "Write traditional bytea escape format in bounded ASCII blocks."
  (let* ((size (length bytes))
         (buffer (make-string (min 4096 (* 4 size)) :element-type 'base-char)))
    (loop for start from 0 below size by 1024
          for end = (min size (+ start 1024))
          do (let ((position 0))
               (declare (type fixnum position))
               (loop for index from start below end
                     for byte = (aref bytes index)
                     do (cond
                          ((= byte 92)
                           (setf (schar buffer position) #\\ (schar buffer (1+ position)) #\\)
                           (incf position 2))
                          ((or (< byte 32) (> byte 126))
                           (setf (schar buffer position) #\\
                                 (schar buffer (+ position 1)) (digit-char (ldb (byte 2 6) byte))
                                 (schar buffer (+ position 2)) (digit-char (ldb (byte 3 3) byte))
                                 (schar buffer (+ position 3)) (digit-char (ldb (byte 3 0) byte)))
                           (incf position 4))
                          (t
                           (setf (schar buffer position) (code-char byte))
                           (incf position))))
               (write-string buffer stream :end position)))))

(defun sql-bytea-output (bytes &optional (format "hex"))
  "Render BYTES in PostgreSQL's hex or traditional escape format."
  (check-type bytes (vector (unsigned-byte 8)))
  (if (string= format "escape")
      (with-output-to-string (stream)
        (write-sql-bytea-escape stream bytes))
      (let ((result (make-string (+ 2 (* 2 (length bytes))) :element-type 'base-char)))
        (setf (schar result 0) #\\ (schar result 1) #\x)
        (fill-sql-bytea-hex-span bytes 0 (length bytes) result 2)
        result)))

(defun sql-integer-byte-width (type)
  (ecase type (:int2 2) (:int4 4) (:int8 8)))

(defun sql-integer-to-bytea (value type &optional destination (start 0))
  "Encode a SQL integer in network byte order, optionally into DESTINATION at START."
  (let* ((size (sql-integer-byte-width type))
         (out (or destination (make-array size :element-type '(unsigned-byte 8)))))
    (declare (type (simple-array (unsigned-byte 8) (*)) out)
             (type fixnum start size))
    (dotimes (i size out)
      (setf (aref out (+ start i)) (ldb (byte 8 (* 8 (- size i 1))) value)))))

(defun sql-bytea-to-integer (value type)
  "Decode up to the target width in big-endian order, matching bytea_intN. Short inputs are zero-extended; only a full-width high bit makes the result negative. Longer inputs signal an out-of-range error."
  (let* ((size (sql-integer-byte-width type))
         (bits (* size 8)))
    (when (> (length value) size)
      (ereport "22003" "~a out of range"
               (ecase type (:int2 "smallint") (:int4 "integer") (:int8 "bigint"))))
    (let ((number (loop for byte across value for n = byte then (+ (ash n 8) byte)
                        finally (return (or n 0)))))
      (if (logbitp (1- bits) number) (- number (ash 1 bits)) number))))

(defun sql-cast-container-value (value source target typmod)
  "Handle supported JSON, bytea, and array casts and report whether one applied.
The second value distinguishes a valid NIL result from an unhandled cast."
  (values
   (block cast-result
     (when (and (eq source :jsonb)
                (member target '(:bool :numeric :int2 :int4 :int8 :float4 :float8)))
       (let ((scalar (sql-jsonb-value value)))
         (return-from cast-result
           (cond ((eq scalar :json-null) +null+)
                 ((and (eq target :bool) (member scalar '(:json-true :json-false)))
                  (eq scalar :json-true))
                 ((and (not (eq target :bool)) (sql-numeric-p scalar))
                  (sql-cast-value scalar :numeric target typmod))
                 (t (ereport "22023" "cannot cast jsonb ~a to type ~a"
                             (cond ((stringp scalar) "string")
                                   ((sql-numeric-p scalar) "numeric")
                                   ((member scalar '(:json-true :json-false)) "boolean")
                                   ((pg::jsonb-object-value-p scalar) "object")
                                   (t "array"))
                             (pg::sql-format-type-name target -1)))))))
     (when (eq target :jsonb)
       (return-from cast-result
         (if (eq source :jsonb) value (sql-jsonb-input (value->text value source)))))
     (when (eq target :json)
       (return-from cast-result
         (if (eq source :json) value (sql-json-input (value->text value source)))))
     (when (eq target :bytea)
       (return-from cast-result
         (cond ((eq source :bytea) value)
               ((eq source :uuid) (sql-uuid-to-bytea value))
               ((member source '(:int2 :int4 :int8)) (sql-integer-to-bytea value source))
               (t (sql-bytea-input (value->text value source))))))
     (when (and (eq source :bytea) (eq target :uuid))
       (return-from cast-result (sql-uuid-from-bytea value)))
     (when (and (eq source :bytea) (member target '(:int2 :int4 :int8)))
       (return-from cast-result (sql-bytea-to-integer value target)))
     (when (and (eq source :bytea) (member target '(:text :varchar :name)))
       (return-from cast-result
         (sql-cast-value (value->text value :bytea) :text target typmod)))
     (when (and (eq source :oidvector) (eq target :oid-array))
       (return-from cast-result
         (make-sql-array :element-type-id :oid :elements (sql-array-elements value)
                         :dimensions (sql-array-dimensions value)
                         :lower-bounds (sql-array-lower-bounds value))))
     ;; A directly cast ARRAY constructor has already been analyzed as int2[].
     ;; Keep its shape and nulls; a general array-to-int2vector cast is rejected
     ;; by analysis before this function is reached.
     (when (and (eq target :int2vector) (sql-array-p value))
       (return-from cast-result value))
     ;; A binary-compatible int2[] cast retains even a zero-length dimension.
     ;; Element conversion uses array mapping, which normalizes an empty result
     ;; to zero dimensions, as in the C array coercion path.
     (when (and (eq source :int2vector) (sql-array-p value) (sql-array-element-type target))
       (return-from cast-result
         (make-sql-array :element-type-id (sql-array-element-type target)
                         :elements (map 'vector (lambda (element)
                                                  (sql-cast-value element :int2 (sql-array-element-type target) typmod))
                                        (sql-array-elements value))
                         :dimensions (unless (and (zerop (length (sql-array-elements value)))
                                                  (not (eq (sql-array-element-type target) :int2)))
                                       (sql-array-dimensions value))
                         :lower-bounds (unless (and (zerop (length (sql-array-elements value)))
                                                    (not (eq (sql-array-element-type target) :int2)))
                                         (sql-array-lower-bounds value)))))
     (when (and (eq source :int2vector) (sql-array-element-type target))
       (return-from cast-result
         (make-sql-array :element-type-id (sql-array-element-type target)
                         :elements (map 'vector (lambda (element)
                                                  (sql-cast-value element :int2 (sql-array-element-type target) typmod)) value)
                         :dimensions (unless (and (zerop (length value))
                                                  (not (eq (sql-array-element-type target) :int2)))
                                       (list (length value)))
                         :lower-bounds (unless (and (zerop (length value))
                                                    (not (eq (sql-array-element-type target) :int2)))
                                         (list 0)))))
     (when (and (sql-array-p value) (eq source target) (minusp typmod))
       (return-from cast-result value))
     (when (sql-array-element-type target)
       (let ((element-type (sql-array-element-type target)))
         (return-from cast-result
           (if (sql-array-p value)
               (make-sql-array :element-type-id element-type
                               :elements (map 'vector (lambda (element)
                                                        (sql-cast-value element (sql-array-element-type source) element-type typmod))
                                              (sql-array-elements value))
                               :dimensions (unless (and (zerop (length (sql-array-elements value)))
                                                        (not (eq (sql-array-element-type source) element-type)))
                                             (sql-array-dimensions value))
                               :lower-bounds (unless (and (zerop (length (sql-array-elements value)))
                                                          (not (eq (sql-array-element-type source) element-type)))
                                               (sql-array-lower-bounds value)))
               (sql-array-input value element-type typmod)))))
     (return-from sql-cast-container-value (values nil nil)))
   t))

(defun sql-cast-temporal-value (value source target typmod interval-literal-p)
  "Convert supported temporal values and return whether a conversion applied.
The second value distinguishes a valid NIL result from an unhandled cast."
  (values
   (block cast-result
     (when (and (eq source :timestamptz) (member target '(:date :time :timestamp)))
       (setf value (sql-timezone-instant-to-local (sql-session-timezone) value))
       (when (and (eq target :timestamp)
                  (not (member value '(#x7fffffffffffffff -9223372036854775808)))
                  (not (<= -211813488000000000 value 9223371331199999999)))
         (ereport "22008" "timestamp out of range")))
     (when (and (eq target :date) (member source '(:timestamp :timestamptz)))
       (return-from cast-result (sql-timestamp-to-date value)))
     (when (eq target :interval)
       (return-from cast-result
         (sql-interval-adjust-typmod
          (if (member source '(:text :varchar :name))
              (sql-interval-input value (if interval-literal-p typmod -1))
              (if (eq source :time) (make-sql-interval 0 0 value) value))
          typmod)))
     (when (member target '(:timestamp :timestamptz))
       (return-from cast-result
         (if (member source '(:text :varchar :name))
             (sql-timestamp-input value typmod (eq target :timestamptz)
                                  #'sql-session-timezone (sql-session-date-order)
                                  #'sql-session-unix-microseconds)
             (let* ((local (if (eq source :date) (sql-date-to-timestamp value) value))
                    (timestamp (if (and (eq target :timestamptz) (member source '(:date :timestamp)))
                                   (sql-timezone-local-to-instant (sql-session-timezone) local)
                                   local)))
               (when (and (eq target :timestamptz) (member source '(:date :timestamp))
                          (not (member timestamp '(#x7fffffffffffffff -9223372036854775808)))
                          (not (<= -211813488000000000 timestamp 9223371331199999999)))
                 (ereport "22008" "timestamp out of range"))
               (if (member timestamp '(#x7fffffffffffffff -9223372036854775808)) timestamp
                   (sql-time-adjust-typmod timestamp typmod))))))
     (when (and (eq source :time) (eq target :timetz))
       (return-from cast-result
         (sql-timetz-input (sql-time-output value) typmod (sql-session-timezone)
                           nil (sql-session-unix-microseconds))))
     (when (and (eq source :timetz) (eq target :time))
       (return-from cast-result (sql-time-adjust-typmod (sql-timetz-microseconds value) typmod)))
     (when (and (eq source :timestamptz) (eq target :timetz))
       (when (member value '(#x7fffffffffffffff -9223372036854775808))
         (return-from cast-result +null+))
       (let ((local (sql-timezone-instant-to-local (sql-session-timezone) value)))
         (return-from cast-result
           (make-sql-timetz (sql-time-adjust-typmod (mod local +sql-microseconds-per-day+) typmod)
                            (truncate (- value local) 1000000)))))
     (when (eq target :timetz)
       (return-from cast-result
         (if (member source '(:text :varchar :name)) (sql-timetz-input value typmod #'sql-session-timezone
                                                                       (when *backend* (backend-transaction-start-unix *backend*))
                                                                       #'sql-session-unix-microseconds)
             (make-sql-timetz (sql-time-adjust-typmod (sql-timetz-microseconds value) typmod)
                              (sql-timetz-zone-west value)))))
     (when (eq target :time)
       (return-from cast-result
         (cond ((member source '(:text :varchar :name)) (sql-time-input value typmod #'sql-session-local-microseconds))
               ((member source '(:timestamp :timestamptz))
                (when (member value '(#x7fffffffffffffff -9223372036854775808))
                  (return-from cast-result +null+))
                (sql-time-adjust-typmod (mod value +sql-microseconds-per-day+) typmod))
               ((eq source :interval)
                 (when (pg::sql-interval-infinity-sign value)
                   (ereport "22008" "cannot convert infinite interval to time"))
                 (sql-time-adjust-typmod (mod (pg::sql-interval-microseconds value) +sql-microseconds-per-day+)
                                         typmod))
                (t (sql-time-adjust-typmod value typmod)))))
     (return-from sql-cast-temporal-value (values nil nil)))
   t))

(declaim (ftype (function (t) *) pg::sql-regtype-input pg::sql-regclass-input pg::sql-regnamespace-input))

(defun sql-cast-oid-alias (value source target)
  "Resolve catalog names through the alias input function or convert a numeric OID."
  (cond ((or (eq source target) (pg.sql-types::sql-routine-oid-alias-cast-p source target)) value)
        ((member source '(:text :varchar :name))
         (ecase target
           (:regtype (pg::sql-regtype-input value))
           (:regclass (pg::sql-regclass-input value))
           (:regnamespace (pg::sql-regnamespace-input value))
           (:regcollation (pg::sql-regcollation-input value))
           (:regproc (pg::sql-regproc-input value))
           (:regprocedure (pg::sql-regproc-input value t))
           (:regoperator (pg::sql-regoperator-input value))))
        (t (sql-cast-value value source :oid -1))))

(defun sql-cast-bit-string (value source target typmod)
  "Apply the fixed- or varying-length rules for bit-string casts."
  (ecase target
    (:varbit
     (let ((bits (case source
                   ((:bit :varbit) value)
                   ((:text :varchar :name) (sql-bit-input value))
                   (otherwise (ereport "42846" "cannot cast type ~a to bit varying" source)))))
       (if (and (plusp typmod) (> (length bits) typmod))
           (subseq bits 0 typmod)
           bits)))
    (:bit
     (cond ((member source '(:bit :varbit)) (sql-bit-resize value typmod))
           ((member source '(:int4 :int8)) (sql-integer-to-bit value typmod))
           ((member source '(:text :varchar :name))
            (sql-bit-resize (sql-bit-input value) typmod))
           (t (ereport "42846" "cannot cast type ~a to bit" source))))))

(declaim (inline check-sql-integer-width))

(defun check-sql-integer-width (value type)
  "Check a non-NULL integer result against the declared SQL width."
  (ecase type
    (:int2
     (unless (<= -32768 value 32767)
       (ereport "22003" "smallint out of range")))
    (:int4
     (unless (<= +int4-min+ value +int4-max+)
       (ereport "22003" "integer out of range")))
    (:int8
     (unless (<= +int8-min+ value +int8-max+)
       (ereport "22003" "bigint out of range"))))
  value)

(defun sql-cast-value (value source target typmod &optional interval-literal-p)
  (when (eq value +null+) (return-from sql-cast-value +null+))
  ;; Integer values are already in Lisp's common integer representation.
  ;; Same-type casts also check the width of arithmetic results.
  (when (member source '(:int2 :int4 :int8))
    (case target
      (:int2 (return-from sql-cast-value (check-sql-integer-width value :int2)))
      (:int4 (return-from sql-cast-value (check-sql-integer-width value :int4)))
      (:int8
       (return-from sql-cast-value
         (if (eq source :int8) (check-sql-integer-width value :int8) value)))))
  ;; Text and varchar share the same Lisp string representation.
  (when (and (stringp value) (member source '(:text :varchar)))
    (case target
      (:text (return-from sql-cast-value value))
      (:varchar (return-from sql-cast-value (sql-varchar-cast-value value typmod)))))
  (when (pg.sql-types::sql-oid-alias-type-p target)
    (return-from sql-cast-value (sql-cast-oid-alias value source target)))
  (when (and (pg.sql-types::sql-oid-alias-type-p source) (member target '(:int4 :int8 :oid)))
    (return-from sql-cast-value (sql-cast-value value :oid target -1)))
  (multiple-value-bind (result handled-p) (sql-cast-container-value value source target typmod)
    (when handled-p (return-from sql-cast-value result)))
  (when (member target '(:float4 :float8))
    (return-from sql-cast-value
      (cond ((member source '(:text :varchar :name)) (sql-float-input value target))
            ((sql-numeric-special-p value) (sql-float-input (sql-numeric-output value) target))
            (t (sql-float-from-number value target)))))
  (when (and (member source '(:float4 :float8)) (member target '(:int2 :int4 :int8)))
    (when (or (sb-ext:float-nan-p value) (sb-ext:float-infinity-p value))
      (ereport "22003" "~a out of range" (case target (:int2 "smallint") (:int8 "bigint") (t "integer"))))
    (return-from sql-cast-value (sql-cast-value (round value) :int8 target typmod)))
  (multiple-value-bind (result handled-p) (sql-cast-temporal-value value source target typmod interval-literal-p)
    (when handled-p (return-from sql-cast-value result)))
  (when (eq target :numeric)
    (return-from sql-cast-value
      (sql-numeric-apply-typmod
       (cond ((member source '(:text :varchar :name)) (sql-numeric-input value))
             ((member source '(:float4 :float8)) (sql-float-to-numeric value source))
             (t value))
       typmod)))
  (when (member target '(:bit :varbit))
    (return-from sql-cast-value (sql-cast-bit-string value source target typmod)))
  (when (and (eq source :bit) (member target '(:int4 :int8)))
    (return-from sql-cast-value (sql-bit-to-integer value (if (eq target :int4) 32 64))))
  ;; Numeric casts round before checking int2 range; float casts above round
  ;; through int8, while integer casts check their value directly.  Text uses
  ;; the int2 input function and its own syntax and range diagnostics.
  (when (eq target :int2)
    (when (member source '(:text :varchar :name))
      (return-from sql-cast-value (sql-cast-integer-input value :int2)))
    (let ((number (cond ((eq source :numeric)
                         (when (sql-numeric-special-p value)
                           (ereport "0A000" "cannot convert ~a to smallint"
                                    (if (eq value :numeric-nan) "NaN" "infinity")))
                         (sql-numeric-rounded-coefficient value 0))
                        (t value))))
      (return-from sql-cast-value (sql-cast-value number :int8 :int2 typmod))))
  (when (and (eq source :numeric) (member target '(:int4 :int8)))
    (when (sql-numeric-special-p value)
      (ereport "0A000" "cannot convert numeric special value to integer"))
    (setf value (sql-numeric-rounded-coefficient value 0))
    (unless (if (eq target :int4) (<= +int4-min+ value +int4-max+)
                (<= +int8-min+ value +int8-max+))
      (ereport "22003" "~a out of range" (if (eq target :int4) "integer" "bigint"))))
  (when (and (eq target :oid8) (member source '(:int2 :int4 :int8 :oid)))
    (return-from sql-cast-value (ldb (byte 64 0) value)))
  (when (and (eq source :oid8) (eq target :int8))
    (return-from sql-cast-value (- (logxor value #x8000000000000000) #x8000000000000000)))
  (when (eq source :int2) (setf source :int4))
  (cond
    ((member target '(:text :varchar :name))
     (let ((text (sql-cast-string-value value source target)))
       (cond ((eq target :name) (sql-name-input text))
             ((eq target :varchar) (sql-varchar-cast-value text typmod))
             (t text))))
    ((eq source target) value)
    ((and (eq source :xid8) (eq target :xid)) (ldb (byte 32 0) value))
    ((and (eq target :oid) (member source '(:int4 :int8)))
     (when (and (eq source :int8) (not (<= 0 value #xffffffff)))
       (ereport "22003" "OID out of range"))
     (logand value #xffffffff))
    ((member source '(:text :varchar :name))
     (case target
       ((:int4 :int8) (sql-cast-integer-input value target))
       (:bool (sql-cast-boolean-input value))
       (:aclitem (pg::sql-aclitem-input value))
       (:uuid (sql-uuid-input value))
       (:inet (sql-inet-input value))
       (:date (sql-date-input value nil (sql-session-date-order)
                              (floor (sql-session-local-microseconds) +sql-microseconds-per-day+)))
       (:numeric (sql-numeric-input value))
       (:char (sql-char-input value))
       (:int2vector (sql-int2vector-input value))
       (:oidvector (sql-oidvector-input value))
       (:text-array (sql-text-array-input value))
       (:cstring value)
       (:record (ereport "0A000" "input of anonymous composite types is not implemented"))
       (:oid (sql-oid-input value))
       (:xid (sql-oid-input value :xid))
       (:xid8 (sql-oid-input value :xid8))
       (:oid8 (sql-oid8-input value))
       (:pg-lsn (sql-pg-lsn-input value))
       (otherwise (ereport "0A000" "text input for ~a is not implemented" target))))
    ((eq target :bool) (not (zerop value)))
    ((eq source :bool) (if value 1 0))
    ((eq target :char)
     (unless (<= -128 value 127) (ereport "22003" "\"char\" out of range"))
     (mod value 256))
    ((eq source :char) (if (>= value 128) (- value 256) value))
    ((and (eq source :oid) (eq target :int4))
     (if (>= value #x80000000) (- value (ash 1 32)) value))
    ((eq target :int4) (sql-cast-value value :int4 :int4 typmod))
    (t value)))
