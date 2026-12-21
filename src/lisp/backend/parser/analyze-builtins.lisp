;;;; analyze-builtins.lisp -- Scalar builtin descriptors and their registry.

(in-package #:pg)

(defstruct scalar-builtin name argument-types result-type volatility strict-p evaluator
  implicit-arguments-p (defer-decorated-coercion-p t) omitted-defaults canonical-argument-types
  catalog-output-fields catalog-variadic-element-type rewind-file-grant)

(defun scalar-builtin-canonical-signature (builtin)
  "Return the registered types even if BUILTIN is a projected default candidate."
  (or (scalar-builtin-canonical-argument-types builtin)
      (scalar-builtin-argument-types builtin)))

(defun make-replay-control-builtin (name result-type)
  "Register the SQL signature and pass its name to the shared replay operation."
  (make-scalar-builtin :name name :result-type result-type :volatility :volatile
                       :strict-p t :evaluator (lambda () (physical-replay-pause-command name))))

(defun make-numeric-builtin (name argument-types result-type evaluator)
  "Register a strict immutable signature using the numeric diagnostic path."
  (make-scalar-builtin :name name :argument-types argument-types :result-type result-type
                       :volatility :immutable :strict-p t :evaluator evaluator
                       :implicit-arguments-p :numeric))

(defun make-numeric-arithmetic-builtin (name operator)
  (make-numeric-builtin name '(:numeric :numeric) :numeric
                        (lambda (left right)
                          (sql-numeric-arithmetic operator left right))))

(defun make-gcd-lcm-builtin (name type lcm-p)
  (make-numeric-builtin name (list type type) type
                        (if (eq type :numeric)
                            (lambda (left right) (sql-numeric-gcd-lcm left right lcm-p))
                            (lambda (left right) (sql-integer-gcd-lcm left right type lcm-p)))))

(defun make-float-trig-builtin (name &optional (arity 1))
  (make-numeric-builtin name (make-list arity :initial-element :float8) :float8
                        (lambda (x &optional y) (sql-float-trig name x y))))

(defun make-integer-bitwise-builtin (name type operator right-type)
  (make-numeric-builtin name (list type right-type) type
                        (lambda (left right) (sql-integer-bitwise operator left right type))))

(defun integer-catalog-builtins ()
  "Describe each integer-width helper using the shared operator implementations."
  (loop for (prefix type) in '(("int2" :int2) ("int4" :int4) ("int8" :int8))
        append
        (list (make-numeric-builtin (concatenate 'string prefix "abs") (list type) type
                                    (let ((width type))
                                      (lambda (value) (sql-integer-abs value width))))
              (make-numeric-builtin (concatenate 'string prefix "not") (list type) type 'lognot)
              (make-numeric-builtin (concatenate 'string prefix "mod") (list type type) type
                                    'sql-integer-mod)
              (make-integer-bitwise-builtin (concatenate 'string prefix "and") type "&" type)
              (make-integer-bitwise-builtin (concatenate 'string prefix "or") type "|" type)
              (make-integer-bitwise-builtin (concatenate 'string prefix "xor") type "#" type)
              (make-integer-bitwise-builtin (concatenate 'string prefix "shl") type "<<" :int4)
              (make-integer-bitwise-builtin (concatenate 'string prefix "shr") type ">>" :int4))))

(defun overloaded-math-builtins ()
  "Describe fixed math kernels selected by the numeric coercion rules."
  (append
   (loop for name in '("abs" "sign" "round" "trunc" "ceil" "ceiling" "floor")
         append
         (let ((function name))
           (list (make-numeric-builtin name '(:float8) :float8
                                       (lambda (value) (sql-float-basic-function function value)))
                 (make-numeric-builtin name '(:numeric) :numeric
                                       (lambda (value) (sql-numeric-basic-function function value))))))
   (loop for type in '(:int2 :int4 :int8)
         collect (let ((width type))
                   (make-numeric-builtin "abs" (list type) type
                                         (lambda (value) (sql-integer-abs value width)))))
   (list (make-numeric-builtin "abs" '(:float4) :float4
                               (lambda (value) (sql-float-basic-function "abs" value)))
         (make-numeric-builtin "round" '(:numeric :int4) :numeric
                               (lambda (value scale) (sql-numeric-round-or-trunc value scale t)))
         (make-numeric-builtin "trunc" '(:numeric :int4) :numeric
                               (lambda (value scale) (sql-numeric-round-or-trunc value scale nil)))
         (make-numeric-builtin "sqrt" '(:float8) :float8 'sql-float-sqrt)
         (make-numeric-builtin "sqrt" '(:numeric) :numeric 'sql-numeric-sqrt)
         (make-numeric-builtin "ln" '(:float8) :float8 'sql-float-ln)
         (make-numeric-builtin "ln" '(:numeric) :numeric 'sql-numeric-ln)
         (make-numeric-builtin "exp" '(:float8) :float8 'sql-float-exp)
         (make-numeric-builtin "exp" '(:numeric) :numeric 'sql-numeric-exp)
         (make-numeric-builtin "log" '(:numeric :numeric) :numeric 'sql-numeric-log))
   (loop for name in '("log" "log10")
         append (list (make-numeric-builtin name '(:float8) :float8 'sql-float-log10)
                      (make-numeric-builtin name '(:numeric) :numeric
                                            (lambda (value) (sql-numeric-log 10 value)))))
   (loop for name in '("pow" "power")
         append (list (make-numeric-builtin name '(:float8 :float8) :float8 'sql-float-power)
                      (make-numeric-builtin name '(:numeric :numeric) :numeric 'sql-numeric-power)))))

(defun make-json-conversion-builtin (name argument-types result-type evaluator)
  "Register a strict conversion whose evaluator also takes the analyzed input type."
  (make-scalar-builtin :name name :argument-types argument-types :result-type result-type
                       :volatility :stable :strict-p t :evaluator (cons :typed-first evaluator)))

(defun make-json-constructor-builtin (name argument-types result-type)
  "Register a non-strict constructor that needs its analyzed argument types and VARIADIC marker."
  (make-scalar-builtin :name name :argument-types argument-types :result-type result-type
                       :volatility :stable :evaluator '(:call eval-json-constructor analyze-variadic-any-call)))

(defun make-minmax-builtin (name better-p)
  "Register MinMaxExpr evaluation while keeping the syntax outside function lookup."
  (make-scalar-builtin :name name :argument-types '(:common-type) :result-type :common-type
                       :volatility :immutable :implicit-arguments-p :syntax-only
                       :evaluator (list :call (lambda (call arguments)
                                                (declare (ignore call))
                                                (sql-minmax better-p arguments)))))

(defun make-named-volatile-builtin (name parameters result-type evaluator)
  "Describe a strict volatile call and its named binding parameters."
  (make-scalar-builtin :name name :argument-types (mapcar #'second parameters) :result-type result-type
                       :volatility :volatile :strict-p t
                       :evaluator (list* :named evaluator parameters)))

(defun scalar-builtin-named-parameters (candidates)
  (let ((builtin (first candidates)))
    (when builtin
      (let ((evaluator (scalar-builtin-evaluator builtin)))
        (when (and (consp evaluator) (eq (car evaluator) :named))
          (cddr evaluator))))))

(defun sql-user-name-by-oid (oid)
  (let ((role (find oid (sql-visible-roles) :key #'pg-role-oid)))
    (if role (pg-role-name role) (format nil "unknown (OID=~d)" oid))))

(defparameter +sql-encoding-names+
  ;; Indices are PostgreSQL's pg_enc values. Slot 7 was MULE_INTERNAL.
  #("SQL_ASCII" "EUC_JP" "EUC_CN" "EUC_KR" "EUC_TW" "EUC_JIS_2004" "UTF8" ""
    "LATIN1" "LATIN2" "LATIN3" "LATIN4" "LATIN5" "LATIN6" "LATIN7" "LATIN8" "LATIN9" "LATIN10"
    "WIN1256" "WIN1258" "WIN866" "WIN874" "KOI8R" "WIN1251" "WIN1252"
    "ISO_8859_5" "ISO_8859_6" "ISO_8859_7" "ISO_8859_8"
    "WIN1250" "WIN1253" "WIN1254" "WIN1255" "WIN1257" "KOI8U"
    "SJIS" "BIG5" "GBK" "UHC" "GB18030" "JOHAB" "SHIFT_JIS_2004"))

(defparameter +sql-encoding-aliases+
  '(("WIN1258" "abc" "tcvn" "tcvn5712" "vscii" "win1258" "windows1258")
    ("WIN866" "alt" "win866" "windows866")
    ("BIG5" "big5" "win950" "windows950")
    ("EUC_CN" "euccn")
    ("EUC_JIS_2004" "eucjis2004")
    ("EUC_JP" "eucjp")
    ("EUC_KR" "euckr")
    ("EUC_TW" "euctw")
    ("GB18030" "gb18030")
    ("GBK" "gbk" "win936" "windows936")
    ("LATIN1" "iso88591" "latin1")
    ("LATIN6" "iso885910" "latin6")
    ("LATIN7" "iso885913" "latin7")
    ("LATIN8" "iso885914" "latin8")
    ("LATIN9" "iso885915" "latin9")
    ("LATIN10" "iso885916" "latin10")
    ("LATIN2" "iso88592" "latin2")
    ("LATIN3" "iso88593" "latin3")
    ("LATIN4" "iso88594" "latin4")
    ("ISO_8859_5" "iso88595")
    ("ISO_8859_6" "iso88596")
    ("ISO_8859_7" "iso88597")
    ("ISO_8859_8" "iso88598")
    ("LATIN5" "iso88599" "latin5")
    ("JOHAB" "johab")
    ("KOI8R" "koi8" "koi8r")
    ("KOI8U" "koi8u")
    ("SJIS" "mskanji" "shiftjis" "sjis" "win932" "windows932")
    ("SHIFT_JIS_2004" "shiftjis2004")
    ("SQL_ASCII" "sqlascii")
    ("UHC" "uhc" "win949" "windows949")
    ("UTF8" "unicode" "utf8")
    ("WIN1251" "win" "win1251" "windows1251")
    ("WIN1250" "win1250" "windows1250")
    ("WIN1252" "win1252" "windows1252")
    ("WIN1253" "win1253" "windows1253")
    ("WIN1254" "win1254" "windows1254")
    ("WIN1255" "win1255" "windows1255")
    ("WIN1256" "win1256" "windows1256")
    ("WIN1257" "win1257" "windows1257")
    ("WIN874" "win874" "windows874"))
  "Normalized SQL encoding aliases from PostgreSQL's encnames.c.")

(defun sql-encoding-id (name)
  "Map a normalized PostgreSQL encoding name or alias to its numeric ID."
  (let* ((key (string-downcase
               (remove-if-not (lambda (char)
                                (or (char<= #\a char #\z) (char<= #\A char #\Z)
                                    (char<= #\0 char #\9)))
                              name)))
         (entry (find-if (lambda (group) (member key (rest group) :test #'string=))
                         +sql-encoding-aliases+)))
    (or (when entry (position (first entry) +sql-encoding-names+ :test #'string=))
        -1)))

(defun sql-database-encoding-name ()
  "The only admitted database encoding is UTF-8."
  (sql-encoding-name 6))

(defun sql-encoding-name (encoding)
  (if (<= 0 encoding (1- (length +sql-encoding-names+)))
      (aref +sql-encoding-names+ encoding)
      ""))

(defun sql-integer-in-range (value base offset subtract-p less-p)
  "Compare against the mathematical frame bound, even outside the integer type."
  (when (minusp offset)
    (ereport "22013" "invalid preceding or following size in window function"))
  (let ((bound (if subtract-p (- base offset) (+ base offset))))
    (if less-p (<= value bound) (>= value bound))))

(defun sql-time-in-range (value base offset subtract-p less-p)
  "Use the non-wrapping window bound and ignore interval months and days."
  (sql-integer-in-range value base (sql-interval-microseconds offset) subtract-p less-p))

(defun sql-timetz-in-range (value base offset subtract-p less-p)
  "Compare a non-wrapping local bound with the base's original zone."
  (let ((microseconds (sql-interval-microseconds offset)))
    (when (minusp microseconds)
      (ereport "22013" "invalid preceding or following size in window function"))
    (let ((bound (+ (sql-timetz-microseconds base) (if subtract-p (- microseconds) microseconds))))
      (if (> bound +int8-max+)
          less-p
          (let ((comparison (sql-timetz-compare-wrapping
                             value (make-sql-timetz bound (sql-timetz-zone-west base)))))
            (if less-p (<= comparison 0) (>= comparison 0)))))))

(defun sql-interval-in-range (value base offset subtract-p less-p)
  "Compare an interval against a RANGE bound using the ordinary interval arithmetic."
  (when (minusp (sql-interval-comparison-value offset))
    (ereport "22013" "invalid preceding or following size in window function"))
  ;; C includes every value when opposite infinities make the bound indeterminate.
  (or (and (eql (sql-interval-infinity-sign offset) 1)
           (eql (sql-interval-infinity-sign base) (if subtract-p 1 -1)))
      (let ((comparison (compare-3way value (sql-interval-add base offset subtract-p))))
        (if less-p (<= comparison 0) (>= comparison 0)))))

(defun sql-timestamp-in-range (value base offset subtract-p less-p &optional zoned-p)
  "Apply a datetime RANGE offset using the ordinary timestamp interval arithmetic."
  (when (minusp (sql-interval-comparison-value offset))
    (ereport "22013" "invalid preceding or following size in window function"))
  (or (and (eql (sql-interval-infinity-sign offset) 1)
           (= base (if subtract-p +int8-max+ +int8-min+)))
      (let ((bound (if zoned-p
                       (sql-timestamptz-add-interval base offset subtract-p (sql-session-timezone))
                       (sql-timestamp-add-interval
                        base (if subtract-p
                                 (sql-interval-add (make-sql-interval 0 0 0) offset t)
                                 offset)
                        nil))))
        (if less-p (<= value bound) (>= value bound)))))

(defun sql-date-in-range (value base offset subtract-p less-p)
  "Promote both dates with checked casts before validating the interval offset."
  (sql-timestamp-in-range (sql-date-to-timestamp value) (sql-date-to-timestamp base)
                          offset subtract-p less-p))

(defun sql-btree-support-arguments (number left right)
  (ecase number
    (1 (list left right))
    (3 (list left left right :bool :bool))
    ((2 6) '(:internal))))

(defun sql-varlena-octet-length (value)
  "Read a scan-private size or count the octets of an ordinary SQL value."
  (typecase value
    (heap-inline-octet-count (heap-inline-octet-count-size value))
    (string (sql-text-octet-length value))
    (t (length value))))

(defun mixed-datetime-comparison-p (left right)
  (and right (not (eq left right))
       (member left '(:date :timestamp :timestamptz))
       (member right '(:date :timestamp :timestamptz))))

(defun btree-comparison-volatility (left right)
  (if (and (mixed-datetime-comparison-p left right)
           (or (eq left :timestamptz) (eq right :timestamptz)))
      :stable
      :immutable))

(defun sql-inet-hash-bytes (value)
  "Encode family, prefix and address, the payload hashed by C's hashinet."
  (multiple-value-bind (address prefix) (sql-inet-parts value)
    (let* ((size (length address))
           (bytes (make-array (+ 2 size) :element-type '(unsigned-byte 8))))
      (setf (aref bytes 0) (ecase size (4 2) (16 3))
            (aref bytes 1) prefix)
      (replace bytes address :start1 2))))

(defun sql-inet-set-masklen (value prefix)
  "Replace the network prefix without changing the address bits."
  (let* ((address (sql-inet-parts value))
         (width (* 8 (length address)))
         (bits (if (= prefix -1) width prefix)))
    (unless (<= 0 bits width)
      (ereport "22023" "invalid mask length: ~d" bits))
    (make-sql-inet :address (copy-seq address) :prefix bits)))

(defun sql-inet-mask (value operation)
  "Apply a network or host mask, preserving the original prefix for broadcast."
  (multiple-value-bind (address prefix) (sql-inet-parts value)
    (let ((result (make-array (length address) :element-type '(unsigned-byte 8))))
      (dotimes (index (length address))
        (let* ((bits (min 8 (max 0 (- prefix (* index 8)))))
               (host-mask (1- (ash 1 (- 8 bits)))))
          (setf (aref result index)
                (ecase operation
                  (:netmask (logxor #xff host-mask))
                  (:hostmask host-mask)
                  (:broadcast (logior (aref address index) host-mask))))))
      (make-sql-inet :address result
                     :prefix (if (eq operation :broadcast) prefix (* 8 (length address)))))))

(defun sql-overlaps-endpoints (less-p first-start first-end second-start second-end)
  "Compare two SQL periods with PostgreSQL's partial-NULL endpoint semantics."
  (when (eq first-start +null+) (rotatef first-start first-end))
  (when (eq second-start +null+) (rotatef second-start second-end))
  (when (or (eq first-start +null+) (eq second-start +null+))
    (return-from sql-overlaps-endpoints +null+))
  (when (and (not (eq first-end +null+)) (funcall less-p first-end first-start))
    (rotatef first-start first-end))
  (when (and (not (eq second-end +null+)) (funcall less-p second-end second-start))
    (rotatef second-start second-end))
  (when (funcall less-p second-start first-start)
    (rotatef first-start second-start)
    (rotatef first-end second-end))
  (cond ((eq first-end +null+) +null+)
        ((and (funcall less-p first-start second-start)
              (funcall less-p second-start first-end)) t)
        ((eq second-end +null+) +null+)
        (t (not (funcall less-p first-start second-start)))))

(defun sql-overlaps-linear (first-start first-end second-start second-end)
  (sql-overlaps-endpoints #'< first-start first-end second-start second-end))

(defun sql-overlaps-timetz (first-start first-end second-start second-end)
  (sql-overlaps-endpoints (lambda (left right) (minusp (sql-timetz-compare left right)))
                          first-start first-end second-start second-end))

(defparameter +sql-overlaps-endpoint-signatures+
  '((:time 1308 "overlaps_time" sql-overlaps-linear)
    (:timetz 1271 "overlaps_timetz" sql-overlaps-timetz)
    (:timestamp 2041 "overlaps_timestamp" sql-overlaps-linear)
    (:timestamptz 1304 "overlaps_timestamp" sql-overlaps-linear)))

(defparameter +sql-overlaps-duration-signatures+
  '((:timestamptz 1305 1306 1307)
    (:time 1309 1310 1311)
    (:timestamp 2042 2043 2044)))

(defun sql-overlaps-duration-arguments (type)
  "Return the input types in catalog order: both durations, right, then left."
  (list (list type :interval type :interval)
        (list type type type :interval)
        (list type :interval type type)))

(defun sql-overlaps-with-duration (call values)
  "Evaluate the catalog SQL wrappers using ordinary temporal addition."
  (destructuring-bind (first-start first-end second-start second-end) values
    (destructuring-bind (start-node first-end-node second-start-node second-end-node) (third call)
      (declare (ignore second-start-node))
      (let* ((type (expr-type start-node))
             (zone (when (eq type :timestamptz) (sql-session-timezone))))
        (flet ((endpoint (start end node)
                 (cond ((not (eq (expr-type node) :interval)) end)
                       ((or (eq start +null+) (eq end +null+)) +null+)
                       (t (sql-temporal-arithmetic "+" start end type :interval zone)))))
          (sql-overlaps-linear first-start (endpoint first-start first-end first-end-node)
                               second-start (endpoint second-start second-end second-end-node)))))))

(defparameter *scalar-builtin-descriptors*
  (let ((registry (make-hash-table :test #'equal)))
    (loop for (type) in +sql-overlaps-duration-signatures+
          do (dolist (arguments (sql-overlaps-duration-arguments type))
               (push (make-scalar-builtin :name "overlaps" :argument-types arguments
                                          :result-type :bool :strict-p nil
                                          :volatility (if (eq type :timestamptz) :stable :immutable)
                                          :implicit-arguments-p t
                                          :evaluator '(:call sql-overlaps-with-duration))
                     (gethash "overlaps" registry))))
    (dolist (signature +sql-overlaps-endpoint-signatures+)
      (destructuring-bind (type oid source evaluator) signature
        (declare (ignore oid source))
        (let ((builtin (make-scalar-builtin :name "overlaps"
                                            :argument-types (list type type type type)
                                            :result-type :bool :volatility :immutable :strict-p nil
                                            :implicit-arguments-p t :evaluator evaluator)))
          (push builtin (gethash "overlaps" registry)))))
    (dolist (builtin
             (list (make-scalar-builtin :name "int2_sum" :argument-types '(:int8 :int2)
                                        :result-type :int8 :volatility :immutable :strict-p nil
                                        :implicit-arguments-p t :evaluator 'sum-small-integer-transition)
                   (make-scalar-builtin :name "int4_sum" :argument-types '(:int8 :int4)
                                        :result-type :int8 :volatility :immutable :strict-p nil
                                        :implicit-arguments-p t :evaluator 'sum-small-integer-transition)
                   (make-scalar-builtin :name "pg_backend_pid" :result-type :int4
                                        :volatility :stable :strict-p t :evaluator 'sql-backend-pid)
                   (make-scalar-builtin :name "pg_current_xact_id" :result-type :xid8
                                        :volatility :stable :strict-p t :evaluator 'sql-current-xact-id)
                   (make-scalar-builtin :name "pg_current_xact_id_if_assigned" :result-type :xid8
                                        :volatility :stable :strict-p t
                                        :evaluator 'sql-current-xact-id-if-assigned)
                   (make-scalar-builtin :name "txid_current" :result-type :int8
                                        :volatility :stable :strict-p t :evaluator 'sql-txid-current)
                   (make-scalar-builtin :name "pg_is_in_recovery" :result-type :bool
                                        :volatility :volatile :strict-p t :evaluator 'recovery-in-progress-p)
                   (make-scalar-builtin :name "pg_last_wal_receive_lsn" :result-type :pg-lsn
                                        :volatility :volatile :strict-p t :evaluator 'sql-last-wal-receive-lsn)
                   (make-scalar-builtin :name "pg_last_wal_replay_lsn" :result-type :pg-lsn
                                        :volatility :volatile :strict-p t :evaluator 'sql-last-wal-replay-lsn)
                   (make-scalar-builtin :name "pg_current_wal_lsn" :result-type :pg-lsn
                                        :volatility :volatile :strict-p t :evaluator 'sql-current-wal-lsn)
                   (make-scalar-builtin :name "pg_current_wal_insert_lsn" :result-type :pg-lsn
                                        :volatility :volatile :strict-p t :evaluator 'sql-current-wal-insert-lsn)
                   (make-scalar-builtin :name "pg_current_wal_flush_lsn" :result-type :pg-lsn
                                        :volatility :volatile :strict-p t :evaluator 'sql-current-wal-flush-lsn)
                   (make-scalar-builtin :name "pg_last_xact_replay_timestamp" :result-type :timestamptz
                                        :volatility :volatile :strict-p t :evaluator 'sql-last-xact-replay-timestamp)
                   (make-scalar-builtin :name "pg_get_ruledef" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-rule-definition :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_ruledef" :argument-types '(:oid :bool)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-rule-definition :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_viewdef" :argument-types '(:text)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-view-definition)
                   (make-scalar-builtin :name "pg_get_viewdef" :argument-types '(:text :bool)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-view-definition)
                   (make-scalar-builtin :name "pg_get_viewdef" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-view-definition :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_viewdef" :argument-types '(:oid :bool)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-view-definition :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_viewdef" :argument-types '(:oid :int4)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-view-definition :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_postmaster_start_time" :result-type :timestamptz
                                        :volatility :stable :strict-p t :evaluator 'postmaster-start-timestamp)
                   (make-replay-control-builtin "pg_wal_replay_pause" :void)
                   (make-replay-control-builtin "pg_wal_replay_resume" :void)
                   (make-replay-control-builtin "pg_is_wal_replay_paused" :bool)
                   (make-replay-control-builtin "pg_get_wal_replay_pause_state" :text)
                   (make-numeric-builtin "pg_lsn" '(:numeric) :pg-lsn 'sql-numeric-to-pg-lsn)
                   (make-scalar-builtin :name "pg_lsn_mi" :argument-types '(:pg-lsn :pg-lsn)
                                        :result-type :numeric :volatility :immutable :strict-p t
                                        :evaluator 'sql-wal-lsn-diff)
                   (make-scalar-builtin :name "pg_lsn_pli" :argument-types '(:pg-lsn :numeric)
                                        :result-type :pg-lsn :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator (lambda (lsn amount) (sql-pg-lsn-offset "+" lsn amount)))
                   (make-scalar-builtin :name "numeric_pl_pg_lsn" :argument-types '(:numeric :pg-lsn)
                                        :result-type :pg-lsn :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator (lambda (amount lsn) (sql-pg-lsn-offset "+" lsn amount)))
                   (make-scalar-builtin :name "pg_lsn_mii" :argument-types '(:pg-lsn :numeric)
                                        :result-type :pg-lsn :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator (lambda (lsn amount) (sql-pg-lsn-offset "-" lsn amount)))
                   (make-scalar-builtin :name "pg_wal_lsn_diff" :argument-types '(:pg-lsn :pg-lsn)
                                        :result-type :numeric :volatility :immutable :strict-p t
                                        :evaluator 'sql-wal-lsn-diff :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "pg_walfile_name" :argument-types '(:pg-lsn)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-wal-filename :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "length" :argument-types '(:text)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'length :implicit-arguments-p t)
                   (make-scalar-builtin :name "length" :argument-types '(:bytea)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-varlena-octet-length)
                   (make-scalar-builtin :name "length" :argument-types '(:bit)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'length :implicit-arguments-p t)
                   (make-scalar-builtin :name "btequalimage" :argument-types '(:oid)
                                        :result-type :bool :volatility :immutable :strict-p t
                                        :evaluator 'sql-btree-equal-image-p :implicit-arguments-p t)
                   (make-scalar-builtin :name "bit_count" :argument-types '(:bit)
                                        :result-type :int8 :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (count #\1 value))
                                        :implicit-arguments-p t)
                   (make-scalar-builtin :name "bit_count" :argument-types '(:bytea)
                                        :result-type :int8 :volatility :immutable :strict-p t
                                        :evaluator (lambda (value)
                                                     (declare (type (vector (unsigned-byte 8)) value))
                                                     (loop for octet across value sum (logcount octet))))
                   (make-scalar-builtin :name "bit_length" :argument-types '(:bit)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'length :implicit-arguments-p t)
                   (make-scalar-builtin :name "bit_length" :argument-types '(:bytea)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator (lambda (value)
                                                     (sql-cast-value (* 8 (length value)) :int4 :int4 -1)))
                   (make-scalar-builtin :name "bit_length" :argument-types '(:text)
                                        :result-type :int4 :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator (lambda (value)
                                                     (sql-cast-value (* 8 (sql-text-octet-length value))
                                                                     :int4 :int4 -1)))
                   (make-scalar-builtin :name "uuid_hash" :argument-types '(:uuid)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-uuid-hash)
                   (make-scalar-builtin :name "uuid_hash_extended" :argument-types '(:uuid :int8)
                                        :result-type :int8 :volatility :immutable :strict-p t
                                        :evaluator 'sql-uuid-hash-extended :implicit-arguments-p t)
                   (make-scalar-builtin :name "octet_length" :argument-types '(:text)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-varlena-octet-length :implicit-arguments-p t)
                   (make-scalar-builtin :name "octet_length" :argument-types '(:bytea)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-varlena-octet-length)
                   (make-scalar-builtin :name "octet_length" :argument-types '(:bit)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (ceiling (length value) 8))
                                        :implicit-arguments-p t)
                   (make-scalar-builtin :name "char_length" :argument-types '(:text)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'length :implicit-arguments-p t)
                   (make-scalar-builtin :name "character_length" :argument-types '(:text)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'length :implicit-arguments-p t)
                   (make-scalar-builtin :name "similar_to_escape" :argument-types '(:text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-similar-regex-pattern :implicit-arguments-p t)
                   (make-scalar-builtin :name "similar_to_escape" :argument-types '(:text :text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-similar-regex-pattern :implicit-arguments-p t)
                   (make-scalar-builtin :name "like_escape" :argument-types '(:text :text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-like-escape :implicit-arguments-p t)
                   (make-scalar-builtin :name "like_escape" :argument-types '(:bytea :bytea)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-like-escape :implicit-arguments-p t)
                   (make-scalar-builtin :name "lower" :argument-types '(:text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-lower) :implicit-arguments-p t)
                   (make-scalar-builtin :name "upper" :argument-types '(:text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-upper) :implicit-arguments-p t)
                   (make-scalar-builtin :name "initcap" :argument-types '(:text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-initcap) :implicit-arguments-p t)
                   (make-scalar-builtin :name "current_setting" :argument-types '(:text)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-setting-value :implicit-arguments-p t)
                   (make-scalar-builtin :name "current_setting" :argument-types '(:text :bool)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-setting-value :implicit-arguments-p t)
                   (make-scalar-builtin :name "set_config" :argument-types '(:text :text :bool)
                                        :result-type :text :volatility :volatile
                                        :evaluator 'set-config-value :implicit-arguments-p t)
                   (make-scalar-builtin :name "nextval" :argument-types '(:text)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-nextval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "nextval" :argument-types '(:regclass)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-nextval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "currval" :argument-types '(:text)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-currval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "currval" :argument-types '(:regclass)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-currval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "setval" :argument-types '(:text :int8)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-setval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "setval" :argument-types '(:regclass :int8)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-setval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "setval" :argument-types '(:text :int8 :bool)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-setval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "setval" :argument-types '(:regclass :int8 :bool)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-setval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "pg_cancel_backend" :argument-types '(:int4)
                                        :result-type :bool :volatility :volatile :strict-p t
                                        :evaluator 'sql-cancel-backend :implicit-arguments-p :admin)
                   (make-scalar-builtin :name "pg_terminate_backend" :argument-types '(:int4 :int8)
                                        :result-type :bool :volatility :volatile :strict-p t
                                        :evaluator 'sql-terminate-backend :implicit-arguments-p :admin)
                   (make-named-volatile-builtin
                    "pg_create_physical_replication_slot"
                    '(("slot_name" :name :required) ("immediately_reserve" :bool nil) ("temporary" :bool nil))
                    '(:record . +physical-slot-create-result-fields+) 'sql-create-physical-slot)
                   (make-named-volatile-builtin
                    "pg_create_logical_replication_slot"
                    '(("slot_name" :name :required) ("plugin" :name :required)
                      ("temporary" :bool nil) ("twophase" :bool nil) ("failover" :bool nil))
                    '(:record . +physical-slot-create-result-fields+) 'sql-create-logical-slot)
                   (make-named-volatile-builtin
                    "pg_replication_slot_advance"
                    '(("slot_name" :name :required) ("upto_lsn" :pg-lsn :required))
                    '(:record . +physical-slot-advance-result-fields+) 'sql-advance-replication-slot)
                   (make-named-volatile-builtin
                    "pg_drop_replication_slot" '((nil :name :required)) :void 'sql-drop-replication-slot)
                   (make-scalar-builtin :name "pg_lisp_acquire_subscription" :argument-types '(:text)
                                        :result-type :bool :volatility :volatile :implicit-arguments-p :identity
                                        :evaluator 'logical-acquire-subscription-owner)
                   (make-scalar-builtin :name "pg_lisp_replica_identity_columns" :argument-types '(:any)
                                        :result-type :varchar :implicit-arguments-p :identity
                                        :evaluator 'sql-logical-replica-identity-columns)
                   (make-scalar-builtin :name "pg_lisp_publication_definition" :argument-types '(:any)
                                        :result-type :varchar :implicit-arguments-p :identity
                                        :evaluator 'sql-logical-publication-definition)
                   (make-scalar-builtin :name "pg_lisp_table_definition" :argument-types '(:any)
                                        :result-type :varchar :implicit-arguments-p :identity
                                        :evaluator 'sql-logical-table-definition)
                   (make-scalar-builtin :name "pg_lisp_sequence_state" :argument-types '(:any)
                                        :result-type :varchar :implicit-arguments-p :identity
                                        :evaluator 'sql-logical-sequence-state)
                   (make-scalar-builtin :name "pg_lisp_replication_bootstrap" :result-type :varchar
                                        :evaluator 'sql-logical-replication-bootstrap)
                   ;; The rewind evaluators check grants before honoring SQL NULL.
                   (make-scalar-builtin :name "pg_read_binary_file" :argument-types '(:text)
                                        :rewind-file-grant :read-binary-file
                                        :result-type :bytea :volatility :volatile :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil :evaluator 'sql-rewind-read-binary-file)
                   (make-scalar-builtin :name "pg_read_binary_file" :argument-types '(:text :int8 :int8 :bool)
                                        :rewind-file-grant :read-binary-file-range
                                        :result-type :bytea :volatility :volatile :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil :evaluator 'sql-rewind-read-binary-file)
                   (make-scalar-builtin :name "pg_read_binary_file" :argument-types '(:text :bool)
                                        :rewind-file-grant :read-binary-file-all-missing
                                        :result-type :bytea :volatility :volatile :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil :evaluator 'sql-rewind-read-binary-file-all-missing)
                   (make-scalar-builtin :name "pg_read_binary_file" :argument-types '(:text :int8 :int8)
                                        :rewind-file-grant :read-binary-file-off-len
                                        :result-type :bytea :volatility :volatile :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil :evaluator 'sql-rewind-read-binary-file-off-len)
                   (make-scalar-builtin :name "pg_stat_file" :argument-types '(:text :bool)
                                        :rewind-file-grant :stat-file
                                        :result-type '(:record . +rewind-stat-file-result-fields+)
                                        :volatility :volatile :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil :evaluator 'sql-rewind-stat-file)
                   (make-scalar-builtin :name "pg_ls_dir" :argument-types '(:text :bool :bool)
                                        :rewind-file-grant :ls-dir
                                        :result-type :text :volatility :volatile :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil
                                        :evaluator '(:iterator make-rewind-directory-result-iterator))
                   (make-scalar-builtin :name "pg_get_replication_slots" :result-type '(:record . +replication-slot-result-fields+)
                                        :volatility :stable :implicit-arguments-p :catalog-nullary
                                        :evaluator '(:iterator make-replication-slot-result-iterator))
                   (make-scalar-builtin :name "pg_get_publication_tables" :argument-types '(:text-array)
                                        :catalog-variadic-element-type :text
                                        :result-type '(:record . +publication-table-result-fields+) :volatility :stable :strict-p t
                                        :evaluator '(:iterator make-publication-table-result-iterator analyze-publication-table-call))
                   (make-scalar-builtin :name "pg_get_publication_tables" :argument-types '(:text-array :oid)
                                        :implicit-arguments-p t
                                        :result-type '(:record . +publication-table-result-fields+) :volatility :stable :strict-p t
                                        :evaluator '(:iterator make-publication-table-result-iterator))
                   (make-scalar-builtin :name "pg_stat_get_wal_senders" :result-type '(:record . +wal-sender-result-fields+)
                                        :volatility :stable :evaluator '(:iterator make-wal-sender-result-iterator))
                   (make-scalar-builtin :name "hash_aclitem" :argument-types '(:aclitem)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-aclitem-hash)
                   (make-scalar-builtin :name "hash_aclitem_extended" :argument-types '(:aclitem :int8)
                                        :result-type :int8 :volatility :immutable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-aclitem-hash-extended)
                   (make-scalar-builtin :name "aclinsert" :argument-types '(:aclitem-array :aclitem)
                                        :result-type :aclitem-array :volatility :immutable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-acl-insert)
                   (make-scalar-builtin :name "aclremove" :argument-types '(:aclitem-array :aclitem)
                                        :result-type :aclitem-array :volatility :immutable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-acl-remove)
                   (make-scalar-builtin :name "aclcontains" :argument-types '(:aclitem-array :aclitem)
                                        :result-type :bool :volatility :immutable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-acl-contains-p)
                   (make-scalar-builtin :name "aclitemeq" :argument-types '(:aclitem :aclitem)
                                        :result-type :bool :volatility :immutable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-aclitem-equal-p)
                   (make-scalar-builtin :name "makeaclitem" :argument-types '(:oid :oid :text :bool)
                                        :result-type :aclitem :volatility :immutable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-makeaclitem)
                   (make-scalar-builtin :name "acldefault" :argument-types '(:char :oid)
                                        :result-type :aclitem-array :volatility :immutable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-acldefault)
                   (make-scalar-builtin :name "aclexplode" :argument-types '(:aclitem-array)
                                        :result-type '(:record . +aclexplode-result-fields+)
                                        :volatility :stable :strict-p t :implicit-arguments-p t
                                        :evaluator '(:iterator make-aclexplode-iterator))
                   (make-scalar-builtin :name "pg_stat_get_activity" :argument-types '(:int4) :result-type '(:record . +activity-result-fields+)
                                        :volatility :stable :implicit-arguments-p t
                                        :evaluator '(:iterator make-activity-result-iterator))
                   (make-scalar-builtin :name "pg_stat_statements" :argument-types '(:bool)
                                        :result-type '(:record . +statement-statistics-result-fields+)
                                        :volatility :volatile :strict-p t
                                        :evaluator '(:iterator make-statement-statistics-result-iterator))
                   (make-scalar-builtin :name "pg_stat_statements_info"
                                        :result-type '(:record . +statement-statistics-info-fields+)
                                        :volatility :volatile
                                        :evaluator '(:iterator make-statement-statistics-info-iterator))
                   (make-named-volatile-builtin
                    "pg_stat_statements_reset"
                    '(("userid" :oid 0) ("dbid" :oid 0) ("queryid" :int8 0) ("minmax_only" :bool nil))
                    :timestamptz 'sql-statement-statistics-reset)
                   (make-scalar-builtin :name "pg_stat_get_wal_receiver" :result-type '(:record . +wal-receiver-result-fields+)
                                        :volatility :stable :evaluator 'wal-receiver-result)
                   (make-scalar-builtin :name "pg_control_checkpoint" :result-type '(:record . +control-checkpoint-result-fields+)
                                        :volatility :volatile :strict-p t
                                        :evaluator 'native-control-checkpoint-result)
                   (make-named-volatile-builtin
                    "pg_promote" '(("wait" :bool t) ("wait_seconds" :int4 60)) :bool 'pg-promote)
                   (make-scalar-builtin :name "pg_reload_conf" :result-type :bool
                                        :volatility :volatile :strict-p t :evaluator 'admin-request-reload)
                   (make-scalar-builtin :name "pg_reload_code" :result-type :bool
                                        :volatility :volatile :strict-p t :evaluator 'admin-request-reload)
                   (make-scalar-builtin :name "pg_get_replica_identity_index" :argument-types '(:regclass)
                                        :result-type :regclass :volatility :stable :strict-p t
                                        :evaluator 'sql-replica-identity-index :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "pg_get_expr" :argument-types '(:pg-node-tree :oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-catalog-expression :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "version" :result-type :text
                                        :volatility :stable :strict-p t :evaluator 'sql-version)
                   (make-scalar-builtin :name "pg_collation_for" :argument-types '(:any)
                                        :result-type :text :volatility :stable
                                        :evaluator '(:call eval-sql-pg-collation-for)
                                        :implicit-arguments-p :identity)
                   (make-scalar-builtin :name "pg_typeof" :argument-types '(:any)
                                        :result-type :regtype :volatility :stable
                                        :evaluator '(:call eval-sql-pg-typeof) :implicit-arguments-p :identity)
                   (make-scalar-builtin :name "pg_lisp_runtime" :result-type :text
                                        :volatility :stable :strict-p t :evaluator 'sql-lisp-runtime)
                   (make-scalar-builtin :name "pg_lisp_transactional_ddl_supported" :result-type :bool
                                        :volatility :stable :strict-p t
                                        :evaluator 'sql-logical-transactional-ddl-supported)
                   ;; Keep the native cluster identity's planner classification open.
                   (make-scalar-builtin :name "pg_lisp_cluster_identity" :result-type :varchar
                                        :strict-p t :evaluator 'sql-cluster-identity)
                   (make-scalar-builtin :name "pg_export_snapshot" :result-type :text
                                        :volatility :volatile :strict-p t :evaluator 'export-transaction-snapshot)
                   (make-scalar-builtin :name "current_database" :result-type :name
                                        :volatility :stable :strict-p t :evaluator 'sql-current-database)
                   (make-scalar-builtin :name "current_catalog" :result-type :name
                                        :volatility :stable :strict-p t :evaluator 'sql-current-database)
                   (make-scalar-builtin :name "current_schema" :result-type :name
                                        :volatility :stable :strict-p t :evaluator 'current-schema-name)
                   (make-scalar-builtin :name "current_schemas" :argument-types '(:bool)
                                        :result-type :name-array :volatility :stable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-current-schemas)
                   (make-scalar-builtin :name "current_role" :result-type :name
                                        :volatility :stable :strict-p t :evaluator 'current-user-name)
                   (make-scalar-builtin :name "current_user" :result-type :name
                                        :volatility :stable :strict-p t :evaluator 'current-user-name)
                   (make-scalar-builtin :name "system_user" :result-type :text
                                        :volatility :stable :strict-p t :evaluator 'sql-system-user)
                   (make-scalar-builtin :name "session_user" :result-type :name
                                        :volatility :stable :strict-p t :evaluator 'current-user-name)
                   (make-scalar-builtin :name "user" :result-type :name
                                        :volatility :stable :strict-p t :evaluator 'current-user-name)
                   (make-scalar-builtin :name "chr" :argument-types '(:int4) :result-type :text
                                        :volatility :immutable :strict-p t :evaluator 'sql-chr
                                        :implicit-arguments-p t)
                   (make-scalar-builtin :name "left" :argument-types '(:text :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-text-left :implicit-arguments-p t)
                   (make-scalar-builtin :name "right" :argument-types '(:text :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-text-right :implicit-arguments-p t)
                   (make-scalar-builtin :name "substr" :argument-types '(:text :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substr" :argument-types '(:text :int4 :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substr" :argument-types '(:bytea :int4)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substr" :argument-types '(:bytea :int4 :int4)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:text :text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-regex-substring) :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:text :text :text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-similar-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:text :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:text :int4 :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:bytea :int4)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:bytea :int4 :int4)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:bit :int4)
                                        :result-type :bit :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:bit :int4 :int4)
                                        :result-type :bit :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "ltrim" :argument-types '(:text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-trim-leading :implicit-arguments-p t)
                   (make-scalar-builtin :name "ltrim" :argument-types '(:text :text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-trim-leading :implicit-arguments-p t)
                   (make-scalar-builtin :name "ltrim" :argument-types '(:bytea :bytea)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-trim-leading :implicit-arguments-p t)
                   (make-scalar-builtin :name "rtrim" :argument-types '(:text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-trim-trailing :implicit-arguments-p t)
                   (make-scalar-builtin :name "rtrim" :argument-types '(:text :text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-trim-trailing :implicit-arguments-p t)
                   (make-scalar-builtin :name "rtrim" :argument-types '(:bytea :bytea)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-trim-trailing :implicit-arguments-p t)
                   (make-scalar-builtin :name "timezone" :argument-types '(:text :timestamp)
                                        :result-type :timestamptz :strict-p t :volatility :immutable
                                        :evaluator '(:call eval-sql-timezone) :implicit-arguments-p t)
                   (make-scalar-builtin :name "timezone" :argument-types '(:interval :timestamp)
                                        :result-type :timestamptz :strict-p t :volatility :immutable
                                        :evaluator '(:call eval-sql-timezone) :implicit-arguments-p t)
                   (make-scalar-builtin :name "timezone" :argument-types '(:text :timestamptz)
                                        :result-type :timestamp :strict-p t :volatility :immutable
                                        :evaluator '(:call eval-sql-timezone) :implicit-arguments-p t)
                   (make-scalar-builtin :name "timezone" :argument-types '(:interval :timestamptz)
                                        :result-type :timestamp :strict-p t :volatility :immutable
                                        :evaluator '(:call eval-sql-timezone) :implicit-arguments-p t)
                   (make-scalar-builtin :name "timezone" :argument-types '(:text :timetz)
                                        :result-type :timetz :strict-p t :volatility :stable
                                        :evaluator '(:call eval-sql-timezone) :implicit-arguments-p t)
                   (make-scalar-builtin :name "timezone" :argument-types '(:interval :timetz)
                                        :result-type :timetz :strict-p t :volatility :immutable
                                        :evaluator '(:call eval-sql-timezone) :implicit-arguments-p t)
                   (make-scalar-builtin :name "timezone" :argument-types '(:timestamp)
                                        :result-type :timestamptz :strict-p t :volatility :stable
                                        :evaluator '(:call eval-sql-timezone) :implicit-arguments-p t)
                   (make-scalar-builtin :name "timezone" :argument-types '(:timestamptz)
                                        :result-type :timestamp :strict-p t :volatility :stable
                                        :evaluator '(:call eval-sql-timezone) :implicit-arguments-p t)
                   (make-scalar-builtin :name "timezone" :argument-types '(:timetz)
                                        :result-type :timetz :strict-p t :volatility :stable
                                        :evaluator '(:call eval-sql-timezone) :implicit-arguments-p t)
                   (make-scalar-builtin :name "extract" :argument-types '(:text :time)
                                        :result-type :numeric :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-extract) :implicit-arguments-p t)
                   (make-scalar-builtin :name "extract" :argument-types '(:text :timetz)
                                        :result-type :numeric :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-extract) :implicit-arguments-p t)
                   (make-scalar-builtin :name "extract" :argument-types '(:text :timestamp)
                                        :result-type :numeric :strict-p t :volatility :immutable
                                        :evaluator '(:call eval-sql-extract) :implicit-arguments-p t)
                   (make-scalar-builtin :name "extract" :argument-types '(:text :timestamptz)
                                        :result-type :numeric :strict-p t :volatility :stable
                                        :evaluator '(:call eval-sql-extract) :implicit-arguments-p t)
                   (make-scalar-builtin :name "extract" :argument-types '(:text :interval)
                                        :result-type :numeric :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-extract) :implicit-arguments-p t)
                   (make-scalar-builtin :name "extract" :argument-types '(:text :date)
                                        :result-type :numeric :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-extract) :implicit-arguments-p t)
                   (make-scalar-builtin :name "normalize" :argument-types '(:text :text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-unicode-normalize :implicit-arguments-p t)
                   (make-scalar-builtin :name "is_normalized" :argument-types '(:text :text)
                                        :result-type :bool :volatility :immutable :strict-p t
                                        :evaluator 'sql-unicode-normalized-p :implicit-arguments-p t)
                   (make-scalar-builtin :name "btrim" :argument-types '(:text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-trim-both :implicit-arguments-p t)
                   (make-scalar-builtin :name "btrim" :argument-types '(:text :text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-trim-both :implicit-arguments-p t)
                   (make-scalar-builtin :name "btrim" :argument-types '(:bytea :bytea)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-trim-both :implicit-arguments-p t)
                   (make-scalar-builtin :name "position" :argument-types '(:text :text)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-text-position) :implicit-arguments-p t)
                   (make-scalar-builtin :name "strpos" :argument-types '(:text :text)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-text-position) :implicit-arguments-p t)
                   (make-scalar-builtin :name "regexp_like" :argument-types '(:text :text)
                                        :result-type :bool :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-regexp-like) :implicit-arguments-p t)
                   (make-scalar-builtin :name "regexp_like" :argument-types '(:text :text :text)
                                        :result-type :bool :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-regexp-like) :implicit-arguments-p t)
                   (make-scalar-builtin :name "starts_with" :argument-types '(:text :text)
                                        :result-type :bool :volatility :immutable :strict-p t
                                        :evaluator '(:call eval-sql-starts-with) :implicit-arguments-p t)
                   (make-scalar-builtin :name "position" :argument-types '(:bytea :bytea)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-position :implicit-arguments-p t)
                   (make-scalar-builtin :name "position" :argument-types '(:bit :bit)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-bit-position :implicit-arguments-p t)
                   (make-scalar-builtin :name "overlay" :argument-types '(:text :text :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-overlay :implicit-arguments-p t)
                   (make-scalar-builtin :name "overlay" :argument-types '(:text :text :int4 :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-overlay :implicit-arguments-p t)
                   (make-scalar-builtin :name "overlay" :argument-types '(:bytea :bytea :int4)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-overlay :implicit-arguments-p t)
                   (make-scalar-builtin :name "overlay" :argument-types '(:bytea :bytea :int4 :int4)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-overlay :implicit-arguments-p t)
                   (make-scalar-builtin :name "overlay" :argument-types '(:bit :bit :int4)
                                        :result-type :bit :volatility :immutable :strict-p t
                                        :evaluator 'sql-bit-overlay :implicit-arguments-p t)
                   (make-scalar-builtin :name "overlay" :argument-types '(:bit :bit :int4 :int4)
                                        :result-type :bit :volatility :immutable :strict-p t
                                        :evaluator 'sql-bit-overlay :implicit-arguments-p t)
                   (make-numeric-builtin "dsqrt" '(:float8) :float8 'sql-float-sqrt)
                   (make-numeric-builtin "dexp" '(:float8) :float8 'sql-float-exp)
                   (make-numeric-builtin "dlog1" '(:float8) :float8 'sql-float-ln)
                   (make-numeric-builtin "dlog10" '(:float8) :float8 'sql-float-log10)
                   (make-numeric-builtin "float4abs" '(:float4) :float4
                                         (lambda (value) (sql-float-basic-function "abs" value)))
                   (make-numeric-builtin "float8abs" '(:float8) :float8
                                         (lambda (value) (sql-float-basic-function "abs" value)))
                   (make-numeric-builtin "dround" '(:float8) :float8
                                         (lambda (value) (sql-float-basic-function "round" value)))
                   (make-numeric-builtin "dtrunc" '(:float8) :float8
                                         (lambda (value) (sql-float-basic-function "trunc" value)))
                   (make-numeric-builtin "dpow" '(:float8 :float8) :float8 'sql-float-power)
                   (make-numeric-builtin "numeric_abs" '(:numeric) :numeric
                                         (lambda (value) (sql-numeric-basic-function "abs" value)))
                   (make-numeric-builtin "numeric_sqrt" '(:numeric) :numeric 'sql-numeric-sqrt)
                   (make-numeric-builtin "numeric_exp" '(:numeric) :numeric 'sql-numeric-exp)
                   (make-numeric-builtin "numeric_ln" '(:numeric) :numeric 'sql-numeric-ln)
                   (make-numeric-builtin "numeric_log" '(:numeric :numeric) :numeric 'sql-numeric-log)
                   (make-numeric-builtin "width_bucket" '(:anycompatible :anycompatiblearray)
                                         :int4 'sql-width-bucket-array)
                   (make-numeric-builtin "width_bucket" '(:float8 :float8 :float8 :int4)
                                         :int4 'sql-width-bucket-range)
                   (make-numeric-builtin "width_bucket" '(:numeric :numeric :numeric :int4)
                                         :int4 'sql-width-bucket-range)
                   (make-numeric-builtin "numeric_power" '(:numeric :numeric) :numeric 'sql-numeric-power)
                   (make-numeric-builtin "pi" nil :float8 (lambda () pi))
                   (make-float-trig-builtin "cbrt")
                   (make-float-trig-builtin "dcbrt")
                   (make-float-trig-builtin "degrees")
                   (make-float-trig-builtin "radians")
                   (make-float-trig-builtin "sin")
                   (make-float-trig-builtin "cos")
                   (make-float-trig-builtin "tan")
                   (make-float-trig-builtin "cot")
                   (make-float-trig-builtin "asin")
                   (make-float-trig-builtin "acos")
                   (make-float-trig-builtin "atan")
                   (make-float-trig-builtin "atan2" 2)
                   (make-float-trig-builtin "sind")
                   (make-float-trig-builtin "cosd")
                   (make-float-trig-builtin "tand")
                   (make-float-trig-builtin "cotd")
                   (make-float-trig-builtin "asind")
                   (make-float-trig-builtin "acosd")
                   (make-float-trig-builtin "atand")
                   (make-float-trig-builtin "atan2d" 2)
                   (make-float-trig-builtin "sinh")
                   (make-float-trig-builtin "cosh")
                   (make-float-trig-builtin "tanh")
                   (make-float-trig-builtin "asinh")
                   (make-float-trig-builtin "acosh")
                   (make-float-trig-builtin "atanh")
                   (make-numeric-builtin "numeric_smaller" '(:numeric :numeric) :numeric 'sql-numeric-smaller)
                   (make-numeric-builtin "numeric_larger" '(:numeric :numeric) :numeric 'sql-numeric-larger)
                   (make-numeric-builtin "numeric_inc" '(:numeric) :numeric 'sql-numeric-increment)
                   (make-numeric-builtin "numeric_uminus" '(:numeric) :numeric 'sql-numeric-negate)
                   (make-numeric-builtin "numeric_uplus" '(:numeric) :numeric 'identity)
                   (make-numeric-arithmetic-builtin "numeric_add" "+")
                   (make-numeric-arithmetic-builtin "numeric_sub" "-")
                   (make-numeric-arithmetic-builtin "numeric_mul" "*")
                   (make-numeric-arithmetic-builtin "numeric_div" "/")
                   (make-numeric-arithmetic-builtin "numeric_mod" "%")
                   (make-numeric-arithmetic-builtin "mod" "%")
                   (make-numeric-builtin "div" '(:numeric :numeric) :numeric 'sql-numeric-div-trunc)
                   (make-numeric-builtin "numeric_div_trunc" '(:numeric :numeric) :numeric 'sql-numeric-div-trunc)
                   (make-numeric-builtin "mod" '(:int2 :int2) :int2 'sql-integer-mod)
                   (make-numeric-builtin "mod" '(:int4 :int4) :int4 'sql-integer-mod)
                   (make-numeric-builtin "mod" '(:int8 :int8) :int8 'sql-integer-mod)
                   (make-gcd-lcm-builtin "gcd" :int4 nil)
                   (make-gcd-lcm-builtin "gcd" :int8 nil)
                   (make-gcd-lcm-builtin "gcd" :numeric nil)
                   (make-gcd-lcm-builtin "lcm" :int4 t)
                   (make-gcd-lcm-builtin "lcm" :int8 t)
                   (make-gcd-lcm-builtin "lcm" :numeric t)
                   (make-numeric-builtin "scale" '(:numeric) :int4 'sql-finite-numeric-scale)
                   (make-numeric-builtin "min_scale" '(:numeric) :int4 'sql-finite-numeric-min-scale)
                   (make-numeric-builtin "trim_scale" '(:numeric) :numeric 'sql-numeric-trim-scale)
                   (make-numeric-builtin "factorial" '(:int8) :numeric 'sql-factorial)
                   (make-scalar-builtin :name "random" :result-type :float8
                                        :volatility :volatile :strict-p t :evaluator 'sql-random-float :implicit-arguments-p :random)
                   (make-scalar-builtin :name "random" :argument-types '(:int4 :int4)
                                        :result-type :int4 :volatility :volatile :strict-p t
                                        :evaluator 'sql-random-integer :implicit-arguments-p :random)
                   (make-scalar-builtin :name "random" :argument-types '(:int8 :int8)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator 'sql-random-integer :implicit-arguments-p :random)
                   (make-scalar-builtin :name "random" :argument-types '(:numeric :numeric)
                                        :result-type :numeric :volatility :volatile :strict-p t
                                        :evaluator 'sql-random-numeric :implicit-arguments-p :random)
                   (make-scalar-builtin :name "random" :argument-types '(:date :date)
                                        :result-type :date :volatility :volatile :strict-p t
                                        :evaluator 'sql-random-date :implicit-arguments-p :random)
                   (make-scalar-builtin :name "random" :argument-types '(:timestamp :timestamp)
                                        :result-type :timestamp :volatility :volatile :strict-p t
                                        :evaluator 'sql-random-timestamp :implicit-arguments-p :random)
                   (make-scalar-builtin :name "random" :argument-types '(:timestamptz :timestamptz)
                                        :result-type :timestamptz :volatility :volatile :strict-p t
                                        :evaluator 'sql-random-timestamp :implicit-arguments-p :random)
                   (make-scalar-builtin :name "setseed" :argument-types '(:float8)
                                        :result-type :void :volatility :volatile :strict-p t
                                        :evaluator 'sql-setseed :implicit-arguments-p :random)
                   (make-scalar-builtin :name "array_position" :argument-types '(:anycompatiblearray :anycompatible)
                                        :result-type :int4 :volatility :immutable
                                        :evaluator '(:call eval-sql-array-search) :implicit-arguments-p :array-search)
                   (make-scalar-builtin :name "array_position" :argument-types '(:anycompatiblearray :anycompatible :int4)
                                        :result-type :int4 :volatility :immutable
                                        :evaluator '(:call eval-sql-array-search) :implicit-arguments-p :array-search)
                   (make-scalar-builtin :name "array_positions" :argument-types '(:anycompatiblearray :anycompatible)
                                        :result-type :int4-array :volatility :immutable
                                        :evaluator '(:call eval-sql-array-search) :implicit-arguments-p :array-search)
                   (make-scalar-builtin :name "array_remove" :argument-types '(:anycompatiblearray :anycompatible)
                                        :result-type :anycompatiblearray :volatility :immutable
                                        :evaluator '(:call eval-sql-array-edit) :implicit-arguments-p :array-search)
                   (make-scalar-builtin :name "array_replace" :argument-types '(:anycompatiblearray :anycompatible :anycompatible)
                                        :result-type :anycompatiblearray :volatility :immutable
                                        :evaluator '(:call eval-sql-array-edit) :implicit-arguments-p :array-search)
                   (make-scalar-builtin :name "array_dims" :argument-types '(:anyarray)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-array-dims :implicit-arguments-p :array-shape)
                   (make-scalar-builtin :name "array_ndims" :argument-types '(:anyarray)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-array-ndims :implicit-arguments-p :array-shape)
                   (make-scalar-builtin :name "cardinality" :argument-types '(:anyarray)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-array-cardinality :implicit-arguments-p :array-shape)
                   (make-scalar-builtin :name "array_length" :argument-types '(:anyarray :int4)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-array-length :implicit-arguments-p :array-shape)
                   (make-scalar-builtin :name "array_lower" :argument-types '(:anyarray :int4)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-array-lower :implicit-arguments-p :array-shape)
                   (make-scalar-builtin :name "array_upper" :argument-types '(:anyarray :int4)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-array-upper :implicit-arguments-p :array-shape)
                   (make-scalar-builtin :name "pg_get_expr" :argument-types '(:pg-node-tree :oid :bool)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-catalog-expression :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_statisticsobjdef_columns" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-statistics-object-columns)
                   (make-scalar-builtin :name "generate_series" :argument-types '(:int4 :int4)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator '(:iterator make-integer-series-iterator))
                   (make-scalar-builtin :name "generate_series" :argument-types '(:int4 :int4 :int4)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator '(:iterator make-integer-series-iterator))
                   (make-scalar-builtin :name "generate_series" :argument-types '(:int8 :int8)
                                        :result-type :int8 :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator '(:iterator make-integer-series-iterator))
                   (make-scalar-builtin :name "generate_series" :argument-types '(:int8 :int8 :int8)
                                        :result-type :int8 :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator '(:iterator make-integer-series-iterator))
                   (make-scalar-builtin :name "generate_series" :argument-types '(:numeric :numeric)
                                        :result-type :numeric :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator '(:iterator make-numeric-series-iterator))
                   (make-scalar-builtin :name "generate_series" :argument-types '(:numeric :numeric :numeric)
                                        :result-type :numeric :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator '(:iterator make-numeric-series-iterator))
                   (make-scalar-builtin :name "pg_relation_is_publishable" :argument-types '(:regclass)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-relation-is-publishable)
                   (make-scalar-builtin :name "pg_partition_root" :argument-types '(:regclass)
                                        :result-type :regclass :volatility :immutable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-partition-root)
                   (make-scalar-builtin :name "pg_partition_ancestors" :argument-types '(:regclass)
                                        :result-type :regclass :volatility :volatile :strict-p t
                                        :catalog-output-fields '(("relid" :regclass))
                                        :implicit-arguments-p t
                                        :evaluator '(:iterator make-partition-ancestors-iterator))
                   (make-scalar-builtin :name "pg_get_triggerdef" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-trigger-definition :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_triggerdef" :argument-types '(:oid :bool)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-trigger-definition :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_constraintdef" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-constraint-definition :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_constraintdef" :argument-types '(:oid :bool)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-constraint-definition :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_indexdef" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-index-definition :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_indexdef" :argument-types '(:oid :int4 :bool)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-index-definition :implicit-arguments-p t)
                   (make-scalar-builtin :name "format_type" :argument-types '(:oid :int4)
                                        :result-type :text :volatility :stable
                                        :evaluator 'sql-format-type :implicit-arguments-p t)
                   (make-scalar-builtin :name "to_regclass" :argument-types '(:text)
                                        :result-type :regclass :volatility :stable :strict-p t
                                        :evaluator 'sql-to-regclass :implicit-arguments-p t)
                   (make-scalar-builtin :name "to_regproc" :argument-types '(:text)
                                        :result-type :regproc :volatility :stable :strict-p t
                                        :evaluator 'sql-to-regproc :implicit-arguments-p t)
                   (make-scalar-builtin :name "to_regprocedure" :argument-types '(:text)
                                        :result-type :regprocedure :volatility :stable :strict-p t
                                        :evaluator 'sql-to-regprocedure :implicit-arguments-p t)
                   (make-scalar-builtin :name "to_regtype" :argument-types '(:text)
                                        :result-type :regtype :volatility :stable :strict-p t
                                        :evaluator 'sql-to-regtype :implicit-arguments-p t)
                   (make-scalar-builtin :name "to_regoperator" :argument-types '(:text)
                                        :result-type :regoperator :volatility :stable :strict-p t
                                        :evaluator 'sql-to-regoperator :implicit-arguments-p t)
                   (make-scalar-builtin :name "to_regnamespace" :argument-types '(:text)
                                        :result-type :regnamespace :volatility :stable :strict-p t
                                        :evaluator 'sql-to-regnamespace :implicit-arguments-p t)
                   (make-scalar-builtin :name "to_regcollation" :argument-types '(:text)
                                        :result-type :regcollation :volatility :stable :strict-p t
                                        :evaluator 'sql-to-regcollation :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_table_is_visible" :argument-types '(:oid)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-table-is-visible :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_type_is_visible" :argument-types '(:oid)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-type-is-visible :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_operator_is_visible" :argument-types '(:oid)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-operator-is-visible :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_opclass_is_visible" :argument-types '(:oid)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-opclass-is-visible :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_opfamily_is_visible" :argument-types '(:oid)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-opfamily-is-visible :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_function_is_visible" :argument-types '(:oid)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-function-is-visible :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_functiondef" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-functiondef :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_function_arg_default" :argument-types '(:oid :int4)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-function-arg-default :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_function_sqlbody" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-function-sqlbody :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_function_result" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-function-result :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_function_identity_arguments" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-function-identity-arguments :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_function_arguments" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-function-arguments :implicit-arguments-p t)
                   (make-scalar-builtin :name "col_description" :argument-types '(:oid :int4)
                                        :result-type :text :volatility :stable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-column-description)
                   (make-scalar-builtin :name "obj_description" :argument-types '(:oid :name)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-object-description :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_filenode_relation" :argument-types '(:oid :oid)
                                        :result-type :regclass :volatility :stable :strict-p t
                                        :evaluator 'sql-filenode-relation :implicit-arguments-p t)
                   (make-scalar-builtin :name "quote_ident" :argument-types '(:text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'catalog-display-identifier :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_relation_filepath" :argument-types '(:regclass)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-relation-filepath :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_relation_filenode" :argument-types '(:regclass)
                                        :result-type :oid :volatility :stable :strict-p t
                                        :evaluator 'sql-relation-filenode :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_relation_size" :argument-types '(:regclass)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator 'sql-relation-size :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_relation_size" :argument-types '(:regclass :text)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator 'sql-relation-size :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_table_size" :argument-types '(:regclass)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator 'sql-table-size :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_indexes_size" :argument-types '(:regclass)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator 'sql-indexes-size :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_total_relation_size" :argument-types '(:regclass)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator 'sql-total-relation-size :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_get_userbyid" :argument-types '(:oid)
                                        :result-type :name :volatility :stable :strict-p t
                                        :evaluator 'sql-user-name-by-oid :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_char_to_encoding" :argument-types '(:name)
                                        :result-type :int4 :volatility :stable :strict-p t
                                        :evaluator 'sql-encoding-id :implicit-arguments-p t)
                   (make-scalar-builtin :name "getdatabaseencoding"
                                        :result-type :name :volatility :stable :strict-p t
                                        :evaluator 'sql-database-encoding-name)
                   (make-scalar-builtin :name "pg_collation_is_visible" :argument-types '(:oid)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-collation-is-visible :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_encoding_to_char" :argument-types '(:int4)
                                        :result-type :name :volatility :stable :strict-p t
                                        :evaluator 'sql-encoding-name :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_has_role" :argument-types '(:name :text)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-has-role :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_has_role" :argument-types '(:oid :text)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-has-role :implicit-arguments-p t)
                   (make-scalar-builtin :name "shobj_description" :argument-types '(:oid :name)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-shared-object-description :implicit-arguments-p t)
                   (make-scalar-builtin :name "has_database_privilege" :argument-types '(:text :text)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-has-database-privilege :implicit-arguments-p t)
                   (make-scalar-builtin :name "has_database_privilege" :argument-types '(:oid :text)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-has-database-privilege :implicit-arguments-p t)
                   (make-scalar-builtin :name "has_language_privilege" :argument-types '(:text :text)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-has-language-privilege :implicit-arguments-p t)
                   (make-scalar-builtin :name "has_language_privilege" :argument-types '(:oid :text)
                                        :result-type :bool :volatility :stable :strict-p t
                                        :evaluator 'sql-has-language-privilege :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_tablespace_location" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-tablespace-location :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_tablespace_size" :argument-types '(:oid)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator 'sql-tablespace-size :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_tablespace_size" :argument-types '(:name)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator 'sql-tablespace-size :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_database_size" :argument-types '(:name)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator 'sql-database-size :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_database_size" :argument-types '(:oid)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator 'sql-database-size :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_size_pretty" :argument-types '(:int8)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-size-pretty :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_size_pretty" :argument-types '(:numeric)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-size-pretty :implicit-arguments-p t)
                   (make-scalar-builtin :name "pg_size_bytes" :argument-types '(:text)
                                        :result-type :int8 :volatility :immutable :strict-p t
                                        :evaluator 'sql-size-bytes :implicit-arguments-p t)
                   (make-scalar-builtin :name "unnest" :argument-types '(:anyarray)
                                        :result-type :anyelement :volatility :immutable :strict-p t
                                        :implicit-arguments-p t :evaluator '(:iterator make-array-unnest-iterator))
                   (make-scalar-builtin :name "array_to_string" :argument-types '(:anyarray :text)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-array-to-string :implicit-arguments-p t)
                   (make-scalar-builtin :name "array_to_string" :argument-types '(:anyarray :text :text)
                                        :result-type :text :volatility :stable
                                        :evaluator 'sql-array-to-string :implicit-arguments-p t)
                   (make-scalar-builtin :name "string_to_array" :argument-types '(:text :text)
                                        :result-type :text-array :volatility :immutable
                                        :evaluator 'sql-string-to-array :implicit-arguments-p t)
                   (make-scalar-builtin :name "string_to_array" :argument-types '(:text :text :text)
                                        :result-type :text-array :volatility :immutable
                                        :evaluator 'sql-string-to-array :implicit-arguments-p t)
                   (make-minmax-builtin "greatest" #'plusp)
                   (make-minmax-builtin "least" #'minusp)
                   (make-scalar-builtin :name "format" :argument-types '(:text)
                                        :result-type :text :volatility :stable :implicit-arguments-p :format
                                        :evaluator '(:call eval-sql-format analyze-format-call))
                   (make-scalar-builtin :name "format" :argument-types '(:text :variadic-any)
                                        :result-type :text :volatility :stable :implicit-arguments-p :format
                                        :evaluator '(:call eval-sql-format analyze-format-call))
                   (make-scalar-builtin :name "concat" :argument-types '(:variadic-any)
                                        :result-type :text :volatility :stable
                                        :evaluator '(:call eval-sql-concat analyze-concat-call))
                   (make-scalar-builtin :name "concat_ws" :argument-types '(:text :variadic-any)
                                        :result-type :text :volatility :stable :implicit-arguments-p :format
                                        :evaluator '(:call eval-sql-concat-ws analyze-format-call))
                   (make-json-constructor-builtin "json_build_array" nil :json)
                   (make-json-constructor-builtin "json_build_array" '(:variadic-any) :json)
                   (make-json-constructor-builtin "json_build_object" nil :json)
                   (make-json-constructor-builtin "json_build_object" '(:variadic-any) :json)
                   (make-json-constructor-builtin "jsonb_build_array" nil :jsonb)
                   (make-json-constructor-builtin "jsonb_build_array" '(:variadic-any) :jsonb)
                   (make-json-constructor-builtin "jsonb_build_object" nil :jsonb)
                   (make-json-constructor-builtin "jsonb_build_object" '(:variadic-any) :jsonb)
                   (make-json-conversion-builtin "to_json" '(:anyelement) :json 'sql-typed-to-json)
                   (make-json-conversion-builtin "to_jsonb" '(:anyelement) :jsonb 'sql-typed-to-jsonb)
                   (make-json-conversion-builtin "row_to_json" '(:record) :json 'sql-typed-to-json)
                   (make-json-conversion-builtin "row_to_json" '(:record :bool) :json 'sql-typed-to-json)
                   (make-json-conversion-builtin "array_to_json" '(:anyarray) :json 'sql-typed-to-json)
                   (make-json-conversion-builtin "array_to_json" '(:anyarray :bool) :json 'sql-typed-to-json)
                   (make-scalar-builtin :name "json_typeof" :argument-types '(:json) :result-type :text
                                        :volatility :immutable :strict-p t :evaluator 'sql-json-source-kind)
                   (make-scalar-builtin :name "jsonb_set"
                                        :argument-types '(:jsonb :text-array :jsonb :bool)
                                        :result-type :jsonb :volatility :immutable :strict-p t
                                        :evaluator 'sql-jsonb-set-call :implicit-arguments-p t)
                   (make-scalar-builtin :name "jsonb_insert"
                                        :argument-types '(:jsonb :text-array :jsonb :bool)
                                        :result-type :jsonb :volatility :immutable :strict-p t
                                        :evaluator 'sql-jsonb-insert-call :implicit-arguments-p t)
                   (make-scalar-builtin :name "jsonb_typeof" :argument-types '(:jsonb) :result-type :text
                                        :volatility :immutable :strict-p t :evaluator 'sql-jsonb-kind)
                   (make-scalar-builtin :name "json_array_length" :argument-types '(:json) :result-type :int4
                                        :volatility :immutable :strict-p t :evaluator 'sql-json-source-array-length)
                   (make-scalar-builtin :name "jsonb_array_length" :argument-types '(:jsonb) :result-type :int4
                                        :volatility :immutable :strict-p t :evaluator 'sql-jsonb-array-length)
                   (make-scalar-builtin :name "text" :argument-types '(:inet) :result-type :text
                                        :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator (lambda (value) (sql-cast-value value :inet :text -1)))
                   (make-scalar-builtin :name "bool" :argument-types '(:int4) :result-type :bool
                                        :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (sql-cast-value value :int4 :bool -1)))
                   (make-scalar-builtin :name "bool" :argument-types '(:jsonb) :result-type :bool
                                        :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (sql-cast-value value :jsonb :bool -1)))
                   (make-scalar-builtin :name "int4" :argument-types '(:bool) :result-type :int4
                                        :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (sql-cast-value value :bool :int4 -1)))
                   (make-scalar-builtin :name "text" :argument-types '(:bool) :result-type :text
                                        :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (sql-cast-value value :bool :text -1)))
                   (make-scalar-builtin :name "numeric" :argument-types '(:jsonb) :result-type :numeric
                                        :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (sql-cast-value value :jsonb :numeric -1)))
                   (make-scalar-builtin :name "int2" :argument-types '(:jsonb) :result-type :int2
                                        :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (sql-cast-value value :jsonb :int2 -1)))
                   (make-scalar-builtin :name "int4" :argument-types '(:jsonb) :result-type :int4
                                        :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (sql-cast-value value :jsonb :int4 -1)))
                   (make-scalar-builtin :name "int8" :argument-types '(:jsonb) :result-type :int8
                                        :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (sql-cast-value value :jsonb :int8 -1)))
                   (make-scalar-builtin :name "float4" :argument-types '(:jsonb) :result-type :float4
                                        :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (sql-cast-value value :jsonb :float4 -1)))
                   (make-scalar-builtin :name "float8" :argument-types '(:jsonb) :result-type :float8
                                        :volatility :immutable :strict-p t
                                        :evaluator (lambda (value) (sql-cast-value value :jsonb :float8 -1)))
                   (make-scalar-builtin :name "host" :argument-types '(:inet) :result-type :text
                                        :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator (lambda (value)
                                                     (authentication-peer-text (sql-inet-parts value))))
                   (make-scalar-builtin :name "inet_in" :argument-types '(:cstring) :result-type :inet
                                        :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator 'pg.sql-runtime::sql-inet-input)
                   (make-scalar-builtin :name "inet_out" :argument-types '(:inet) :result-type :cstring
                                        :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator (lambda (value) (value->text value :inet)))
                   (make-scalar-builtin :name "inet_send" :argument-types '(:inet) :result-type :bytea
                                        :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator 'sql-inet-send)
                   (make-scalar-builtin :name "abbrev" :argument-types '(:inet) :result-type :text
                                        :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator (lambda (value) (value->text value :inet)))
                   (make-scalar-builtin :name "set_masklen" :argument-types '(:inet :int4)
                                        :result-type :inet :volatility :immutable :strict-p t
                                        :implicit-arguments-p t :evaluator 'sql-inet-set-masklen)
                   (make-scalar-builtin :name "inet_same_family" :argument-types '(:inet :inet)
                                        :result-type :bool :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator (lambda (left right)
                                                     (= (length (sql-inet-parts left))
                                                        (length (sql-inet-parts right)))))
                   (make-scalar-builtin :name "network_larger" :argument-types '(:inet :inet)
                                        :result-type :inet :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator (lambda (left right)
                                                     (if (plusp (compare-sql-inet left right))
                                                         left right)))
                   (make-scalar-builtin :name "network_smaller" :argument-types '(:inet :inet)
                                        :result-type :inet :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator (lambda (left right)
                                                     (if (minusp (compare-sql-inet left right))
                                                         left right)))
                   (make-scalar-builtin :name "hashinet" :argument-types '(:inet)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator (lambda (value)
                                                     (postgres-hash-octets (sql-inet-hash-bytes value))))
                   (make-scalar-builtin :name "hashinetextended" :argument-types '(:inet :int8)
                                        :result-type :int8 :volatility :immutable :strict-p t
                                        :implicit-arguments-p t
                                        :evaluator (lambda (value seed)
                                                     (postgres-hash-octets-extended
                                                      (sql-inet-hash-bytes value) seed)))
                   (make-scalar-builtin :name "netmask" :argument-types '(:inet) :result-type :inet
                                        :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator (lambda (value) (sql-inet-mask value :netmask)))
                   (make-scalar-builtin :name "hostmask" :argument-types '(:inet) :result-type :inet
                                        :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator (lambda (value) (sql-inet-mask value :hostmask)))
                   (make-scalar-builtin :name "broadcast" :argument-types '(:inet) :result-type :inet
                                        :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator (lambda (value) (sql-inet-mask value :broadcast)))
                   (make-scalar-builtin :name "masklen" :argument-types '(:inet) :result-type :int4
                                        :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator (lambda (value) (nth-value 1 (sql-inet-parts value))))
                   (make-scalar-builtin :name "family" :argument-types '(:inet) :result-type :int4
                                        :volatility :immutable :strict-p t :implicit-arguments-p t
                                        :evaluator (lambda (value)
                                                     (if (= (length (sql-inet-parts value)) 4) 4 6)))
                   (make-scalar-builtin :name "get_byte" :argument-types '(:bytea :int4) :result-type :int4
                                        :volatility :immutable :strict-p t :evaluator 'sql-get-byte
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "set_byte" :argument-types '(:bytea :int4 :int4) :result-type :bytea
                                        :volatility :immutable :strict-p t :evaluator 'sql-set-byte
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "get_bit" :argument-types '(:bytea :int8) :result-type :int4
                                        :volatility :immutable :strict-p t :evaluator 'sql-bytea-get-bit
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "get_bit" :argument-types '(:bit :int4) :result-type :int4
                                        :volatility :immutable :strict-p t :evaluator 'sql-bit-get-bit
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "set_bit" :argument-types '(:bytea :int8 :int4) :result-type :bytea
                                        :volatility :immutable :strict-p t :evaluator 'sql-bytea-set-bit
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "set_bit" :argument-types '(:bit :int4 :int4) :result-type :bit
                                        :volatility :immutable :strict-p t :evaluator 'sql-bit-set-bit
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)))
      (push builtin (gethash (scalar-builtin-name builtin) registry)))
    (dolist (builtin (append (integer-catalog-builtins) (overloaded-math-builtins)))
      (push builtin (gethash (scalar-builtin-name builtin) registry)))
    (loop for (type nil nil name operator) in +sql-catalog-prefix-operators+
          ;; Numeric and integer complement already have their own descriptors.
          for evaluator = (cond ((and (string= operator "-") (not (eq type :numeric)))
                                 '(:typed-first . sql-negate-value))
                                ((and (string= operator "+") (not (eq type :numeric)))
                                 'identity)
                                ((and (string= operator "~") (eq type :bit))
                                 'sql-bit-complement)
                                ((and (string= operator "~") (eq type :inet))
                                 'sql-inet-complement))
          when evaluator
            do (push (make-scalar-builtin
                      :name name :argument-types (list type) :result-type type
                      :volatility :immutable :strict-p t :implicit-arguments-p t
                      :evaluator evaluator)
                     (gethash name registry)))
    (loop for (type operator nil nil nil nil nil nil name nil nil nil nil nil right) in +sql-catalog-comparison-operators+
          do (let* ((comparison operator)
                    (builtin (make-scalar-builtin
                              :name name :argument-types (list type (or right type)) :result-type :bool
                              :volatility (btree-comparison-volatility type right) :strict-p t
                              :implicit-arguments-p (case type (:numeric :numeric) (:anyarray :array-comparison) (otherwise t))
                              :evaluator (if (eq type :anyarray)
                                             (list :call (lambda (call arguments)
                                                           (eval-native-array-comparison call arguments comparison)))
                                             (if (mixed-datetime-comparison-p type right)
                                                 (let ((left-type type) (right-type right))
                                                   (lambda (a b)
                                                     (sql-compare comparison
                                                                  (sql-mixed-datetime-compare a b left-type right-type)
                                                                  0)))
                                                 (lambda (left right) (sql-compare comparison left right)))))))
               (push builtin (gethash name registry))))
    (loop for (name name-type evaluator)
            in '(("has_database_privilege" :text sql-role-has-database-privilege)
                 ("has_language_privilege" :text sql-role-has-language-privilege)
                 ("pg_has_role" :name sql-role-has-role))
          do (dolist (role-type '(:name :oid))
               (dolist (target-type (list name-type :oid))
                 (push (make-scalar-builtin
                        :name name :argument-types (list role-type target-type :text)
                        :result-type :bool :volatility :stable :strict-p t :implicit-arguments-p t
                        :evaluator evaluator)
                       (gethash name registry)))))
    (loop for (type operator nil nil nil nil nil nil name) in +sql-catalog-array-predicate-operators+
          do (let ((op operator))
               (push (make-scalar-builtin
                      :name name :argument-types (list type type) :result-type :bool
                      :volatility :immutable :strict-p t :implicit-arguments-p :array-comparison
                      :evaluator (list :call
                                       (lambda (call arguments)
                                         (sql-array-predicate op (first arguments) (second arguments)
                                                              (getf (cdddr call) :indeterminate-collation-p)))))
                     (gethash name registry))))
    (loop for (type operator nil nil nil nil nil nil name nil nil nil nil nil right result)
            in +sql-catalog-bit-binary-operators+
          do (let ((op operator) (left-p (string= operator "<<")))
               (push (make-scalar-builtin
                      :name name :argument-types (list type right) :result-type result
                      :volatility :immutable :strict-p t :implicit-arguments-p t
                      :evaluator (case right
                                   (:int4 (lambda (value count) (sql-bit-shift value count left-p)))
                                   (:varbit 'sql-bit-concat)
                                   (:bit (lambda (left right) (sql-bitwise-logical op left right)))))
                     (gethash name registry))))
    (loop for (type operator nil nil nil nil nil nil name nil nil nil nil nil right result)
            in +sql-catalog-inet-operators+
          do (let ((op operator))
               (push (make-scalar-builtin
                      :name name :argument-types (list type (or right type)) :result-type (or result :bool)
                      :volatility :immutable :strict-p t :implicit-arguments-p t
                      :evaluator (case result
                                   (:int8 'sql-inet-distance)
                                   (:inet
                                    (cond ((eq type :int8) (lambda (offset value) (sql-inet-offset value offset)))
                                          ((eq right :int8)
                                           (if (string= op "+") 'sql-inet-offset 'sql-inet-subtract-offset))
                                          (t (lambda (left right) (sql-inet-bitwise op left right)))))
                                   (otherwise (lambda (left right) (sql-inet-predicate op left right)))))
                     (gethash name registry))))
    (loop for (nil left right support-number nil name) in +sql-btree-support+
          when (= support-number 1)
            do (push (make-scalar-builtin
                      :name name :argument-types (list left right) :result-type :int4
                      :volatility (btree-comparison-volatility left right) :strict-p t
                      :implicit-arguments-p (case left (:numeric :numeric) (:anyarray :array-comparison) (otherwise t))
                      ;; C returns the signed difference for int2 inputs.
                      :evaluator (cond ((and (eq left :int2) (eq right :int2)) '-)
                                       ((eq left :numeric) 'sql-numeric-compare)
                                       ((member left '(:bit :varbit)) 'sql-bit-support-compare)
                                       ((eq left :jsonb) (lambda (a b) (sql-jsonb-compare a b t)))
                                       ((eq left :bytea) (lambda (a b) (compare-integer-vectors a b t)))
                                       ((eq left :uuid) (lambda (a b) (sql-uuid-compare a b t)))
                                       ((eq left :anyarray) '(:call eval-native-array-comparison))
                                       ((mixed-datetime-comparison-p left right)
                                        (let ((left-type left) (right-type right))
                                          (lambda (a b) (sql-mixed-datetime-compare a b left-type right-type))))
                                       (t 'compare-3way)))
                     (gethash name registry))
          when (= support-number 3)
            do (push (make-scalar-builtin
                      :name "in_range" :result-type :bool
                      :argument-types (sql-btree-support-arguments support-number left right)
                      :volatility (if (eq left :timestamptz) :stable :immutable) :strict-p t :implicit-arguments-p t
                      :evaluator (cond ((eq left :date) 'sql-date-in-range)
                                       ((eq left :timestamp) 'sql-timestamp-in-range)
                                       ((eq left :timestamptz)
                                        (lambda (value base offset subtract-p less-p)
                                          (sql-timestamp-in-range value base offset subtract-p less-p t)))
                                       ((eq left :time) 'sql-time-in-range)
                                       ((eq left :timetz) 'sql-timetz-in-range)
                                       ((eq left :interval) 'sql-interval-in-range)
                                       ((eq right :float8) 'sql-float-in-range)
                                       ((eq right :numeric) 'sql-numeric-in-range)
                                       (t 'sql-integer-in-range)))
                     (gethash "in_range" registry)))
    (dolist (entry +sql-scalar-cast-functions+)
      (destructuring-bind (cast-oid source target func c-name leakproof context
                           &optional (volatility :immutable) description) entry
        (declare (ignore cast-oid func c-name leakproof context description))
        (let ((name (string-downcase (symbol-name target))))
          (push (make-scalar-builtin :name name :argument-types (list source) :result-type target
                                     :volatility volatility :strict-p t
                                     :implicit-arguments-p (or (eq target :oid) (eq target :oid8))
                                     :evaluator (lambda (value) (sql-cast-value value source target -1)))
                (gethash name registry)))))
    registry))

(defparameter +sql-operator-estimators+
  '((101 "eqsel" "=" nil)
    (102 "neqsel" "<>" nil)
    (103 "scalarltsel" "<" nil)
    (104 "scalargtsel" ">" nil)
    (105 "eqjoinsel" "=" t)
    (106 "neqjoinsel" "<>" t)
    (107 "scalarltjoinsel" "<" t)
    (108 "scalargtjoinsel" ">" t)
    (336 "scalarlesel" "<=" nil)
    (337 "scalargesel" ">=" nil)
    (386 "scalarlejoinsel" "<=" t)
    (398 "scalargejoinsel" ">=" t)
    (3437 "prefixsel" "^@" nil "restriction selectivity of exact prefix")
    (3438 "prefixjoinsel" "^@" t "join selectivity of exact prefix")
    (3560 "networksel" nil nil "restriction selectivity for network operators")
    (3561 "networkjoinsel" nil t "join selectivity for network operators")
    (3817 "arraycontsel" nil nil "restriction selectivity for array-containment operators")
    (3818 "arraycontjoinsel" nil t "join selectivity for array-containment operators"))
  "Bootstrap OIDs and names of the planner estimators linked by pg_operator.")

(defparameter +sql-estimator-catalog-descriptor+
  (make-scalar-builtin :result-type :float8 :volatility :stable :strict-p t)
  "Common pg_proc properties of estimator functions that take internal arguments.")

(defparameter +native-aggregate-window-signatures+
  '(("avg" (:int8) :numeric 2100 "aggregate_dummy" #\a
     "the average (arithmetic mean) as numeric of all bigint values")
    ("avg" (:int4) :numeric 2101 "aggregate_dummy" #\a
     "the average (arithmetic mean) as numeric of all integer values")
    ("avg" (:int2) :numeric 2102 "aggregate_dummy" #\a
     "the average (arithmetic mean) as numeric of all smallint values")
    ("avg" (:numeric) :numeric 2103 "aggregate_dummy" #\a
     "the average (arithmetic mean) as numeric of all numeric values")
    ("avg" (:float4) :float8 2104 "aggregate_dummy" #\a
     "the average (arithmetic mean) as float8 of all float4 values")
    ("avg" (:float8) :float8 2105 "aggregate_dummy" #\a
     "the average (arithmetic mean) as float8 of all float8 values")
    ("avg" (:interval) :interval 2106 "aggregate_dummy" #\a
     "the average (arithmetic mean) as interval of all interval values")
    ("sum" (:int8) :numeric 2107 "aggregate_dummy" #\a
     "sum as numeric across all bigint input values")
    ("sum" (:int4) :int8 2108 "aggregate_dummy" #\a
     "sum as bigint across all integer input values")
    ("sum" (:int2) :int8 2109 "aggregate_dummy" #\a
     "sum as bigint across all smallint input values")
    ("sum" (:float4) :float4 2110 "aggregate_dummy" #\a
     "sum as float4 across all float4 input values")
    ("sum" (:float8) :float8 2111 "aggregate_dummy" #\a
     "sum as float8 across all float8 input values")
    ("sum" (:interval) :interval 2113 "aggregate_dummy" #\a
     "sum as interval across all interval input values")
    ("sum" (:numeric) :numeric 2114 "aggregate_dummy" #\a
     "sum as numeric across all numeric input values")
    ("string_agg" (:text :text) :text 3538 "aggregate_dummy" #\a
     "concatenate aggregate input into a string" nil ("value" "delimiter"))
    ("string_agg" (:bytea :bytea) :bytea 3545 "aggregate_dummy" #\a
     "concatenate aggregate input into a bytea" nil ("value" "delimiter"))
    ("max" (:int8) :int8 2115 "aggregate_dummy" #\a
     "maximum value of all bigint input values")
    ("max" (:int4) :int4 2116 "aggregate_dummy" #\a
     "maximum value of all integer input values")
    ("max" (:int2) :int2 2117 "aggregate_dummy" #\a
     "maximum value of all smallint input values")
    ("max" (:oid) :oid 2118 "aggregate_dummy" #\a
     "maximum value of all oid input values")
    ("max" (:float4) :float4 2119 "aggregate_dummy" #\a
     "maximum value of all float4 input values")
    ("max" (:float8) :float8 2120 "aggregate_dummy" #\a
     "maximum value of all float8 input values")
    ("max" (:date) :date 2122 "aggregate_dummy" #\a
     "maximum value of all date input values")
    ("max" (:time) :time 2123 "aggregate_dummy" #\a
     "maximum value of all time input values")
    ("max" (:timetz) :timetz 2124 "aggregate_dummy" #\a
     "maximum value of all time with time zone input values")
    ("max" (:timestamp) :timestamp 2126 "aggregate_dummy" #\a
     "maximum value of all timestamp input values")
    ("max" (:timestamptz) :timestamptz 2127 "aggregate_dummy" #\a
     "maximum value of all timestamp with time zone input values")
    ("max" (:interval) :interval 2128 "aggregate_dummy" #\a
     "maximum value of all interval input values")
    ("max" (:text) :text 2129 "aggregate_dummy" #\a
     "maximum value of all text input values")
    ("max" (:numeric) :numeric 2130 "aggregate_dummy" #\a
     "maximum value of all numeric input values")
    ("max" (:inet) :inet 3564 "aggregate_dummy" #\a
     "maximum value of all inet input values")
    ("max" (:pg-lsn) :pg-lsn 4189 "aggregate_dummy" #\a
     "maximum value of all pg_lsn input values")
    ("max" (:uuid) :uuid 6517 "aggregate_dummy" #\a
     "maximum value of all UUID input values")
    ("min" (:int8) :int8 2131 "aggregate_dummy" #\a
     "minimum value of all bigint input values")
    ("min" (:int4) :int4 2132 "aggregate_dummy" #\a
     "minimum value of all integer input values")
    ("min" (:int2) :int2 2133 "aggregate_dummy" #\a
     "minimum value of all smallint input values")
    ("min" (:oid) :oid 2134 "aggregate_dummy" #\a
     "minimum value of all oid input values")
    ("min" (:float4) :float4 2135 "aggregate_dummy" #\a
     "minimum value of all float4 input values")
    ("min" (:float8) :float8 2136 "aggregate_dummy" #\a
     "minimum value of all float8 input values")
    ("min" (:date) :date 2138 "aggregate_dummy" #\a
     "minimum value of all date input values")
    ("min" (:time) :time 2139 "aggregate_dummy" #\a
     "minimum value of all time input values")
    ("min" (:timetz) :timetz 2140 "aggregate_dummy" #\a
     "minimum value of all time with time zone input values")
    ("min" (:timestamp) :timestamp 2142 "aggregate_dummy" #\a
     "minimum value of all timestamp input values")
    ("min" (:timestamptz) :timestamptz 2143 "aggregate_dummy" #\a
     "minimum value of all timestamp with time zone input values")
    ("min" (:interval) :interval 2144 "aggregate_dummy" #\a
     "minimum value of all interval input values")
    ("min" (:text) :text 2145 "aggregate_dummy" #\a
     "minimum value of all text values")
    ("min" (:numeric) :numeric 2146 "aggregate_dummy" #\a
     "minimum value of all numeric input values")
    ("min" (:inet) :inet 3565 "aggregate_dummy" #\a
     "minimum value of all inet input values")
    ("min" (:pg-lsn) :pg-lsn 4190 "aggregate_dummy" #\a
     "minimum value of all pg_lsn input values")
    ("min" (:uuid) :uuid 6518 "aggregate_dummy" #\a
     "minimum value of all UUID input values")
    ("percentile_disc" (:float8 :anyelement) :anyelement 3972 "aggregate_dummy" #\a "discrete percentile")
    ("percentile_cont" (:float8 :float8) :float8 3974 "aggregate_dummy" #\a "continuous distribution percentile")
    ("percentile_cont" (:float8 :interval) :interval 3976 "aggregate_dummy" #\a "continuous distribution percentile")
    ("percentile_disc" (:float8-array :anyelement) :anyarray 3978 "aggregate_dummy" #\a "multiple discrete percentiles")
    ("percentile_cont" (:float8-array :float8) :float8-array 3980 "aggregate_dummy" #\a "multiple continuous percentiles")
    ("percentile_cont" (:float8-array :interval) :interval-array 3982 "aggregate_dummy" #\a "multiple continuous percentiles")
    ("rank" (:variadic-any) :int8 3986 "aggregate_dummy" #\a "rank of hypothetical row")
    ("percent_rank" (:variadic-any) :float8 3988 "aggregate_dummy" #\a "fractional rank of hypothetical row")
    ("cume_dist" (:variadic-any) :float8 3990 "aggregate_dummy" #\a "cumulative distribution of hypothetical row")
    ("dense_rank" (:variadic-any) :int8 3992 "aggregate_dummy" #\a "rank of hypothetical row without gaps")
    ("mode" (:anyelement) :anyelement 3984 "aggregate_dummy" #\a "most common value")
    ("json_agg" (:anyelement) :json 3175 "aggregate_dummy" #\a
     "aggregate input into json" :stable)
    ("array_agg" (:anynonarray) :anyarray 2335 "aggregate_dummy" #\a
     "concatenate aggregate input into an array")
    ("array_agg" (:anyarray) :anyarray 4053 "aggregate_dummy" #\a
     "concatenate aggregate input into an array")
    ("count" (:any) :int8 2147 "aggregate_dummy" #\a
     "number of input rows for which the input expression is not null")
    ("count" () :int8 2803 "aggregate_dummy" #\a
     "number of input rows")
    ("row_number" () :int8 3100 "window_row_number" #\w
     "row number within partition")
    ("rank" () :int8 3101 "window_rank" #\w
     "integer rank with gaps")
    ("dense_rank" () :int8 3102 "window_dense_rank" #\w
     "integer rank without gaps")
    ("percent_rank" () :float8 3103 "window_percent_rank" #\w
     "fractional rank within partition")
    ("cume_dist" () :float8 3104 "window_cume_dist" #\w
     "fractional row number within partition")
    ("ntile" (:int4) :int4 3105 "window_ntile" #\w
     "split rows into N groups")
    ("lag" (:anyelement) :anyelement 3106 "window_lag" #\w "fetch the preceding row value")
    ("lag" (:anyelement :int4) :anyelement 3107 "window_lag_with_offset" #\w "fetch the Nth preceding row value")
    ("lag" (:anycompatible :int4 :anycompatible) :anycompatible 3108 "window_lag_with_offset_and_default" #\w
     "fetch the Nth preceding row value with default")
    ("lead" (:anyelement) :anyelement 3109 "window_lead" #\w "fetch the following row value")
    ("lead" (:anyelement :int4) :anyelement 3110 "window_lead_with_offset" #\w "fetch the Nth following row value")
    ("lead" (:anycompatible :int4 :anycompatible) :anycompatible 3111 "window_lead_with_offset_and_default" #\w
     "fetch the Nth following row value with default")
    ("first_value" (:anyelement) :anyelement 3112 "window_first_value" #\w "fetch the first row value")
    ("last_value" (:anyelement) :anyelement 3113 "window_last_value" #\w "fetch the last row value")
    ("nth_value" (:anyelement :int4) :anyelement 3114 "window_nth_value" #\w "fetch the Nth row value"))
  "Catalog identities of routines executed by aggregate and window plans, from pg_proc.dat.")

(defparameter +native-planner-support+
  '((3994 "generate_series_int4_support" "planner support for generate_series" 1066 1067)
    (1173 "network_subset_support" "planner support for network_sub/superset" 927 928 929 930)
    (3995 "generate_series_int8_support" "planner support for generate_series" 1068 1069)
    (3996 "array_unnest_support" "planner support for array_unnest" 2331)
    (6233 "window_row_number_support" "planner support for row_number" 3100)
    (6234 "window_rank_support" "planner support for rank" 3101)
    (6235 "window_dense_rank_support" "planner support for dense_rank" 3102)
    (6306 "window_percent_rank_support" "planner support for percent_rank" 3103)
    (6307 "window_cume_dist_support" "planner support for cume_dist" 3104)
    (6308 "window_ntile_support" "planner support for ntile" 3105)
    (6236 "int8inc_support" "planner support for count run condition" 2147 2803)
    (6242 "text_starts_with_support" "planner support for text_starts_with" 3696)
    (6357 "generate_series_numeric_support" "planner support for generate_series" 3259 3260))
  "Bootstrap support procedure OIDs, names, descriptions and referenced routine OIDs.
These identities let pg_proc expose the support references of admitted routines.")

(defparameter +native-planner-support-descriptors+
  (loop for (nil name) in +native-planner-support+
        collect (cons name (make-scalar-builtin :name name :argument-types '(:internal)
                                                :result-type :internal :volatility :immutable
                                                :strict-p t)))
  "Catalog identities of the referenced C planner support procedures.")

(defparameter +language-support-procedures+
  '((2246 "fmgr_internal_validator" (:oid) :void :internal :stable t #\s "(internal)")
    (2247 "fmgr_c_validator" (:oid) :void :internal :stable t #\s "(internal)")
    (2248 "fmgr_sql_validator" (:oid) :void :internal :stable t #\s "(internal)")
    (15996 "plpgsql_call_handler" () :language-handler :c :volatile nil #\u)
    (15997 "plpgsql_inline_handler" (:internal) :void :c :volatile t #\u)
    (15998 "plpgsql_validator" (:oid) :void :c :volatile t #\u))
  "Catalog-only language support routines. PL/pgSQL callbacks use reserved virtual OIDs.")

(defparameter +native-procedure-metadata+
  (append
   (loop for (oid name types nil language nil nil parallel) in +language-support-procedures+
         collect (list name types oid name parallel nil language))
   (loop for (oid name) in +sql-ri-trigger-procedures+
         collect (list name nil oid name))
   (loop for (type . oids) in +sql-overlaps-duration-signatures+
         append (loop for oid in oids for arguments in (sql-overlaps-duration-arguments type)
                      collect (list "overlaps" arguments oid "" nil nil :sql 1.0f0)))
   (loop for (type oid source) in +sql-overlaps-endpoint-signatures+
         collect (list "overlaps" (list type type type type) oid source))
   (loop for (nil source target oid c-name leakproof-p) in +sql-scalar-cast-functions+
         collect (list (string-downcase (symbol-name target)) (list source) oid c-name
                       nil nil nil nil nil nil leakproof-p))
   (loop for (oid name) in +native-planner-support+
         collect (list name '(:internal) oid name))
   (loop for (type nil oid name) in +sql-catalog-prefix-operators+
         collect (list name (list type) oid name))
   (loop for (type nil nil nil nil oid nil nil name source nil nil nil nil right)
           in +sql-catalog-bit-binary-operators+
         collect (list name (list type right) oid source))
   (loop for (type nil nil nil nil oid nil nil name source nil nil nil nil right)
           in +sql-catalog-inet-operators+
         for arguments = (list type (or right type))
         collect (if (= oid 2631) (list name arguments oid source nil nil :sql 1.0f0)
                     (list name arguments oid source)))
   '(("int2_sum" (:int8 :int2) 1840 "int2_sum")
     ("int4_sum" (:int8 :int4) 1841 "int4_sum")
     ("strpos" (:text :text) 868 "textpos")
     ("starts_with" (:text :text) 3696 "text_starts_with" nil nil nil nil nil nil t)
     ("length" (:text) 1317 "textlen")
     ("length" (:bytea) 2010 "byteaoctetlen")
     ("length" (:bit) 1681 "bitlength")
     ("octet_length" (:bit) 1682 "bitoctetlength")
     ("bit_length" (:bytea) 1810 "" nil nil :sql 1.0f0)
     ("bit_length" (:text) 1811 "" nil nil :sql 1.0f0)
     ("bit_length" (:bit) 1812 "" nil nil :sql 1.0f0)
     ("btequalimage" (:oid) 5051 "btequalimage")
     ("bit_count" (:bit) 6162 "bit_bit_count")
     ("bit_count" (:bytea) 6163 "bytea_bit_count")
     ("octet_length" (:text) 1374 "textoctetlen")
     ("octet_length" (:bytea) 720 "byteaoctetlen")
     ("char_length" (:text) 1381 "textlen")
     ("character_length" (:text) 1369 "textlen")
     ("lower" (:text) 870 "lower")
     ("upper" (:text) 871 "upper")
     ("initcap" (:text) 872 "initcap")
     ("array_lower" (:anyarray :int4) 2091 "array_lower")
     ("array_upper" (:anyarray :int4) 2092 "array_upper")
     ("array_length" (:anyarray :int4) 2176 "array_length")
     ("array_dims" (:anyarray) 747 "array_dims")
     ("array_position" (:anycompatiblearray :anycompatible) 3277 "array_position")
     ("array_position" (:anycompatiblearray :anycompatible :int4) 3278 "array_position_start")
     ("array_positions" (:anycompatiblearray :anycompatible) 3279 "array_positions")
     ("array_remove" (:anycompatiblearray :anycompatible) 3167 "array_remove")
     ("array_replace" (:anycompatiblearray :anycompatible :anycompatible) 3168 "array_replace")
     ("array_ndims" (:anyarray) 748 "array_ndims")
     ("cardinality" (:anyarray) 3179 "array_cardinality")
     ("pg_reload_conf" () 2621 "pg_reload_conf")
     ("pg_cancel_backend" (:int4) 2171 "pg_cancel_backend")
     ("pg_terminate_backend" (:int4 :int8) 2096 "pg_terminate_backend" nil ("pid" "timeout")
      nil nil nil (nil (:bound-default (:const 0 :type :int8 :typmod -1))))
     ("pg_stat_get_wal_receiver" () 3317 "pg_stat_get_wal_receiver" #\r)
     ("pg_stat_get_wal_senders" () 3099 "pg_stat_get_wal_senders" #\r nil nil nil 10.0f0)
     ("pg_get_replication_slots" () 3781 "pg_get_replication_slots" nil nil nil nil 10.0f0)
     ("pg_control_checkpoint" () 3442 "pg_control_checkpoint")
     ("pg_drop_replication_slot" (:name) 3780 "pg_drop_replication_slot" #\u)
     ("pg_get_replica_identity_index" (:regclass) 6120 "pg_get_replica_identity_index"
      nil nil nil 10.0f0)
     ("pg_create_physical_replication_slot" (:name :bool :bool) 3779
      "pg_create_physical_replication_slot" #\u ("slot_name" "immediately_reserve" "temporary")
      nil nil nil (nil (:bool nil) (:bool nil)))
     ("pg_create_logical_replication_slot" (:name :name :bool :bool :bool) 3786
      "pg_create_logical_replication_slot" #\u ("slot_name" "plugin" "temporary" "twophase" "failover")
      nil nil nil (nil nil (:bool nil) (:bool nil) (:bool nil)))
     ("pg_replication_slot_advance" (:name :pg-lsn) 3878
      "pg_replication_slot_advance" #\u ("slot_name" "upto_lsn"))
     ("pg_promote" (:bool :int4) 3436 "pg_promote" nil ("wait" "wait_seconds")
      nil nil nil ((:bool t) (:const 60 :type :int4 :typmod -1)))
     ("width_bucket" (:float8 :float8 :float8 :int4) 320 "width_bucket_float8")
     ("width_bucket" (:numeric :numeric :numeric :int4) 2170 "width_bucket_numeric")
     ("width_bucket" (:anycompatible :anycompatiblearray) 3218 "width_bucket_array")
     ("array_to_string" (:anyarray :text) 395 "array_to_text")
     ("array_to_string" (:anyarray :text :text) 384 "array_to_text_null")
     ("string_to_array" (:text :text) 394 "text_to_array")
     ("string_to_array" (:text :text :text) 376 "text_to_array_null")
     ("array_to_json" (:anyarray) 3153 "array_to_json")
     ("array_to_json" (:anyarray :bool) 3154 "array_to_json_pretty")
     ("row_to_json" (:record) 3155 "row_to_json")
     ("row_to_json" (:record :bool) 3156 "row_to_json_pretty")
     ("to_json" (:anyelement) 3176 "to_json")
     ("to_jsonb" (:anyelement) 3787 "to_jsonb")
     ("pg_typeof" (:any) 1619 "pg_typeof")
     ("pg_collation_for" (:any) 3162 "pg_collation_for")
     ("system_user" () 6311 "system_user")
     ("timezone" (:text :timestamp) 2069 "timestamp_zone")
     ("timezone" (:interval :timestamp) 2070 "timestamp_izone")
     ("timezone" (:text :timestamptz) 1159 "timestamptz_zone")
     ("timezone" (:interval :timestamptz) 1026 "timestamptz_izone")
     ("timezone" (:text :timetz) 2037 "timetz_zone")
     ("timezone" (:interval :timetz) 2038 "timetz_izone")
     ("timezone" (:timestamp) 6335 "timestamp_at_local")
     ("timezone" (:timestamptz) 6334 "timestamptz_at_local")
     ("timezone" (:timetz) 6336 "timetz_at_local")
     ("extract" (:text :timestamp) 6202 "extract_timestamp")
     ("extract" (:text :timestamptz) 6203 "extract_timestamptz")
     ("extract" (:text :interval) 6204 "extract_interval")
     ("extract" (:text :date) 6199 "extract_date")
     ("extract" (:text :time) 6200 "extract_time")
     ("extract" (:text :timetz) 6201 "extract_timetz")
     ("regexp_like" (:text :text) 6263 "regexp_like_no_flags"
      nil ("string" "pattern"))
     ("regexp_like" (:text :text :text) 6264 "regexp_like"
      nil ("string" "pattern" "flags"))
     ("normalize" (:text :text) 4350 "unicode_normalize_func"
      nil nil nil nil nil (nil (:const "NFC")))
     ("is_normalized" (:text :text) 4351 "unicode_is_normalized"
      nil nil nil nil nil (nil (:const "NFC")))
     ("jsonb_set" (:jsonb :text-array :jsonb :bool) 3305 "jsonb_set"
      nil ("jsonb_in" "path" "replacement" "create_if_missing") nil nil nil (nil nil nil (:bool t)))
     ("jsonb_insert" (:jsonb :text-array :jsonb :bool) 3579 "jsonb_insert"
      nil ("jsonb_in" "path" "replacement" "insert_after") nil nil nil (nil nil nil (:bool nil)))
     ("json_build_array" (:variadic-any) 3198 "json_build_array")
     ("json_build_array" nil 3199 "json_build_array_noargs")
     ("json_build_object" (:variadic-any) 3200 "json_build_object")
     ("json_build_object" nil 3201 "json_build_object_noargs")
     ("jsonb_build_array" (:variadic-any) 3271 "jsonb_build_array")
     ("jsonb_build_array" nil 3272 "jsonb_build_array_noargs")
     ("jsonb_build_object" (:variadic-any) 3273 "jsonb_build_object")
     ("jsonb_build_object" nil 3274 "jsonb_build_object_noargs")
     ("json_array_length" (:json) 3956 "json_array_length")
     ("jsonb_array_length" (:jsonb) 3207 "jsonb_array_length")
     ("json_typeof" (:json) 3968 "json_typeof")
     ("jsonb_typeof" (:jsonb) 3210 "jsonb_typeof")
     ("unnest" (:anyarray) 2331 "array_unnest" nil nil nil nil 100.0f0)
     ("generate_series" (:int4 :int4 :int4) 1066 "generate_series_step_int4" nil nil nil nil 1000.0f0)
     ("generate_series" (:int4 :int4) 1067 "generate_series_int4" nil nil nil nil 1000.0f0)
     ("generate_series" (:int8 :int8 :int8) 1068 "generate_series_step_int8" nil nil nil nil 1000.0f0)
     ("generate_series" (:int8 :int8) 1069 "generate_series_int8" nil nil nil nil 1000.0f0)
     ("generate_series" (:numeric :numeric :numeric) 3259 "generate_series_step_numeric" nil nil nil nil 1000.0f0)
     ("generate_series" (:numeric :numeric) 3260 "generate_series_numeric" nil nil nil nil 1000.0f0)
     ("pg_get_indexdef" (:oid) 1643 "pg_get_indexdef")
     ("pg_get_indexdef" (:oid :int4 :bool) 2507 "pg_get_indexdef_ext")
     ("pg_get_triggerdef" (:oid) 1662 "pg_get_triggerdef")
     ("pg_get_triggerdef" (:oid :bool) 2730 "pg_get_triggerdef_ext")
     ("pg_get_constraintdef" (:oid) 1387 "pg_get_constraintdef")
     ("pg_get_constraintdef" (:oid :bool) 2508 "pg_get_constraintdef_ext")
     ("pg_get_expr" (:pg-node-tree :oid) 1716 "pg_get_expr")
     ("pg_get_expr" (:pg-node-tree :oid :bool) 2509 "pg_get_expr_ext")
     ("text" (:inet) 730 "network_show")
     ("bool" (:int4) 2557 "int4_bool" nil nil nil nil nil nil t)
     ("int4" (:bool) 2558 "bool_int4" nil nil nil nil nil nil t)
     ("text" (:bool) 2971 "booltext")
     ("bool" (:jsonb) 3556 "jsonb_bool")
     ("numeric" (:jsonb) 3449 "jsonb_numeric")
     ("int2" (:jsonb) 3450 "jsonb_int2")
     ("int4" (:jsonb) 3451 "jsonb_int4")
     ("int8" (:jsonb) 3452 "jsonb_int8")
     ("float4" (:jsonb) 3453 "jsonb_float4")
     ("float8" (:jsonb) 2580 "jsonb_float8")
     ("host" (:inet) 699 "network_host")
     ("inet_in" (:cstring) 910 "inet_in")
     ("inet_out" (:inet) 911 "inet_out")
     ("inet_send" (:inet) 2497 "inet_send")
     ("abbrev" (:inet) 598 "inet_abbrev")
     ("set_masklen" (:inet :int4) 605 "inet_set_masklen")
     ("inet_same_family" (:inet :inet) 4071 "inet_same_family")
     ("network_larger" (:inet :inet) 3562 "network_larger")
     ("network_smaller" (:inet :inet) 3563 "network_smaller")
     ("hashinet" (:inet) 422 "hashinet")
     ("hashinetextended" (:inet :int8) 779 "hashinetextended")
     ("netmask" (:inet) 696 "network_netmask")
     ("hostmask" (:inet) 1362 "network_hostmask")
     ("broadcast" (:inet) 698 "network_broadcast")
     ("masklen" (:inet) 697 "network_masklen")
     ("family" (:inet) 711 "network_family")
     ("get_byte" (:bytea :int4) 721 "byteaGetByte")
     ("set_byte" (:bytea :int4 :int4) 722 "byteaSetByte")
     ("get_bit" (:bytea :int8) 723 "byteaGetBit")
     ("set_bit" (:bytea :int8 :int4) 724 "byteaSetBit")
     ("get_bit" (:bit :int4) 3032 "bitgetbit")
     ("set_bit" (:bit :int4 :int4) 3033 "bitsetbit")
     ("uuid_hash" (:uuid) 2963 "uuid_hash")
     ("uuid_hash_extended" (:uuid :int8) 3412 "uuid_hash_extended")
     ("dexp" (:float8) 233 "dexp")
     ("dlog1" (:float8) 234 "dlog1")
     ("dlog10" (:float8) 1339 "dlog10")
     ("dround" (:float8) 228 "dround")
     ("dtrunc" (:float8) 229 "dtrunc")
     ("dpow" (:float8 :float8) 232 "dpow")
     ("int2mod" (:int2 :int2) 155 "int2mod")
     ("int2and" (:int2 :int2) 1892 "int2and")
     ("int2or" (:int2 :int2) 1893 "int2or")
     ("int2xor" (:int2 :int2) 1894 "int2xor")
     ("int2shl" (:int2 :int4) 1896 "int2shl")
     ("int2shr" (:int2 :int4) 1897 "int2shr")
     ("int4mod" (:int4 :int4) 156 "int4mod")
     ("int4and" (:int4 :int4) 1898 "int4and")
     ("int4or" (:int4 :int4) 1899 "int4or")
     ("int4xor" (:int4 :int4) 1900 "int4xor")
     ("int4shl" (:int4 :int4) 1902 "int4shl")
     ("int4shr" (:int4 :int4) 1903 "int4shr")
     ("int8mod" (:int8 :int8) 945 "int8mod")
     ("int8and" (:int8 :int8) 1904 "int8and")
     ("int8or" (:int8 :int8) 1905 "int8or")
     ("int8xor" (:int8 :int8) 1906 "int8xor")
     ("int8shl" (:int8 :int4) 1908 "int8shl")
     ("int8shr" (:int8 :int4) 1909 "int8shr")
     ("numeric_sqrt" (:numeric) 1731 "numeric_sqrt")
     ("numeric_exp" (:numeric) 1733 "numeric_exp")
     ("numeric_ln" (:numeric) 1735 "numeric_ln")
     ("numeric_log" (:numeric :numeric) 1737 "numeric_log")
     ("numeric_power" (:numeric :numeric) 1739 "numeric_power")
     ("numeric_smaller" (:numeric :numeric) 1766 "numeric_smaller")
     ("numeric_larger" (:numeric :numeric) 1767 "numeric_larger")
     ("numeric_inc" (:numeric) 1764 "numeric_inc")
     ("numeric_add" (:numeric :numeric) 1724 "numeric_add")
     ("numeric_sub" (:numeric :numeric) 1725 "numeric_sub")
     ("numeric_mul" (:numeric :numeric) 1726 "numeric_mul")
     ("numeric_div" (:numeric :numeric) 1727 "numeric_div")
     ("numeric_mod" (:numeric :numeric) 1729 "numeric_mod")
     ("numeric_div_trunc" (:numeric :numeric) 1980 "numeric_div_trunc")
     ("scale" (:numeric) 3281 "numeric_scale")
     ("min_scale" (:numeric) 5042 "numeric_min_scale")
     ("trim_scale" (:numeric) 5043 "numeric_trim_scale")
     ("abs" (:float4) 1394 "float4abs")
     ("abs" (:float8) 1395 "float8abs")
     ("abs" (:int8) 1396 "int8abs")
     ("abs" (:int4) 1397 "int4abs")
     ("abs" (:int2) 1398 "int2abs")
     ("abs" (:numeric) 1705 "numeric_abs")
     ("sqrt" (:float8) 1344 "dsqrt")
     ("sqrt" (:numeric) 1730 "numeric_sqrt")
     ("cbrt" (:float8) 1345 "dcbrt")
     ("pow" (:float8 :float8) 1346 "dpow")
     ("pow" (:numeric :numeric) 1738 "numeric_power")
     ("power" (:float8 :float8) 1368 "dpow")
     ("power" (:numeric :numeric) 2169 "numeric_power")
     ("exp" (:float8) 1347 "dexp")
     ("exp" (:numeric) 1732 "numeric_exp")
     ("ln" (:float8) 1341 "dlog1")
     ("ln" (:numeric) 1734 "numeric_ln")
     ("log" (:float8) 1340 "dlog10")
     ("log" (:numeric) 1741 "" nil nil :sql)
     ("log" (:numeric :numeric) 1736 "numeric_log")
     ("log10" (:float8) 1194 "dlog10")
     ("log10" (:numeric) 1481 "" nil nil :sql)
     ("floor" (:float8) 2309 "dfloor")
     ("floor" (:numeric) 1712 "numeric_floor")
     ("ceil" (:float8) 2308 "dceil")
     ("ceil" (:numeric) 1711 "numeric_ceil")
     ("ceiling" (:float8) 2320 "dceil")
     ("ceiling" (:numeric) 2167 "numeric_ceil")
     ("round" (:float8) 1342 "dround")
     ("round" (:numeric) 1708 "" nil nil :sql)
     ("round" (:numeric :int4) 1707 "numeric_round")
     ("trunc" (:float8) 1343 "dtrunc")
     ("trunc" (:numeric) 1710 "" nil nil :sql)
     ("trunc" (:numeric :int4) 1709 "numeric_trunc")
     ("sign" (:float8) 2310 "dsign")
     ("sign" (:numeric) 1706 "numeric_sign")
     ("mod" (:int2 :int2) 940 "int2mod")
     ("mod" (:int4 :int4) 941 "int4mod")
     ("mod" (:int8 :int8) 947 "int8mod")
     ("mod" (:numeric :numeric) 1728 "numeric_mod")
     ("div" (:numeric :numeric) 1973 "numeric_div_trunc")
     ("factorial" (:int8) 1376 "numeric_fac")
     ("gcd" (:int4 :int4) 5044 "int4gcd")
     ("gcd" (:int8 :int8) 5045 "int8gcd")
     ("gcd" (:numeric :numeric) 5048 "numeric_gcd")
     ("lcm" (:int4 :int4) 5046 "int4lcm")
     ("lcm" (:int8 :int8) 5047 "int8lcm")
     ("lcm" (:numeric :numeric) 5049 "numeric_lcm")
     ("asin" (:float8) 1600 "dasin")
     ("acos" (:float8) 1601 "dacos")
     ("atan" (:float8) 1602 "datan")
     ("atan2" (:float8 :float8) 1603 "datan2")
     ("sin" (:float8) 1604 "dsin")
     ("cos" (:float8) 1605 "dcos")
     ("tan" (:float8) 1606 "dtan")
     ("cot" (:float8) 1607 "dcot")
     ("asind" (:float8) 2731 "dasind")
     ("acosd" (:float8) 2732 "dacosd")
     ("atand" (:float8) 2733 "datand")
     ("atan2d" (:float8 :float8) 2734 "datan2d")
     ("sind" (:float8) 2735 "dsind")
     ("cosd" (:float8) 2736 "dcosd")
     ("tand" (:float8) 2737 "dtand")
     ("cotd" (:float8) 2738 "dcotd")
     ("degrees" (:float8) 1608 "degrees")
     ("radians" (:float8) 1609 "radians")
     ("pi" () 1610 "dpi")
     ("sinh" (:float8) 2462 "dsinh")
     ("cosh" (:float8) 2463 "dcosh")
     ("tanh" (:float8) 2464 "dtanh")
     ("asinh" (:float8) 2465 "dasinh")
     ("acosh" (:float8) 2466 "dacosh")
     ("atanh" (:float8) 2467 "datanh")
     ("random" () 1598 "drandom" #\r)
     ("setseed" (:float8) 1599 "setseed" #\r)
     ("random" (:int4 :int4) 6339 "int4random" #\r ("min" "max"))
     ("random" (:int8 :int8) 6340 "int8random" #\r ("min" "max"))
     ("random" (:numeric :numeric) 6341 "numeric_random" #\r ("min" "max"))
     ("random" (:date :date) 6431 "date_random" #\r ("min" "max"))
     ("random" (:timestamp :timestamp) 6432 "timestamp_random" #\r ("min" "max"))
     ("random" (:timestamptz :timestamptz) 6433 "timestamptz_random" #\r ("min" "max"))
     ("similar_to_escape" (:text) 1987 "similar_to_escape_1")
     ("similar_to_escape" (:text :text) 1986 "similar_to_escape_2")
     ("like_escape" (:text :text) 1637 "like_escape")
     ("like_escape" (:bytea :bytea) 2009 "like_escape_bytea")
     ("pg_backend_pid" () 2026 "pg_backend_pid" #\r)
     ("version" () 89 "pgsql_version")
     ("pg_postmaster_start_time" () 2560 "pg_postmaster_start_time")
     ("pg_current_wal_lsn" () 2849 "pg_current_wal_lsn")
     ("pg_current_wal_insert_lsn" () 2852 "pg_current_wal_insert_lsn")
     ("pg_walfile_name" (:pg-lsn) 2851 "pg_walfile_name")
     ("pg_wal_lsn_diff" (:pg-lsn :pg-lsn) 3165 "pg_wal_lsn_diff")
     ("pg_lsn" (:numeric) 6103 "numeric_pg_lsn")
     ("pg_lsn_mi" (:pg-lsn :pg-lsn) 3237 "pg_lsn_mi")
     ("pg_lsn_pli" (:pg-lsn :numeric) 5022 "pg_lsn_pli")
     ("numeric_pl_pg_lsn" (:numeric :pg-lsn) 5023 "" nil nil :sql)
     ("pg_lsn_mii" (:pg-lsn :numeric) 5024 "pg_lsn_mii")
     ("pg_read_binary_file" (:text :int8 :int8 :bool) 3295 "pg_read_binary_file_off_len_missing")
     ("pg_read_binary_file" (:text) 3828 "pg_read_binary_file_all")
     ("pg_read_binary_file" (:text :int8 :int8) 3827 "pg_read_binary_file_off_len")
     ("pg_read_binary_file" (:text :bool) 6209 "pg_read_binary_file_all_missing")
     ("pg_stat_file" (:text :bool) 3307 "pg_stat_file" nil ("filename" "missing_ok"))
     ("pg_ls_dir" (:text :bool :bool) 3297 "pg_ls_dir" nil nil nil nil 1000.0f0)
     ("hash_aclitem" (:aclitem) 329 "hash_aclitem")
     ("hash_aclitem_extended" (:aclitem :int8) 777 "hash_aclitem_extended")
     ("aclinsert" (:aclitem-array :aclitem) 1035 "aclinsert")
     ("aclremove" (:aclitem-array :aclitem) 1036 "aclremove")
     ("aclcontains" (:aclitem-array :aclitem) 1037 "aclcontains")
     ("aclitemeq" (:aclitem :aclitem) 1062 "aclitem_eq")
     ("makeaclitem" (:oid :oid :text :bool) 1365 "makeaclitem")
     ("acldefault" (:char :oid) 3943 "acldefault_sql")
     ("aclexplode" (:aclitem-array) 1689 "aclexplode" nil ("acl") nil nil 10.0f0)
     ("pg_stat_get_activity" (:int4) 2022 "pg_stat_get_activity" #\r ("pid") nil nil 100.0f0)
     ("pg_wal_replay_pause" () 3071 "pg_wal_replay_pause")
     ("pg_wal_replay_resume" () 3072 "pg_wal_replay_resume")
     ("pg_is_wal_replay_paused" () 3073 "pg_is_wal_replay_paused")
     ("pg_get_wal_replay_pause_state" () 1137 "pg_get_wal_replay_pause_state")
     ("pg_current_wal_flush_lsn" () 3330 "pg_current_wal_flush_lsn")
     ("pg_is_in_recovery" () 3810 "pg_is_in_recovery")
     ("pg_last_wal_receive_lsn" () 3820 "pg_last_wal_receive_lsn")
     ("pg_last_wal_replay_lsn" () 3821 "pg_last_wal_replay_lsn")
     ("pg_last_xact_replay_timestamp" () 3830 "pg_last_xact_replay_timestamp")
     ("current_setting" (:text) 2077 "show_config_by_name")
     ("current_setting" (:text :bool) 3294 "show_config_by_name_missing_ok")
     ("set_config" (:text :text :bool) 2078 "set_config_by_name" #\u)
     ("nextval" (:regclass) 1574 "nextval_oid" #\u)
     ("currval" (:regclass) 1575 "currval_oid" #\u)
     ("setval" (:regclass :int8) 1576 "setval_oid" #\u)
     ("setval" (:regclass :int8 :bool) 1765 "setval3_oid" #\u)
     ("current_user" () 745 "current_user")
     ("session_user" () 746 "session_user")
     ("current_database" () 861 "current_database")
     ("current_schema" () 1402 "current_schema" #\u)
     ("current_schemas" (:bool) 1403 "current_schemas" #\u)
     ("chr" (:int4) 1621 "chr")
     ("substr" (:text :int4 :int4) 877 "text_substr")
     ("substr" (:text :int4) 883 "text_substr_no_len")
     ("substr" (:bytea :int4 :int4) 2085 "bytea_substr")
     ("substr" (:bytea :int4) 2086 "bytea_substr_no_len")
     ("txid_current" () 2943 "pg_current_xact_id" #\u)
     ("pg_export_snapshot" () 3809 "pg_export_snapshot" #\u)
     ("pg_partition_root" (:regclass) 3424 "pg_partition_root")
     ("pg_partition_ancestors" (:regclass) 3425 "pg_partition_ancestors"
      nil ("partitionid") nil nil 10.0f0)
     ("pg_get_publication_tables" (:text-array) 6119 "pg_get_publication_tables_a"
      nil ("pubnames") nil nil 1000.0f0)
     ("pg_get_publication_tables" (:text-array :oid) 6435 "pg_get_publication_tables_b"
      nil ("pubnames" "target_relid") nil nil 10.0f0)
     ("pg_relation_is_publishable" (:regclass) 6121 "pg_relation_is_publishable")
     ("pg_get_statisticsobjdef_columns" (:oid) 6174 "pg_get_statisticsobjdef_columns")
     ("pg_current_xact_id" nil 5059 "pg_current_xact_id" #\u)
     ("pg_current_xact_id_if_assigned" nil 5060 "pg_current_xact_id_if_assigned" #\u)
     ("ltrim" (:text :text) 875 "ltrim")
     ("ltrim" (:text) 881 "ltrim1")
     ("ltrim" (:bytea :bytea) 6195 "bytealtrim")
     ("rtrim" (:text :text) 876 "rtrim")
     ("rtrim" (:text) 882 "rtrim1")
     ("rtrim" (:bytea :bytea) 6196 "byteartrim")
     ("btrim" (:text :text) 884 "btrim")
     ("btrim" (:text) 885 "btrim1")
     ("btrim" (:bytea :bytea) 2015 "byteatrim")
     ("position" (:text :text) 849 "textpos")
     ("position" (:bytea :bytea) 2014 "byteapos")
     ("position" (:bit :bit) 1698 "bitposition")
     ("overlay" (:text :text :int4 :int4) 1404 "textoverlay")
     ("overlay" (:text :text :int4) 1405 "textoverlay_no_len")
     ("overlay" (:bytea :bytea :int4 :int4) 749 "byteaoverlay")
     ("overlay" (:bytea :bytea :int4) 752 "byteaoverlay_no_len")
     ("overlay" (:bit :bit :int4 :int4) 3030 "bitoverlay")
     ("overlay" (:bit :bit :int4) 3031 "bitoverlay_no_len")
     ("substring" (:text :int4 :int4) 936 "text_substr")
     ("substring" (:text :int4) 937 "text_substr_no_len")
     ("substring" (:bit :int4 :int4) 1680 "bitsubstr")
     ("substring" (:bit :int4) 1699 "bitsubstr_no_len")
     ("substring" (:bytea :int4 :int4) 2012 "bytea_substr")
     ("substring" (:bytea :int4) 2013 "bytea_substr_no_len")
     ("substring" (:text :text) 2073 "textregexsubstr")
     ("substring" (:text :text :text) 2074 "" nil nil :sql)
     ("obj_description" (:oid :name) 1215 "" nil nil :sql 100.0f0)
     ("col_description" (:oid :int4) 1216 "" nil nil :sql 100.0f0)
     ("format_type" (:oid :int4) 1081 "format_type")
     ("pg_char_to_encoding" (:name) 1264 "PG_char_to_encoding")
     ("getdatabaseencoding" () 1039 "getdatabaseencoding")
     ("pg_collation_is_visible" (:oid) 3815 "pg_collation_is_visible" nil nil nil 10.0f0)
     ("pg_encoding_to_char" (:int4) 1597 "PG_encoding_to_char")
     ("pg_get_userbyid" (:oid) 1642 "pg_get_userbyid")
     ("pg_relation_filenode" (:regclass) 2999 "pg_relation_filenode")
     ("pg_relation_filepath" (:regclass) 3034 "pg_relation_filepath")
     ("pg_get_viewdef" (:text) 1640 "pg_get_viewdef_name" #\r)
     ("pg_get_viewdef" (:oid) 1641 "pg_get_viewdef" #\r)
     ("pg_get_viewdef" (:text :bool) 2505 "pg_get_viewdef_name_ext" #\r)
     ("pg_get_viewdef" (:oid :bool) 2506 "pg_get_viewdef_ext" #\r)
     ("pg_get_viewdef" (:oid :int4) 3159 "pg_get_viewdef_wrap" #\r)
     ("pg_get_ruledef" (:oid) 1573 "pg_get_ruledef")
     ("pg_get_ruledef" (:oid :bool) 2504 "pg_get_ruledef_ext")
     ("quote_ident" (:text) 1282 "quote_ident")
     ("pg_filenode_relation" (:oid :oid) 3454 "pg_filenode_relation")
     ("pg_relation_size" (:regclass) 2325 "" nil nil :sql)
     ("pg_relation_size" (:regclass :text) 2332 "pg_relation_size")
     ("pg_table_size" (:regclass) 2997 "pg_table_size")
     ("pg_indexes_size" (:regclass) 2998 "pg_indexes_size")
     ("pg_total_relation_size" (:regclass) 2286 "pg_total_relation_size")
     ("pg_has_role" (:name :name :text) 2705 "pg_has_role_name_name")
     ("pg_has_role" (:name :oid :text) 2706 "pg_has_role_name_id")
     ("pg_has_role" (:oid :name :text) 2707 "pg_has_role_id_name")
     ("pg_has_role" (:oid :oid :text) 2708 "pg_has_role_id_id")
     ("pg_has_role" (:name :text) 2709 "pg_has_role_name")
     ("pg_has_role" (:oid :text) 2710 "pg_has_role_id")
     ("shobj_description" (:oid :name) 1993 "" nil nil :sql 100.0f0)
     ("has_database_privilege" (:name :text :text) 2250 "has_database_privilege_name_name")
     ("has_database_privilege" (:name :oid :text) 2251 "has_database_privilege_name_id")
     ("has_database_privilege" (:oid :text :text) 2252 "has_database_privilege_id_name")
     ("has_database_privilege" (:oid :oid :text) 2253 "has_database_privilege_id_id")
     ("has_database_privilege" (:text :text) 2254 "has_database_privilege_name")
     ("has_database_privilege" (:oid :text) 2255 "has_database_privilege_id")
     ("has_language_privilege" (:name :text :text) 2262 "has_language_privilege_name_name")
     ("has_language_privilege" (:name :oid :text) 2263 "has_language_privilege_name_id")
     ("has_language_privilege" (:oid :text :text) 2264 "has_language_privilege_id_name")
     ("has_language_privilege" (:oid :oid :text) 2265 "has_language_privilege_id_id")
     ("has_language_privilege" (:text :text) 2266 "has_language_privilege_name")
     ("has_language_privilege" (:oid :text) 2267 "has_language_privilege_id")
     ("pg_tablespace_location" (:oid) 3778 "pg_tablespace_location")
     ("pg_tablespace_size" (:oid) 2322 "pg_tablespace_size_oid")
     ("pg_tablespace_size" (:name) 2323 "pg_tablespace_size_name")
     ("pg_database_size" (:name) 2168 "pg_database_size_name")
     ("pg_database_size" (:oid) 2324 "pg_database_size_oid")
     ("pg_size_pretty" (:int8) 2288 "pg_size_pretty")
     ("pg_size_pretty" (:numeric) 3166 "pg_size_pretty_numeric")
     ("pg_size_bytes" (:text) 3334 "pg_size_bytes")
     ("to_regclass" (:text) 3495 "to_regclass")
     ("to_regproc" (:text) 3494 "to_regproc")
     ("to_regprocedure" (:text) 3479 "to_regprocedure")
     ("to_regtype" (:text) 3493 "to_regtype")
     ("to_regoperator" (:text) 3476 "to_regoperator")
     ("to_regnamespace" (:text) 4086 "to_regnamespace")
     ("to_regcollation" (:text) 4195 "to_regcollation")
     ("pg_table_is_visible" (:oid) 2079 "pg_table_is_visible" nil nil nil 10.0f0)
     ("pg_type_is_visible" (:oid) 2080 "pg_type_is_visible" nil nil nil 10.0f0)
     ("pg_function_is_visible" (:oid) 2081 "pg_function_is_visible" nil nil nil 10.0f0)
     ("left" (:text :int4) 3060 "text_left")
     ("right" (:text :int4) 3061 "text_right")
     ("concat" (:variadic-any) 3058 "text_concat")
     ("concat_ws" (:text :variadic-any) 3059 "text_concat_ws")
     ("format" (:text :variadic-any) 3539 "text_format")
     ("format" (:text) 3540 "text_format_nv")
     ("pg_operator_is_visible" (:oid) 2082 "pg_operator_is_visible" nil nil nil 10.0f0)
     ("pg_opclass_is_visible" (:oid) 2083 "pg_opclass_is_visible" nil nil nil 10.0f0)
     ("pg_opfamily_is_visible" (:oid) 3829 "pg_opfamily_is_visible" nil nil nil 10.0f0)
     ("pg_get_functiondef" (:oid) 2098 "pg_get_functiondef")
     ("pg_get_function_arg_default" (:oid :int4) 3808 "pg_get_function_arg_default")
     ("pg_get_function_sqlbody" (:oid) 6197 "pg_get_function_sqlbody")
     ("pg_get_function_result" (:oid) 2165 "pg_get_function_result")
     ("pg_get_function_arguments" (:oid) 2162 "pg_get_function_arguments")
     ("pg_get_function_identity_arguments" (:oid) 2232 "pg_get_function_identity_arguments")))
  "Metadata from pg_proc.dat for admitted native routines. The runtime registry
supplies callable signatures and result types; this table supplies C catalog identity.")

(setf +native-procedure-metadata+
      (append +native-procedure-metadata+
              (loop for (name types nil oid source kind nil nil names)
                      in +native-aggregate-window-signatures+
                    collect (list name types oid source nil names nil nil nil nil nil kind))
              (loop for (type nil nil nil nil oid nil nil name source nil nil nil nil right)
                      in +sql-catalog-comparison-operators+
                    collect (list name (list type (or right type)) oid source nil nil nil nil nil nil (not (or (mixed-datetime-comparison-p type right)
                                                                                                               (member type '(:numeric :jsonb :anyarray))))))
              (loop for (type nil nil nil nil oid nil nil name source)
                      in +sql-catalog-array-predicate-operators+
                    collect (list name (list type type) oid source))
              (loop with seen = (make-hash-table)
                    for (nil left right support-number oid name nil source) in +sql-btree-support+
                    unless (or (= support-number 4) (gethash oid seen))
                      do (setf (gethash oid seen) t)
                      and collect (list (if (= support-number 3) "in_range" name)
                                        (sql-btree-support-arguments support-number left right)
                                        oid (or source name) nil nil nil nil nil nil
                                        (and (= support-number 1) (not (or (mixed-datetime-comparison-p left right)
                                                                           (member left '(:numeric :jsonb :anyarray)))))))
              (loop for (nil nil nil oid name) in +sql-supported-access-methods+
                    collect (list name '(:internal) oid name))
              (loop for (oid name nil join-p) in +sql-operator-estimators+
                    collect (list name (if join-p '(:internal :oid :internal :int2 :internal)
                                           '(:internal :oid :internal :int4))
                                  oid name))))

(defparameter +native-procedure-descriptions+
  '((3808 . "function argument default")
    (6197 . "function SQL body")
    (6263 . "test for regexp match")
    (6264 . "test for regexp match")
    (329 . "hash")
    (777 . "hash")
    (1035 . "add/update ACL item")
    (1036 . "remove ACL item")
    (1037 . "contains")
    (1062 . "implementation of = operator")
    (3058 . "concatenate values")
    (3059 . "concatenate values with separators")
    (2250 . "user privilege on database by username, database name")
    (2251 . "user privilege on database by username, database oid")
    (2252 . "user privilege on database by user oid, database name")
    (2253 . "user privilege on database by user oid, database oid")
    (2705 . "user privilege on role by username, role name")
    (2706 . "user privilege on role by username, role oid")
    (2707 . "user privilege on role by user oid, role name")
    (2708 . "user privilege on role by user oid, role oid")
    (2747 . "implementation of && operator")
    (2748 . "implementation of @> operator")
    (2749 . "implementation of <@ operator")
    (3237 . "implementation of - operator")
    (5022 . "implementation of + operator")
    (5023 . "implementation of + operator")
    (5024 . "implementation of - operator")
    (6103 . "convert numeric to pg_lsn")
    (910 . "I/O")
    (911 . "I/O")
    (2497 . "I/O")
    (598 . "abbreviated display of inet value")
    (605 . "change netmask of inet")
    (4071 . "are the addresses from the same family?")
    (3562 . "larger of two")
    (3563 . "smaller of two")
    (422 . "hash")
    (779 . "hash")
    (1271 . "intervals overlap?")
    (1304 . "intervals overlap?")
    (1305 . "intervals overlap?")
    (1306 . "intervals overlap?")
    (1307 . "intervals overlap?")
    (1308 . "intervals overlap?")
    (1309 . "intervals overlap?")
    (1310 . "intervals overlap?")
    (1311 . "intervals overlap?")
    (2041 . "intervals overlap?")
    (2042 . "intervals overlap?")
    (2043 . "intervals overlap?")
    (2044 . "intervals overlap?")
    (1840 . "aggregate transition function")
    (1841 . "aggregate transition function")
    (1698 . "position of sub-bitstring")
    (1676 . "implementation of ~ operator")
    (1680 . "extract portion of bitstring")
    (1699 . "extract portion of bitstring")
    (868 . "position of substring")
    (3060 . "extract the first n characters")
    (3061 . "extract the last n characters")
    (320 . "bucket number of operand in equal-width histogram")
    (2170 . "bucket number of operand in equal-width histogram")
    (3218 . "bucket number of operand given a sorted array of bucket lower bounds")
    (228 . "round to nearest integer")
    (229 . "truncate to integer")
    (233 . "natural exponential (e^x)")
    (234 . "natural logarithm")
    (1339 . "base 10 logarithm")
    (1731 . "square root")
    (1733 . "natural exponential (e^x)")
    (1735 . "natural logarithm")
    (1737 . "logarithm base m of n")
    (1764 . "increment by one")
    (1766 . "smaller of two")
    (1767 . "larger of two")
    (1769 . "less-equal-greater")
    (1980 . "trunc(x/y)")
    (3281 . "number of decimal digits in the fractional part")
    (5042 . "minimum scale needed to represent the value")
    (5043 . "numeric with minimum scale needed to represent the value")
    (745 . "current user name")
    (746 . "session user name")
    (3295 . "read bytea from a file")
    (3827 . "read bytea from a file")
    (3828 . "read bytea from a file")
    (6209 . "read bytea from a file")
    (3307 . "get information about file")
    (3297 . "list all files in a directory")
    (1365 . "make ACL item")
    (3943 . "show hardwired default privileges, primarily for use by the information schema")
    (1689 . "convert ACL item array to table, primarily for use by information schema")
    (2022 . "statistics: information about currently active backends")
    (3071 . "pause wal replay")
    (3072 . "resume wal replay, if it was paused")
    (3424 . "get top-most partition root parent")
    (3425 . "view ancestors of the partition")
    (6119 . "get information of the tables that are part of the specified publications")
    (6435 . "get information of the specified table that is part of the specified publications")
    (3436 . "promote standby server")
    (2621 . "reload configuration files")
    (2171 . "cancel a server process' current query")
    (2096 . "terminate a server process")
    (3317 . "statistics: information about WAL receiver")
    (3099 . "statistics: information about currently active replication")
    (3781 . "information about replication slots currently in use")
    (3442 . "pg_controldata checkpoint state information as a function")
    (3780 . "drop a replication slot")
    (3779 . "create a physical replication slot")
    (3786 . "set up a logical replication slot")
    (3878 . "advance logical replication slot")
    (1993 . "get description for object id and shared catalog name")
    (2168 . "total disk space usage for the specified database")
    (2254 . "current user privilege on database by database name")
    (2255 . "current user privilege on database by database oid")
    (2262 . "user privilege on language by username, language name")
    (2263 . "user privilege on language by username, language oid")
    (2264 . "user privilege on language by user oid, language name")
    (2265 . "user privilege on language by user oid, language oid")
    (2266 . "current user privilege on language by language name")
    (2267 . "current user privilege on language by language oid")
    (2557 . "convert int4 to boolean")
    (2558 . "convert boolean to int4")
    (2971 . "convert boolean to text")
    (3556 . "convert jsonb to boolean")
    (3449 . "convert jsonb to numeric")
    (3450 . "convert jsonb to int2")
    (3451 . "convert jsonb to int4")
    (3452 . "convert jsonb to int8")
    (3453 . "convert jsonb to float4")
    (2580 . "convert jsonb to float8")
    (2288 . "convert a long int to a human readable text using size units")
    (3778 . "tablespace location")
    (2322 . "total disk space usage for the specified tablespace")
    (2323 . "total disk space usage for the specified tablespace")
    (2324 . "total disk space usage for the specified database")
    (2709 . "current user privilege on role by role name")
    (2710 . "current user privilege on role by role oid")
    (3166 . "convert a numeric to a human readable text using size units")
    (3334 . "convert a size in human-readable format with size units into bytes")
    (1662 . "trigger description")
    (2730 . "trigger description with pretty-print option")
    (1644 . "referential integrity FOREIGN KEY ... REFERENCES")
    (1645 . "referential integrity FOREIGN KEY ... REFERENCES")
    (1646 . "referential integrity ON DELETE CASCADE")
    (1647 . "referential integrity ON UPDATE CASCADE")
    (1648 . "referential integrity ON DELETE RESTRICT")
    (1649 . "referential integrity ON UPDATE RESTRICT")
    (1650 . "referential integrity ON DELETE SET NULL")
    (1651 . "referential integrity ON UPDATE SET NULL")
    (1652 . "referential integrity ON DELETE SET DEFAULT")
    (1653 . "referential integrity ON UPDATE SET DEFAULT")
    (1654 . "referential integrity ON DELETE NO ACTION")
    (1655 . "referential integrity ON UPDATE NO ACTION")
    (376 . "split delimited text, with null string")
    (384 . "concatenate array elements, using delimiter and null string, into text")
    (394 . "split delimited text")
    (395 . "concatenate array elements, using delimiter, into text")
    (1640 . "select statement of a view")
    (1641 . "select statement of a view")
    (2505 . "select statement of a view with pretty-print option")
    (2506 . "select statement of a view with pretty-print option")
    (3159 . "select statement of a view with pretty-printing and specified line wrapping")
    (747 . "array dimensions")
    (748 . "number of array dimensions")
    (3179 . "array cardinality")
    (3277 . "returns an offset of value in array")
    (3278 . "returns an offset of value in array with start index")
    (3279 . "returns an array of offsets of some value in array")
    (3167 . "remove any occurrences of an element from an array")
    (3168 . "replace any occurrences of an element in an array")
    (2091 . "array lower dimension")
    (2092 . "array upper dimension")
    (2176 . "array length")
    (3153 . "map array to json")
    (3154 . "map array to json with optional pretty printing")
    (3155 . "map row to json")
    (3156 . "map row to json with optional pretty printing")
    (3176 . "map input to json")
    (3787 . "map input to jsonb")
    (3305 . "Set part of a jsonb")
    (3579 . "Insert value into a jsonb")
    (3198 . "build a json array from any inputs")
    (3199 . "build an empty json array")
    (3200 . "build a json object from pairwise key/value inputs")
    (3201 . "build an empty json object")
    (3271 . "build a jsonb array from any inputs")
    (3272 . "build an empty jsonb array")
    (3273 . "build a jsonb object from pairwise key/value inputs")
    (3274 . "build an empty jsonb object")
    (3956 . "length of json array")
    (3207 . "length of jsonb array")
    (3968 . "get the type of a json value")
    (3210 . "get the type of a jsonb value")
    (2331 . "expand array to set of rows")
    (1066 . "non-persistent series generator")
    (1067 . "non-persistent series generator")
    (1068 . "non-persistent series generator")
    (1069 . "non-persistent series generator")
    (3259 . "non-persistent series generator")
    (3260 . "non-persistent series generator")
    (1643 . "index description")
    (2507 . "index description (full create statement or single expression) with pretty-print option")
    (1387 . "constraint description")
    (2508 . "constraint description with pretty-print option")
    (1716 . "deparse an encoded expression")
    (2509 . "deparse an encoded expression with pretty-print option")
    (720 . "octet length")
    (721 . "get byte")
    (722 . "set byte")
    (723 . "get bit")
    (724 . "set bit")
    (3032 . "get bit")
    (3033 . "set bit")
    (2963 . "hash")
    (3412 . "hash")
    (749 . "substitute portion of string")
    (752 . "substitute portion of string")
    (2325 . "disk space usage for the main fork of the specified table or index")
    (2332 . "disk space usage for the specified fork of a table or index")
    (2999 . "filenode identifier of relation")
    (3034 . "file path of relation")
    (1573 . "source text of a rule")
    (2504 . "source text of a rule with pretty-print option")
    (1282 . "quote an identifier for usage in a querystring")
    (3454 . "relation OID for filenode and tablespace")
    (2997 . "disk space usage for the specified table, including TOAST, free space and visibility map")
    (2998 . "disk space usage for all indexes attached to the specified table")
    (2286 . "total disk space usage for the specified table and associated indexes")
    (2026 . "statistics: current backend PID")
    (5059 . "get current transaction ID")
    (5060 . "get current transaction ID")
    (875 . "trim selected characters from left end of string")
    (881 . "trim spaces from left end of string")
    (6195 . "trim selected bytes from left end of string")
    (876 . "trim selected characters from right end of string")
    (882 . "trim spaces from right end of string")
    (6196 . "trim selected bytes from right end of string")
    (884 . "trim selected characters from both ends of string")
    (885 . "trim spaces from both ends of string")
    (2015 . "trim selected bytes from both ends of string")
    (849 . "position of substring")
    (1404 . "substitute portion of string")
    (1405 . "substitute portion of string")
    (3030 . "substitute portion of bitstring")
    (3031 . "substitute portion of bitstring")
    (1681 . "bitstring length")
    (1682 . "octet length")
    (1810 . "length in bits")
    (1811 . "length in bits")
    (1812 . "length in bits")
    (6162 . "number of set bits")
    (6163 . "number of set bits")
    (870 . "lowercase")
    (871 . "uppercase")
    (872 . "capitalize each word")
    (1317 . "length")
    (1369 . "character length")
    (1374 . "octet length")
    (1381 . "character length")
    (2010 . "octet length")
    (936 . "extract portion of string")
    (937 . "extract portion of string")
    (940 . "modulus")
    (941 . "modulus")
    (947 . "modulus")
    (1081 . "format a type oid and atttypmod to canonical SQL")
    (1215 . "get description for object id and catalog name")
    (1216 . "get description for table column")
    (1194 . "base 10 logarithm")
    (1340 . "base 10 logarithm")
    (1341 . "natural logarithm")
    (1342 . "round to nearest integer")
    (1343 . "truncate to integer")
    (1344 . "square root")
    (1345 . "cube root")
    (1346 . "exponentiation")
    (1347 . "natural exponential (e^x)")
    (1368 . "exponentiation")
    (1376 . "factorial")
    (1394 . "absolute value")
    (1395 . "absolute value")
    (1396 . "absolute value")
    (1397 . "absolute value")
    (1398 . "absolute value")
    (1481 . "base 10 logarithm")
    (1597 . "convert encoding id to encoding name")
    (1598 . "random value")
    (1600 . "arcsine")
    (1601 . "arccosine")
    (1602 . "arctangent")
    (1603 . "arctangent, two arguments")
    (1604 . "sine")
    (1605 . "cosine")
    (1606 . "tangent")
    (1607 . "cotangent")
    (1608 . "radians to degrees")
    (1609 . "degrees to radians")
    (1610 . "PI")
    (1642 . "role name by OID (with fallback)")
    (1705 . "absolute value")
    (1706 . "sign of value")
    (1707 . "value rounded to 'scale'")
    (1708 . "value rounded to 'scale' of zero")
    (1709 . "value truncated to 'scale'")
    (1710 . "value truncated to 'scale' of zero")
    (1711 . "nearest integer >= value")
    (1712 . "nearest integer <= value")
    (1728 . "modulus")
    (1730 . "square root")
    (1732 . "natural exponential (e^x)")
    (1734 . "natural logarithm")
    (1736 . "logarithm base m of n")
    (1738 . "exponentiation")
    (1741 . "base 10 logarithm")
    (1973 . "trunc(x/y)")
    (2012 . "extract portion of string")
    (2013 . "extract portion of string")
    (2014 . "position of substring")
    (2073 . "extract text matching regular expression")
    (2074 . "extract text matching SQL regular expression")
    (2079 . "is table visible in search path?")
    (2080 . "is type visible in search path?")
    (2081 . "is function visible in search path?")
    (2098 . "definition of a function")
    (2162 . "argument list of a function")
    (2165 . "result type of a function")
    (2167 . "nearest integer >= value")
    (2169 . "exponentiation")
    (2232 . "identity argument list of a function")
    (2308 . "nearest integer >= value")
    (2309 . "nearest integer <= value")
    (2310 . "sign of value")
    (2320 . "nearest integer >= value")
    (2462 . "hyperbolic sine")
    (2463 . "hyperbolic cosine")
    (2464 . "hyperbolic tangent")
    (2465 . "inverse hyperbolic sine")
    (2466 . "inverse hyperbolic cosine")
    (2467 . "inverse hyperbolic tangent")
    (2731 . "arcsine, degrees")
    (2732 . "arccosine, degrees")
    (2733 . "arctangent, degrees")
    (2734 . "arctangent, two arguments, degrees")
    (2735 . "sine, degrees")
    (2736 . "cosine, degrees")
    (2737 . "tangent, degrees")
    (2738 . "cotangent, degrees")
    (1596 . "less-equal-greater")
    (1672 . "less-equal-greater")
    (5051 . "equal image")
    (1619 . "type of the argument")
    (1264 . "convert encoding name to encoding id")
    (1039 . "encoding name of current database")
    (3815 . "is collation visible in search path?")
    (6311 . "system user name")
    (2069 . "adjust timestamp to new time zone")
    (2070 . "adjust timestamp to new time zone")
    (1159 . "adjust timestamp to new time zone")
    (1026 . "adjust timestamp to new time zone")
    (2037 . "adjust time with time zone to new zone")
    (2038 . "adjust time with time zone to new zone")
    (6335 . "adjust timestamp to local time zone")
    (6334 . "adjust timestamp to local time zone")
    (6336 . "adjust time to local time zone")
    (6202 . "extract field from timestamp")
    (6203 . "extract field from timestamp with time zone")
    (6204 . "extract field from interval")
    (6199 . "extract field from date")
    (6200 . "extract field from time")
    (6201 . "extract field from time with time zone")
    (4350 . "Unicode normalization")
    (4351 . "check Unicode normalization")
    (3539 . "format text message")
    (3540 . "format text message")
    (89 . "PostgreSQL version string")
    (2560 . "postmaster start time")
    (2849 . "current wal write location")
    (2852 . "current wal insert location")
    (2851 . "wal filename, given a wal location")
    (3165 . "difference in bytes, given two wal locations")
    (3073 . "true if wal replay is paused")
    (1137 . "get wal replay pause state")
    (3330 . "current wal flush location")
    (3810 . "true if server is in recovery")
    (3820 . "current wal flush location")
    (3821 . "last wal replay location")
    (3830 . "timestamp of last replay xact")
    (1574 . "sequence next value")
    (1575 . "sequence current value")
    (1576 . "set sequence value")
    (1765 . "set sequence value and is_called status")
    (861 . "name of the current database")
    (1402 . "current schema name")
    (1403 . "current schema search list")
    (1621 . "convert int4 to char")
    (877 . "extract portion of string")
    (883 . "extract portion of string")
    (2085 . "extract portion of string")
    (2086 . "extract portion of string")
    (2943 . "get current transaction ID")
    (3809 . "export a snapshot")
    (3479 . "convert proname to regprocedure")
    (3494 . "convert proname to regproc")
    (3493 . "convert type name to regtype")
    (3476 . "convert operator name to regoperator")
    (4086 . "convert namespace name to regnamespace")
    (4195 . "convert classname to regcollation")
    (6120 . "oid of replica identity index if any")
    (6121 . "returns whether a relation can be part of a publication")
    (6174 . "extended statistics columns")
    (2082 . "is operator visible in search path?")
    (2083 . "is opclass visible in search path?")
    (3829 . "is opfamily visible in search path?")
    (5044 . "greatest common divisor")
    (5045 . "greatest common divisor")
    (5046 . "least common multiple")
    (5047 . "least common multiple")
    (5048 . "greatest common divisor")
    (5049 . "least common multiple")
    (2077 . "SHOW X as a function")
    (3294 . "SHOW X as a function, optionally no error for missing variable")
    (2078 . "SET X as a function")
    (6339 . "random integer in range")
    (6340 . "random bigint in range")
    (6341 . "random numeric in range")
    (6431 . "random date in range")
    (6432 . "random timestamp in range")
    (6433 . "random timestamptz in range"))
  "Bootstrap pg_proc descriptions for native signatures, from pg_proc.dat.")

(setf +native-procedure-descriptions+
      (append +native-procedure-descriptions+
              (loop for (nil nil nil oid nil nil description) in +native-aggregate-window-signatures+
                    collect (cons oid description))))

(setf +native-procedure-descriptions+
      (append +native-procedure-descriptions+
              (loop for (operator . oids) in '(("%" 155 156 945 1729)
                                               ("@" 207 221 1230 1251 1253 1704)
                                               ("|/" 230) ("||/" 231) ("^" 232 1739)
                                               ("=" 1718) ("<>" 1719) (">" 1720)
                                               (">=" 1721) ("<" 1722) ("<=" 1723)
                                               ("+" 1724 1915) ("-" 1725 1771)
                                               ("*" 1726) ("/" 1727)
                                               ("&" 1892 1898 1904) ("|" 1893 1899 1905)
                                               ("#" 1894 1900 1906) ("~" 1895 1901 1907)
                                               ("<<" 1896 1902 1908) (">>" 1897 1903 1909))
                    append (loop for oid in oids
                                 collect (cons oid (format nil "implementation of ~a operator"
                                                           operator))))
              (loop for (oid nil operator join-p description) in +sql-operator-estimators+
                    collect (cons oid
                                  (or description
                                      (format nil "~a selectivity of ~a and related operators~a"
                                              (if join-p "join" "restriction") operator
                                              (if (member operator '("=" "<>") :test #'string=)
                                                  "" " on scalar datatypes")))))))

(setf +native-procedure-descriptions+
      (append +native-procedure-descriptions+
              (loop for (nil operator nil nil nil oid) in +sql-catalog-bit-binary-operators+
                    collect (cons oid (format nil "implementation of ~a operator" operator)))))

(defparameter +sql-type-descriptions+
  '((16 . "boolean, format 't'/'f'")
    (17 . "variable-length string, binary values escaped")
    (18 . "single character")
    (19 . "63-byte type for storing system identifiers")
    (20 . "~18 digit integer, 8-byte storage")
    (21 . "-32 thousand to 32 thousand, 2-byte storage")
    (22 . "array of int2, used in system tables")
    (23 . "-2 billion to 2 billion integer, 4-byte storage")
    (24 . "registered procedure")
    (25 . "variable-length string, no limit specified")
    (26 . "object identifier(oid), maximum 4 billion")
    (28 . "transaction id")
    (30 . "array of oids, used in system tables")
    (114 . "JSON stored as text")
    (194 . "string representing an internal node tree")
    (269 . "pseudo-type for the result of a table AM handler function")
    (325 . "pseudo-type for the result of an index AM handler function")
    (700 . "single-precision floating point number, 4-byte storage")
    (701 . "double-precision floating point number, 8-byte storage")
    (705 . "pseudo-type representing an undetermined type")
    (869 . "IP address/netmask, host address, netmask optional")
    (1033 . "access control list")
    (1043 . "'varchar(length)' non-blank-padded string, variable storage length")
    (1082 . "date")
    (1083 . "time of day")
    (1114 . "date and time")
    (1184 . "date and time with time zone")
    (1186 . "time interval, format 'number units ...'")
    (1266 . "time of day with time zone")
    (1560 . "fixed-length bit string")
    (1562 . "variable-length bit string")
    (1700 . "'numeric(precision, scale)' arbitrary precision number")
    (2202 . "registered procedure (with args)")
    (2204 . "registered operator (with args)")
    (2205 . "registered class")
    (2206 . "registered type")
    (2249 . "pseudo-type representing any composite type")
    (2275 . "C-style string")
    (2276 . "pseudo-type representing any type")
    (2277 . "pseudo-type representing a polymorphic array type")
    (2278 . "pseudo-type for the result of a function with no real result")
    (2281 . "pseudo-type representing an internal data structure")
    (2283 . "pseudo-type representing a polymorphic base type")
    (2776 . "pseudo-type representing a polymorphic base type that is not an array")
    (2950 . "UUID")
    (3220 . "PostgreSQL LSN")
    (3802 . "Binary JSON")
    (4089 . "registered namespace")
    (5069 . "full transaction id")
    (5077 . "pseudo-type representing a polymorphic common type")
    (5078 . "pseudo-type representing an array of polymorphic common type elements")
    (6437 . "object identifier(oid8), 8 bytes"))
  "Bootstrap descriptions for admitted catalog types from pg_type.dat.")

(defun sql-object-description (oid catalog)
  "Look up a visible stored comment or the bootstrap description of a catalog object."
  (or (cond ((and (string= catalog "pg_proc") (sql-native-procedure-by-oid oid))
             (or (cdr (assoc oid +native-procedure-descriptions+))
                 (ninth (assoc oid +language-support-procedures+))
                 (let ((cast (find oid +sql-scalar-cast-functions+ :key #'fourth)))
                   (when cast
                     (or (ninth cast)
                         (format nil "convert ~a to ~a"
                                 (string-downcase (symbol-name (second cast)))
                                 (string-downcase (symbol-name (third cast)))))))
                 (third (assoc oid +native-planner-support+))
                 (eighth (find oid +sql-supported-access-methods+ :key #'fourth))
                 (case (fourth (find oid +sql-btree-support+ :key #'fifth))
                   (1 "less-equal-greater")
                   (2 "sort support")
                   (3 "window RANGE support")
                   (6 "skip support"))))
            ((string= catalog "pg_proc")
             (let ((routine (sql-stored-routine-by-oid oid)))
               (when routine (pg-routine-description routine))))
            ((string= catalog "pg_am")
             (seventh (assoc oid +sql-supported-access-methods+)))
            ((string= catalog "pg_language")
             (ninth (find oid +sql-language-catalog+ :key #'second)))
            ((string= catalog "pg_operator")
             (sql-operator-description oid))
            ((string= catalog "pg_type")
             (cdr (assoc oid +sql-type-descriptions+)))
            ((string= catalog "pg_namespace")
             (case oid
               (11 "system catalog schema")
               (99 "reserved schema for TOAST tables")
               (2200 "standard public schema")))
            ((string= catalog "pg_collation")
             (sixth (assoc oid +sql-supported-collations+))))
      +null+))

(defun sql-description-rows ()
  "Expose stored and bootstrap comments for objects visible in the projected catalogs."
  (flet ((row (oid catalog classoid)
           (let ((description (sql-object-description oid catalog)))
             (unless (eq description +null+)
               (vector oid classoid 0 description)))))
    (nconc
     (let ((classoid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_proc"))))
       (let ((rows (loop for (nil nil oid) in +native-procedure-metadata+
                         for description-row = (row oid "pg_proc" classoid)
                         when description-row collect description-row)))
         (with-write-lock
           (catalog-map-visible-relations
            (lambda (signature routine)
              (declare (ignore signature))
              (when (pg-routine-description routine)
                (push (vector (pg-routine-oid routine) classoid 0 (pg-routine-description routine)) rows)))
            (current-database) :routine))
         rows))
     (loop for (catalog rows) in '(("pg_operator" sql-operator-rows)
                                   ("pg_type" sql-type-rows)
                                   ("pg_namespace" sql-namespace-rows)
                                   ("pg_collation" sql-collation-rows)
                                   ("pg_am" sql-access-method-rows)
                                   ("pg_language" sql-language-rows))
           for classoid = (sql-system-relation-descriptor-oid (sql-system-relation-definition catalog))
           nconc (loop for object in (funcall rows)
                       for description-row = (row (aref object 0) catalog classoid)
                       when description-row collect description-row)))))

(defun sql-column-description (relation-oid attribute-number)
  "Return NULL while column comments are absent from the supported catalog."
  (declare (ignore relation-oid attribute-number))
  +null+)

(defun sql-native-signature-type-oid (type)
  (or (second (assoc (if (eq type :any) :variadic-any type) +sql-catalog-pseudotypes+))
      (type-oid type)))

(defparameter *native-procedure-entries-by-name*
  (let ((entries (make-hash-table :test #'equal)))
    (dolist (entry (reverse +native-procedure-metadata+) entries)
      (push entry (gethash (first entry) entries))))
  "Canonical catalog metadata grouped by name in registry order.")

(defun native-procedure-entry (name types)
  "Return catalog metadata for one canonical input signature."
  (find types (gethash name *native-procedure-entries-by-name*) :test #'equal :key #'second))

(defun native-procedure-cost (entry)
  "Return pg_proc.procost in cpu_operator_cost units for a known signature."
  (when entry (or (eighth entry) 1.0f0)))

(defun find-scalar-builtin-signature (name types)
  "Find an executable native descriptor for an exact input signature."
  (find types (gethash name *scalar-builtin-descriptors*)
        :test #'equal :key #'scalar-builtin-argument-types))

(defparameter *native-default-call-candidates*
  (let ((candidates (make-hash-table :test #'equal)))
    (loop for (name types nil nil nil nil nil nil nil defaults) in +native-procedure-metadata+
          when defaults
            do (let ((builtin (find-scalar-builtin-signature name types)))
                 ;; The argument layout binder projects named descriptors itself.
                 (unless (scalar-builtin-named-parameters (list builtin))
                   (loop for omitted on defaults
                         for arity from 0
                         when (every #'identity omitted)
                           do (let ((candidate (copy-scalar-builtin builtin)))
                                (setf (scalar-builtin-argument-types candidate) (subseq types 0 arity)
                                      (scalar-builtin-omitted-defaults candidate) omitted
                                      (scalar-builtin-canonical-argument-types candidate) types)
                                (push candidate (gethash name candidates)))))))
    candidates)
  "Projected call arities derived from native defaults. Catalog and evaluation
use the canonical descriptors; only overload resolution uses these projections.")

(defparameter +native-aggregate-window-descriptors+
  (loop for (name types result oid nil nil nil volatility) in +native-aggregate-window-signatures+
        ;; pg_proc.dat marks ntile through nth_value strict.
        collect (make-scalar-builtin :name name :argument-types types :result-type result
                                     :strict-p (<= 3105 oid 3114)
                                     :volatility (or volatility :immutable) :implicit-arguments-p t))
  "Stable catalog descriptors for calls executed by aggregate and window plans.")

(defun find-native-aggregate-window-descriptor (name types)
  (find-if (lambda (descriptor)
             (and (string= name (scalar-builtin-name descriptor))
                  (equal types (scalar-builtin-argument-types descriptor))))
           +native-aggregate-window-descriptors+))

(defparameter +btree-internal-descriptors+
  (loop for (nil nil nil number nil name) in +sql-btree-support+
        when (member number '(2 6))
          collect (cons name (make-scalar-builtin :name name :argument-types '(:internal)
                                                  :result-type :void :volatility :immutable
                                                  :strict-p t)))
  "Catalog identities for internal sort and skip callbacks.")

(defparameter +access-method-handler-descriptors+
  (loop for (nil nil nil nil name result) in +sql-supported-access-methods+
        collect (cons name (make-scalar-builtin :name name :argument-types '(:internal)
                                                :result-type result :volatility :volatile :strict-p t)))
  "Catalog identities for internal access method handlers.")

(defparameter +language-support-descriptors+
  (loop for (nil name types result nil volatility strict-p) in +language-support-procedures+
        collect (cons name (make-scalar-builtin :name name :argument-types types
                                                :result-type result :volatility volatility
                                                :strict-p strict-p)))
  "Descriptors for language support procedure signatures in pg_proc.")

(defparameter +ri-trigger-procedure-descriptor+
  (make-scalar-builtin :result-type :trigger :volatility :volatile :strict-p t)
  "Catalog properties of internal referential callbacks, outside callable resolution.")

(defun sql-native-catalog-descriptor (name types)
  "Look up procedure catalog properties, including internal-only routines."
  (or (find-native-aggregate-window-descriptor name types)
      (find-scalar-builtin-signature name types)
      (let ((descriptor (cdr (assoc name +language-support-descriptors+ :test #'string=))))
        (when (and descriptor (equal types (scalar-builtin-argument-types descriptor)))
          descriptor))
      (and (null types)
           (find name +sql-ri-trigger-procedures+ :key #'second :test #'string=)
           +ri-trigger-procedure-descriptor+)
      (and (equal types '(:internal))
           (or (cdr (assoc name +native-planner-support-descriptors+ :test #'string=))
               (cdr (assoc name +btree-internal-descriptors+ :test #'string=))
               (cdr (assoc name +access-method-handler-descriptors+ :test #'string=))))
      (and (member :internal types)
           (find name +sql-operator-estimators+ :key #'second :test #'string=)
           +sql-estimator-catalog-descriptor+)))

(defparameter *native-procedures-by-oid*
  (let ((procedures (make-hash-table)))
    (dolist (entry +native-procedure-metadata+ procedures)
      (destructuring-bind (name types oid &rest properties) entry
        (declare (ignore properties))
        (let ((builtin (sql-native-catalog-descriptor name types)))
          (when builtin
            (setf (gethash oid procedures) (cons builtin entry)))))))
  "Associate admitted native procedure OIDs with their descriptors and metadata.")

(defun sql-native-procedure-by-oid (oid)
  "Return a native descriptor and its pg_proc metadata for OID."
  (let ((procedure (gethash oid *native-procedures-by-oid*)))
    (values (car procedure) (cdr procedure))))

(defun native-builtin-output-fields (builtin)
  "Describe catalog OUT parameters for scalar as well as record results."
  (or (scalar-builtin-catalog-output-fields builtin)
      (scalar-builtin-record-fields builtin)))

(defun sql-rewind-routine-acl (grant roles)
  "Render restricted EXECUTE ACLs from the same grants used by file evaluators."
  (if grant
      (sql-routine-metadata-array
       :aclitem
       (cons "postgres=X/postgres"
             (loop for role in roles
                   for name = (pg-role-name role)
                   when (and (not (string= name "postgres"))
                             (member grant (pg-role-function-grants role)))
                     collect (format nil "~a=X/postgres"
                                     (sql-acl-name-output name)))))
      +null+))

(defun sql-native-procedure-kind (oid)
  "Return the native pg_proc kind code when the OID is registered."
  (nth 11 (nth-value 1 (sql-native-procedure-by-oid oid))))

(defun sql-native-routine-identity-override (oid database transaction)
  "Read an OID's private or published native identity override."
  (when database
    (if (and transaction (eq database (catalog-transaction-database transaction)))
        (catalog-transaction-lookup transaction :native-routine-namespace oid)
        (gethash oid (database-native-routine-namespaces database)))))

(defun native-routine-override-namespace (override)
  "Read the namespace from a legacy move or a move/rename override."
  (or (if (consp override) (car override) override) 11))

(defun sql-native-routine-visible-identity
    (oid canonical-name &optional (database (and *backend* *catalog* (current-database)))
                          (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Return the visible SQL name and namespace from one catalog lookup."
  (let ((override (sql-native-routine-identity-override oid database transaction)))
    (values (if (consp override) (cdr override) canonical-name)
            (native-routine-override-namespace override))))

(defun sql-native-routine-visible-name
    (oid canonical-name &optional (database (and *backend* *catalog* (current-database)))
                          (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Return the current catalog name while retaining the canonical dispatch name."
  (values (sql-native-routine-visible-identity oid canonical-name database transaction)))

(defun sql-native-routine-namespace-oid
    (oid &optional (database (and *backend* *catalog* (current-database)))
           (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Read the native routine's transaction-visible namespace, defaulting to pg_catalog."
  (nth-value 1 (sql-native-routine-visible-identity oid nil database transaction)))

(defun visible-native-procedure-entries
    (name &optional (database (and *backend* *catalog* (current-database)))
            (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Return canonical metadata for the native OIDs currently named NAME."
  (let ((entries (gethash name *native-procedure-entries-by-name*)))
    (when (and database
               (or (plusp (hash-table-count (database-native-routine-namespaces database)))
                   (and transaction (eq database (catalog-transaction-database transaction)))))
      (setf entries
            (remove-if (lambda (entry)
                         (consp (sql-native-routine-identity-override (third entry) database transaction)))
                       entries))
      (catalog-map-visible-relations
       (lambda (oid override)
         (when (and (consp override) (string= name (cdr override)))
           (let ((entry (nth-value 1 (sql-native-procedure-by-oid oid))))
             (when entry (push entry entries)))))
       database :native-routine-namespace nil transaction))
    entries))

(defun validate-native-routine-namespace-signature (oid database)
  "Check the resulting native signature against both routine catalogs."
  (multiple-value-bind (routine metadata) (sql-native-procedure-by-oid oid)
    (unless routine (ereport "XX000" "native routine OID ~d is missing from the catalog" oid))
    (destructuring-bind (canonical-name types &rest properties) metadata
      (declare (ignore properties))
      (let* ((name (sql-native-routine-visible-name oid canonical-name database nil))
             (namespace (sql-native-routine-namespace-oid oid database nil))
             (signature (mapcar #'sql-native-signature-type-oid types)))
        (labels ((same-signature-p (candidate-types)
                   (equal signature (mapcar #'sql-native-signature-type-oid candidate-types)))
                 (conflict ()
                   (ereport "40001" "native routine ~a has a conflicting catalog signature" name)))
          (dolist (entry (visible-native-procedure-entries name database nil))
            (destructuring-bind (candidate-name candidate-types candidate-oid &rest properties) entry
              (declare (ignore candidate-name properties))
              (when (and (/= oid candidate-oid)
                         (eql namespace (sql-native-routine-namespace-oid candidate-oid database nil))
                         (same-signature-p candidate-types)
                         (sql-native-procedure-by-oid candidate-oid))
                (conflict))))
          (maphash (lambda (key stored)
                     (let ((matches (and (string= name (pg-routine-name stored))
                                         (eql namespace (sql-namespace-oid (pg-routine-schema stored)))
                                         (same-signature-p (pg-routine-argument-types stored)))))
                       (when (if (= oid (pg-routine-oid stored))
                                 (not (and matches (equal key (list (pg-routine-schema stored) name types))))
                                 matches)
                         (conflict))))
                   (database-routines database)))))))

(defun sql-native-procedure-rows (roles &optional replaced-oids)
  "Project native routine metadata under its visible catalog identity."
  (loop with database = (and *backend* *catalog* (current-database))
        with transaction = (and *backend* (backend-catalog-transaction *backend*))
        for entry in +native-procedure-metadata+
        for (name types oid source parallel names language nil rows defaults leakproof-p kind) = entry
        for builtin = (sql-native-procedure-by-oid oid)
        when (and builtin (not (and replaced-oids (gethash oid replaced-oids))))
          collect
          (let* ((argument-oids (map 'vector #'sql-native-signature-type-oid types))
                 (variadic-type (or (scalar-builtin-catalog-variadic-element-type builtin)
                                    (when (member :variadic-any types) :variadic-any)))
                 (variadic-oid (if variadic-type (sql-native-signature-type-oid variadic-type) 0))
                 (fields (native-builtin-output-fields builtin))
                 (all-oids (when (or variadic-type fields)
                             (concatenate 'vector argument-oids
                                          (mapcar (lambda (field)
                                                    (sql-native-signature-type-oid (second field)))
                                                  fields))))
                 (modes (when all-oids
                          (append (loop for tail on types
                                        collect (char-code (if (and variadic-type (null (rest tail)))
                                                               #\v #\i)))
                                  (make-list (length fields) :initial-element (char-code #\o)))))
                 (all-names (append names (mapcar #'first fields))))
            (vector oid (sql-native-routine-visible-name oid name database transaction)
                    (sql-native-routine-namespace-oid oid database transaction) +bootstrap-role-oid+
                    (sql-routine-language-oid (or language :internal)) (native-procedure-cost entry) (or rows 0.0f0)
                    variadic-oid
                    (or (loop for (support-oid nil nil . supported-oids) in +native-planner-support+
                              when (member oid supported-oids) return support-oid)
                        0)
                    (char-code (or kind #\f)) nil leakproof-p
                    ;; The file evaluator checks EXECUTE before returning NULL.
                    (or (scalar-builtin-strict-p builtin)
                        (not (null (scalar-builtin-rewind-file-grant builtin))))
                    (not (null rows))
                    (char-code (ecase (scalar-builtin-volatility builtin)
                                 (:immutable #\i) (:stable #\s) (:volatile #\v)))
                    (char-code (or parallel #\s))
                    (length types) (count-if #'identity defaults)
                    (sql-native-signature-type-oid
                     (if (scalar-builtin-record-fields builtin) :record (scalar-builtin-result-type builtin)))
                    (make-sql-oidvector argument-oids)
                    (if all-oids (sql-routine-metadata-array :oid all-oids) +null+)
                    (if modes (sql-routine-metadata-array :char modes) +null+)
                    (if all-names (sql-routine-metadata-array :text all-names) +null+)
                    (sql-routine-default-list-sql types defaults)
                    +null+ source +null+
                    (or (when (eq language :sql) (sql-native-function-deparsed-body oid nil)) +null+)
                    +null+
                    (sql-rewind-routine-acl (scalar-builtin-rewind-file-grant builtin) roles)))))
