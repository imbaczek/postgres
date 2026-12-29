;;;; analyze-builtin-calls.lisp -- Scalar builtin execution, overload resolution, and call analysis.

(in-package #:pg)

(defun scalar-builtin-iterator (builtin)
  (when builtin
    (let ((evaluator (scalar-builtin-evaluator builtin)))
      (when (and (consp evaluator) (eq (car evaluator) :iterator))
        (second evaluator)))))

(defun eval-scalar-builtin (builtin arguments first-argument call)
  (if (and (scalar-builtin-strict-p builtin) (member +null+ arguments))
      +null+
      (let ((evaluator (scalar-builtin-evaluator builtin)))
        (if (consp evaluator)
            (ecase (car evaluator)
              (:typed-first (apply (cdr evaluator) (expr-type first-argument) arguments))
              (:call (funcall (second evaluator) call arguments))
              (:named (apply (second evaluator) arguments)))
            (apply evaluator arguments)))))

(defun scalar-builtin-match-p (builtin arguments)
  (let ((types (scalar-builtin-argument-types builtin))
        (policy (scalar-builtin-implicit-arguments-p builtin)))
    (and (= (length arguments) (length types))
         (or (not (eq policy :array-comparison))
             (some #'in-unknown-constant-p arguments)
             (eq (expr-type (first arguments)) (expr-type (second arguments))))
         (loop for argument in arguments for type in types for position from 0
               always (cond ((eq policy :admin) (admin-arg-coercible-p argument type))
                            ((and (eq policy :sequence) (zerop position))
                             (if (in-unknown-constant-p argument)
                                 (eq type :regclass)
                                 (or (eq (expr-type argument) type)
                                     (and (eq type :regclass)
                                          (eq (first argument) :const)
                                          (get-properties (cddr argument)
                                                          '(:view-sequence-oid :view-nonsequence-oid
                                                            :view-missing-regclass-oid))))))
                            ((eq policy :identity) (or (eq type :any) (eq (expr-type argument) type)))
                            ((in-unknown-constant-p argument) t)
                            ((member type '(:any :anyelement :anycompatible)) t)
                            ((eq type :anynonarray)
                             (let ((input-type (expr-type argument)))
                               (not (or (member input-type '(:int2vector :oidvector))
                                        (sql-array-element-type input-type)))))
                            ((member type '(:anyarray :anycompatiblearray))
                             (or (eq (expr-type argument) :int2vector)
                                 (and (eq (expr-type argument) :oidvector)
                                      (or (member policy '(:array-shape :array-comparison :array-search))
                                          (eq (scalar-builtin-result-type builtin) :anyelement)))
                                 (sql-array-element-type (expr-type argument))))
                            (policy (sql-implicit-coercion-p (expr-type argument) type))
                            (t (eq (expr-type argument) type)))))))

(declaim (inline resolve-callable-candidate))

(defun select-ranked-callable (name candidates arguments &optional argument-names procedure-p missing-hint)
  "Return the unique winning candidate or report the corresponding lookup error."
  (cond ((null candidates)
         (ereport "42883" "~:[function~;procedure~] ~a(~a) does not exist"
                  procedure-p name (call-signature arguments argument-names)
                  :hint missing-hint))
        ((rest candidates)
         (ereport "42725" "~:[function~;procedure~] ~a(~a) is not unique"
                  procedure-p name (call-signature arguments argument-names)
                  :hint (when procedure-p "You might need to add explicit type casts.")))
        (t (first candidates))))

(defun resolve-scalar-builtin (name candidates arguments)
  "Resolve viable native signatures using the shared callable ranking."
  (let ((viable (if (rest candidates)
                    (remove-if-not (lambda (candidate) (scalar-builtin-match-p candidate arguments))
                                   candidates)
                    (and candidates (scalar-builtin-match-p (first candidates) arguments) candidates))))
    (select-ranked-callable
     name (rank-routine-input-candidates viable arguments #'scalar-builtin-argument-types #'scalar-builtin-p)
     arguments)))

(defun coerce-scalar-builtin-argument (argument type)
  "Coerce a resolved input, retaining the concrete type for polymorphic arrays."
  (cond
    ((eq type :anyelement) (check-json-conversion-input argument))
    ((eq type :anyarray)
     ;; Scalar decorations are rejected after lookup and before polymorphic resolution.
     (when (and (in-unknown-constant-p argument) (not *defer-function-constant-coercion-p*))
       (ereport "42804" "could not determine polymorphic type because input has type unknown"))
     argument)
    ((and (eq type :oid) (member (expr-type argument) '(:int2 :int4 :int8)))
     (coerce-numeric-expression-to-oid argument))
    (t (coerce-common-expression argument type))))

(defun catalog-vector-as-array (input)
  "Adapt catalog vectors to array expressions while retaining their zero lower bound."
  (case (expr-type input)
    (:int2vector (list :cast input :type :int2-array :typmod -1))
    (:oidvector (list :cast input :type :oid-array :typmod -1))
    (otherwise input)))

(defun array-comparison-input-type (arguments)
  "Resolve the shared concrete type of two anyarray inputs."
  (let ((known (find-if-not #'in-unknown-constant-p arguments)))
    (unless known
      (ereport "42804" "could not determine polymorphic type because input has type unknown"))
    (expr-type known)))

(defun coerce-array-comparison-inputs (arguments)
  "Coerce unknowns to the concrete argument type, retaining catalog vector bounds."
  (if *defer-function-constant-coercion-p*
      arguments
      (let ((type (array-comparison-input-type arguments)))
        (mapcar (lambda (argument)
                  (catalog-vector-as-array (coerce-in-constant argument type)))
                arguments))))

(defun eval-native-array-comparison (call arguments &optional operator)
  "Apply array comparison after enforcing its element-type and collation rules."
  (destructuring-bind (left right) arguments
    (let ((equality-p (member operator '("=" "<>") :test #'equal)))
      (when equality-p
        (return-from eval-native-array-comparison
          (sql-array-equality left right operator (getf (cdddr call) :indeterminate-collation-p))))
      (unless operator
        (check-sql-array-ordering left right))
      (when (getf (cdddr call) :indeterminate-collation-p)
        (check-indeterminate-array-ordering left right (or operator "<")))
      (if operator (sql-compare operator left right) (signum (compare-3way left right))))))

(defun array-search-input-types (name arguments)
  "Resolve a compatible array and its scalar operands in call order."
  (destructuring-bind (array needle &optional third) arguments
    (let* ((replacement-p (string= name "array_replace"))
           (array-type (expr-type array))
           (element (case array-type
                      (:int2vector :int2)
                      (:oidvector :oid)
                      (otherwise (sql-array-element-type array-type))))
           (operands (append (when element (list (list :col 0 :type element :typmod -1)))
                             (list needle)
                             (when replacement-p (list third))))
           (type (handler-case (common-expression-type operands name)
                   (pg-error (condition)
                     (if (member (pg-error-sqlstate condition) '("42804" "42846") :test #'equal)
                         (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments))
                         (error condition))))))
      (list* (or (sql-array-type type)
                 (ereport "42704" "could not find array type for data type ~a"
                          (sql-format-type-name type -1)))
             type (when third (list (if replacement-p type :int4)))))))

(defun coerce-array-search-inputs (name arguments)
  (destructuring-bind (array needle &optional last-argument) arguments
    (destructuring-bind (array-type element-type &optional last-type) (array-search-input-types name arguments)
      (list* (coerce-common-expression (catalog-vector-as-array array) array-type)
             (coerce-common-expression needle element-type)
             (when last-argument
               (list (if (string= name "array_replace")
                         (coerce-common-expression last-argument element-type)
                         (coerce-scalar-builtin-argument last-argument last-type))))))))

(defun analyze-scalar-builtin (name candidates arguments decorated-p &optional raw-call)
  "Resolve a scalar signature and apply its constant coercion policy."
  (when (and (scalar-builtin-iterator (first candidates))
             (atom (scalar-builtin-result-type (first candidates)))
             (or (not *select-set-functions-allowed-p*) *inside-aggregate-input-p*
                 (some #'analyzed-expression-contains-set-p arguments)))
    (ereport "0A000" "~a"
             (if *analyzing-call-arguments-p*
                 "set-returning functions are not allowed in CALL arguments"
                 "set-returning functions are not allowed in this context")))
  (let* ((builtin (resolve-scalar-builtin name candidates arguments))
         (name (or (scalar-builtin-name builtin) name))
         (*defer-function-constant-coercion-p*
           (ecase (scalar-builtin-defer-decorated-coercion-p builtin)
             ((t) decorated-p)
             ((nil) *defer-function-constant-coercion-p*))))
    (let ((inputs
            (case (scalar-builtin-implicit-arguments-p builtin)
              ((:admin :identity) arguments)
              (:array-comparison (coerce-array-comparison-inputs arguments))
              (:array-search (coerce-array-search-inputs name arguments))
              (:sequence (coerce-sequence-builtin-arguments arguments
                                                            (scalar-builtin-argument-types builtin)))
              (otherwise
               (mapcar #'coerce-scalar-builtin-argument arguments
                       (scalar-builtin-argument-types builtin)))))
          (result (scalar-builtin-result-type builtin))
          (signature (scalar-builtin-canonical-signature builtin)))
      ;; pg_trgm uses database character classification even when its
      ;; arguments have implicit collations. Explicit conflicts still fail.
      (when (member (scalar-builtin-evaluator builtin) '(sql-similarity sql-similarity-op))
        (merge-expression-collations arguments))
      (when (scalar-builtin-omitted-defaults builtin)
        (setf inputs (append inputs
                             (mapcar #'analyze-routine-argument-default
                                     (scalar-builtin-omitted-defaults builtin)))))
      (cond
        ((scalar-builtin-iterator builtin)
         (if (consp result)
             (progn (check-record-set-call-context)
                    (make-record-set-call builtin inputs))
             (if (eq result :anyelement)
                 (let ((array (catalog-vector-as-array (first inputs))))
                   (inherit-expression-collation
                    (list :set-func name (list array)
                          :type (sql-array-element-type (expr-type array)) :typmod -1
                          :builtin-argument-types signature)
                    inputs))
                 (inherit-expression-collation
                  (list :set-func name inputs :type result :typmod -1
                                              :builtin-argument-types signature
                                              :fields (scalar-builtin-catalog-output-fields builtin)) inputs))))
        ((eq (scalar-builtin-implicit-arguments-p builtin) :array-comparison)
         (list :func name inputs :type result :typmod -1 :builtin-argument-types signature
                                 :indeterminate-collation-p
                                 (and (not decorated-p)
                                      (eql (scalar-comparison-collation (first arguments) (second arguments) inputs) 0))))
        ((eq (scalar-builtin-implicit-arguments-p builtin) :array-search)
         (let* ((array-result-p (eq result :anycompatiblearray))
                (collation (if (string= name "array_replace")
                               (merge-expression-collations inputs)
                               (scalar-comparison-collation (first arguments) (second arguments) inputs)))
                (node (list :func name inputs :type (if array-result-p (expr-type (first inputs)) result)
                                              :typmod -1 :builtin-argument-types signature
                                              :indeterminate-collation-p (eql collation 0))))
           (if array-result-p (inherit-expression-collation node inputs) node)))
        ;; The short form has no signature slot for binding an alias.
        ((and (eq (scalar-builtin-evaluator builtin) 'sql-array-length)
              (or (null raw-call) (equal (second raw-call) name)))
         (list :array-length (first inputs) (second inputs) :type result :typmod -1))
        ((consp result)
         (list :func name inputs :type :record :typmod -1
                                 :builtin-argument-types signature
                                 :fields (scalar-builtin-record-fields builtin)))
        ((equal (scalar-builtin-evaluator builtin) '(:call eval-sql-regexp-like))
         (list :func name inputs :type result :typmod -1 :builtin-argument-types signature
                                 :indeterminate-collation-p
                                 (and (not (or decorated-p (getf (cdddr raw-call) :call-filter)
                                               (and raw-call (eq raw-call *scalar-call-before-over-check*))))
                                      (eql (merge-expression-collations inputs) 0))))
        ((member (scalar-builtin-evaluator builtin)
                 '((:call eval-sql-regex-substring) sql-similar-substring
                   (:call eval-sql-text-position) (:call eval-sql-starts-with))
                 :test #'equal)
         ;; Preserve the chosen SUBSTRING overload and record input collation
         ;; conflicts for the searches that check them at execution.
         (inherit-expression-collation
          (list :func name inputs :type result :typmod -1
                                  :builtin-argument-types signature
                                  :indeterminate-collation-p
                                  (and (member (scalar-builtin-evaluator builtin)
                                               '((:call eval-sql-regex-substring) (:call eval-sql-text-position)
                                                 (:call eval-sql-starts-with))
                                               :test #'equal)
                                       (eql (scalar-comparison-collation
                                             (first arguments) (second arguments) inputs) 0)))
          inputs))
        (t (inherit-expression-collation
            (list :func name inputs :type result :typmod -1
                                    :builtin-argument-types signature)
            inputs))))))

(defun check-json-conversion-input (argument)
  "Keep the concrete SQL type for polymorphic JSON conversion."
  (let* ((type (expr-type argument))
         (element-type (or (sql-array-element-type type) type)))
    (unless *defer-function-constant-coercion-p*
      (when (in-unknown-constant-p argument)
        (ereport "42804" "could not determine polymorphic type because input has type unknown"))
      (unless (member element-type '(:record :text :varchar :name :bool :int2 :int4 :int8
                                     :numeric :float4 :float8 :json :jsonb :bytea :oid :oid8 :xid :char :bit :date
                                     :time :timetz :timestamp :timestamptz :interval :pg-lsn :inet :int2vector))
        (ereport "0A000" "to_jsonb for type ~a is not supported" type))))
  argument)

(defun sql-typed-to-json (type value &optional pretty)
  (sql-to-json value type 0 pretty))

(defun sql-typed-to-jsonb (type value)
  (sql-to-jsonb value type))

(defun sql-string-to-array (text separator &optional null-string)
  "Split text at delimiters, replacing fields equal to the optional NULL string.
A NULL delimiter splits at character boundaries; empty input yields an empty array."
  (when (eq text +null+) (return-from sql-string-to-array +null+))
  (let ((elements (make-array 0 :adjustable t :fill-pointer 0)))
    (labels ((emit (field)
               (check-for-interrupts)
               (when (>= (length elements) +max-varlena-array-elements+)
                 (ereport "54000" "array size exceeds the maximum allowed"))
               (vector-push-extend
                (if (and null-string (not (eq null-string +null+))
                         (string= field null-string))
                    +null+ field)
                elements)))
      (cond
        ((zerop (length text)) nil)
        ((eq separator +null+)
         (loop for character across text do (emit (string character))))
        ((zerop (length separator)) (emit text))
        (t
         (loop with start = 0
               for end = (search separator text :start2 start)
               do (emit (subseq text start end))
               while end
               do (setf start (+ end (length separator))))))
      (let ((size (length elements)))
        (make-sql-array :element-type-id :text :elements (coerce elements 'simple-vector)
                        :dimensions (when (plusp size) (list size))
                        :lower-bounds (when (plusp size) '(1)))))))

(defun sql-chr (code)
  (cond ((minusp code) (ereport "22023" "character number must be positive"))
        ((zerop code) (ereport "54000" "null character not permitted"))
        ((> code #x10ffff)
         (ereport "54000" "requested character too large for encoding: ~d" code))
        ((<= #xd800 code #xdfff)
         (ereport "54000" "requested character not valid for encoding: ~d" code))
        (t (string (code-char code)))))

(defun sql-array-to-string (input delimiter &optional replacement)
  "Join unquoted array elements, omitting NULL unless a replacement is supplied."
  (sql-strict-let ((array input) (separator delimiter))
    (let* ((ordinary-array-p (sql-array-p array))
           (elements (if ordinary-array-p (sql-array-elements array) array))
           (element-type (if ordinary-array-p (sql-array-element-type-id array) :int2))
           (printed nil))
      (with-output-to-string (stream)
        (loop for value across elements
              for index from 0
              do (when (zerop (mod index 4096)) (check-for-interrupts))
                 (unless (and (eq value +null+)
                              (or (null replacement) (eq replacement +null+)))
                   (when printed (write-string separator stream))
                   (write-string (if (eq value +null+) replacement
                                     (value->text value element-type))
                                 stream)
                   (setf printed t)))))))

(defun analyze-minmax-function (name inputs scope)
  "Choose a common, orderable type for GREATEST and LEAST, including bare parameters."
  (let* ((context (string-upcase name))
         (arguments (mapcar (lambda (input) (analyze-common-type-input input scope t))
                            inputs)))
    (multiple-value-bind (coerced type)
        (coerce-common-type-inputs inputs arguments scope context)
      (when (analyzed-expression-contains-set-p arguments)
        (ereport "0A000" "set-returning functions are not allowed in ~a" context))
      (when (member type '(:json :json-array))
        (json-equality-or-order-error type t))
      (inherit-expression-collation
       (list :func name coerced :type type :typmod (common-expression-typmod coerced))
       coerced))))

(defun sql-minmax (better-p arguments)
  "Select an extremum, ignoring NULL unless every input is NULL."
  (let ((result +null+))
    (dolist (value arguments result)
      (unless (eq value +null+)
        (when (or (eq result +null+) (funcall better-p (compare-3way value result)))
          (setf result value))))))

(defparameter +sql-extract-units+
  '((:hour "h" "hour" "hours" "hr" "hrs")
    (:minute "m" "min" "mins" "minute" "minutes" "mm")
    (:second "s" "sec" "second" "seconds" "secs")
    (:millisecond "ms" "msec" "msecs" "millisecon" "msecond" "mseconds")
    (:microsecond "us" "usec" "usecs" "microsecon" "usecond" "useconds")
    (:epoch "epoch")
    (:timezone "timezone")
    (:timezone-hour "timezone_h")
    (:timezone-minute "timezone_m")
    (:century "c" "cent" "centuries" "century")
    (:day "d" "day" "days")
    (:decade "dec" "decade" "decades" "decs")
    (:millennium "mil" "millennia" "millennium" "mils")
    (:month "mon" "mons" "month" "months")
    (:quarter "qtr" "quarter")
    (:week "w" "week" "weeks")
    (:year "y" "year" "years" "yr" "yrs")
    (:dow "dow") (:doy "doy") (:isodow "isodow") (:isoyear "isoyear")
    (:julian "j" "jd" "julian")))

(defun sql-extract-unit (name type)
  "Resolve a lowercase date token using PostgreSQL's ten-character unit keys."
  (let ((key (subseq name 0 (min 10 (length name)))))
    (or (first (find-if (lambda (entry) (member key (rest entry) :test #'string=))
                        +sql-extract-units+))
        (ereport "22023" "unit ~s not recognized for type ~a" name type))))

(defun sql-extract-iso-week (julian)
  "Return the ISO week number and astronomical week-year."
  (let* ((thursday (+ julian (- 3 (mod julian 7))))
         (year (sql-julian-to-date thursday)))
    (values (1+ (floor (- thursday (sql-date-to-julian year 1 1)) 7)) year)))

(defun sql-extract-calendar-component (unit julian)
  "Return a date or timestamp calendar component using PostgreSQL's BC numbering."
  (multiple-value-bind (year month day) (sql-julian-to-date julian)
    (make-sql-decimal
     (ecase unit
       (:day day)
       (:month month)
       (:quarter (1+ (floor (1- month) 3)))
       (:week (sql-extract-iso-week julian))
       (:year (if (plusp year) year (1- year)))
       (:decade (if (minusp year) (- (truncate (- 9 year) 10)) (truncate year 10)))
       (:century (if (plusp year) (ceiling year 100) (- (ceiling (- 1 year) 100))))
       (:millennium (if (plusp year) (ceiling year 1000) (- (ceiling (- 1 year) 1000))))
       (:julian julian)
       (:isoyear (let ((week-year (nth-value 1 (sql-extract-iso-week julian))))
                   (if (plusp week-year) week-year (1- week-year))))
       (:dow (mod (1+ julian) 7))
       (:isodow (1+ (mod julian 7)))
       (:doy (1+ (- julian (sql-date-to-julian year 1 1))))
       (:epoch (* (- julian (sql-date-to-julian 1970 1 1)) 86400)))
     0)))

(defun sql-extract-date-field (field date)
  "Return a calendar field as an exact numeric, using PostgreSQL's BC numbering."
  (let* ((name (string-downcase field))
         (unit (sql-extract-unit name "date"))
         (oscillating-p (member unit '(:day :month :quarter :week :dow :isodow :doy))))
    (unless (or oscillating-p
                (member unit '(:year :decade :century :millennium :julian :isoyear :epoch)))
      (ereport "0A000" "unit ~s not supported for type date" name))
    (when (or (= date +int4-min+) (= date +int4-max+))
      (return-from sql-extract-date-field
        (cond (oscillating-p +null+)
              ((minusp date) :numeric-negative-infinity)
              (t :numeric-positive-infinity))))
    (sql-extract-calendar-component unit (+ date +postgres-epoch-julian-day+))))

(defun sql-extract-interval-field (field interval)
  "Extract signed interval fields without converting months or days into clock time."
  (let* ((name (string-downcase field))
         (unit (sql-extract-unit name "interval"))
         (oscillating-p (member unit '(:second :microsecond :millisecond :minute :week :month :quarter)))
         (infinity (sql-interval-infinity-sign interval)))
    (unless (or oscillating-p
                (member unit '(:hour :day :year :decade :century :millennium :epoch)))
      (ereport "0A000" "unit ~s not supported for type interval" name))
    (when infinity
      (return-from sql-extract-interval-field
        (cond (oscillating-p +null+)
              ((minusp infinity) :numeric-negative-infinity)
              (t :numeric-positive-infinity))))
    (let* ((months (sql-interval-months interval))
           (days (sql-interval-days interval))
           (clock (sql-interval-microseconds interval))
           (seconds (rem clock 60000000)))
      (multiple-value-bind (years remaining-months) (truncate months 12)
        (case unit
          (:second (make-sql-decimal seconds 6))
          (:millisecond (make-sql-decimal seconds 3))
          (:epoch
           ;; PostgreSQL uses 365.25 days for whole years and 30 for remaining months.
           (make-sql-decimal (+ clock (* (+ (* years 1461)
                                            (* remaining-months 120)
                                            (* days 4))
                                         21600000000))
                             6))
          (otherwise
           (make-sql-decimal
            (ecase unit
              (:microsecond seconds)
              (:minute (rem (truncate clock 60000000) 60))
              (:hour (truncate clock 3600000000))
              (:day days)
              (:week (truncate days 7))
              (:month remaining-months)
              (:quarter
               ;; C negates the month field as int32 before taking its remainder.
               (if (= months +int4-min+)
                   (- (1+ (truncate remaining-months 3)))
                   (* (if (minusp months) -1 1)
                      (1+ (truncate (abs remaining-months) 3)))))
              (:year years)
              (:decade (truncate years 10))
              (:century (truncate years 100))
              (:millennium (truncate years 1000)))
            0)))))))

(defun sql-extract-timestamp-field (field timestamp zoned-p)
  "Extract calendar and clock fields in the session zone, and epoch on the UTC timeline."
  (let* ((name (string-downcase field))
         (type (if zoned-p "timestamp with time zone" "timestamp without time zone"))
         (unit (sql-extract-unit name type))
         (clock-p (member unit '(:hour :minute :second :millisecond :microsecond)))
         (zone-p (member unit '(:timezone :timezone-hour :timezone-minute)))
         (calendar-p (member unit '(:day :month :quarter :week :dow :isodow :doy)))
         (monotonic-p (member unit '(:year :decade :century :millennium :julian :isoyear :epoch)))
         (infinite-p (or (= timestamp +int8-min+) (= timestamp +int8-max+))))
    (unless (or clock-p calendar-p monotonic-p (and zone-p (or zoned-p infinite-p)))
      (ereport "0A000" "unit ~s not supported for type ~a" name type))
    (when infinite-p
      (return-from sql-extract-timestamp-field
        (cond ((not monotonic-p) +null+)
              ((minusp timestamp) :numeric-negative-infinity)
              (t :numeric-positive-infinity))))
    (let ((unix-microseconds (+ timestamp 946684800000000)))
      (when (eq unit :epoch)
        (return-from sql-extract-timestamp-field
          (if (< unix-microseconds +int8-max+)
              (make-sql-decimal unix-microseconds 6)
              ;; C selects the numeric division scale first, then rounds to six places.
              (sql-numeric-round-or-trunc
               (sql-numeric-division (make-sql-decimal unix-microseconds 0)
                                     (make-sql-decimal 1000000 0))
               6 t))))
      (let ((offset (if zoned-p
                        (sql-timezone-offset-at (sql-session-timezone) (floor unix-microseconds 1000000))
                        0)))
        (multiple-value-bind (days clock)
            (floor (+ timestamp (* offset 1000000)) +sql-microseconds-per-day+)
          (let ((julian (+ days +postgres-epoch-julian-day+)))
            (cond ((or clock-p zone-p) (sql-extract-clock-component unit clock (- offset)))
                  ((eq unit :julian)
                   (sql-numeric-arithmetic "+"
                                           (make-sql-decimal julian 0)
                                           (sql-numeric-division (make-sql-decimal clock 0)
                                                                 (make-sql-decimal +sql-microseconds-per-day+ 0))))
                  (t (sql-extract-calendar-component unit julian)))))))))

(defun sql-timezone-signed-int32 (value)
  "Wrap a time-zone displacement as PostgreSQL's C int."
  (- (ldb (byte 32 0) (+ value (ash 1 31))) (ash 1 31)))

(defun sql-timezone-interval-displacement (interval sign)
  "Read PostgreSQL's whole-second displacement from a finite clock-only interval."
  (cond ((sql-interval-infinity-sign interval)
         (ereport "22023" "interval time zone ~s must be finite" (value->text interval :interval)))
        ((or (not (zerop (sql-interval-months interval))) (not (zerop (sql-interval-days interval))))
         (ereport "22023" "interval time zone ~s must not include months or days"
                  (value->text interval :interval))))
  (sql-timezone-signed-int32 (* sign (truncate (sql-interval-microseconds interval) 1000000))))

(defun sql-timezone-named-offset (name second instant-p)
  "Resolve a zone or abbreviation at a Unix instant or local wall-clock second."
  (let ((session-zone (sql-session-timezone)))
    (or (and name (sql-decode-timezone-abbreviation name session-zone second instant-p))
        (let ((zone (if name
                        (or (ignore-errors (sql-load-timezone name))
                            (let ((rules (ignore-errors (sql-parse-tzif-footer (string-upcase name) t))))
                              (when rules
                                (make-sql-timezone #() #() (vector (first rules)) #() nil rules nil)))
                            (ereport "22023" "time zone ~s not recognized" name))
                        session-zone)))
          (if instant-p (sql-timezone-offset-at zone second)
              (- second (sql-timezone-resolve-local zone second)))))))

(defun eval-sql-timezone (call values)
  "Convert between wall time and an instant using the types of the bound signature."
  (let* ((local-p (null (rest values)))
         (value (if local-p (first values) (second values)))
         (inputs (third call))
         (type (expr-type (if local-p (first inputs) (second inputs))))
         (zone (unless local-p (first values))))
    (when (eq type :timetz)
      (let* ((second (floor (sql-session-unix-microseconds) 1000000))
             (name (if (and local-p *backend*) (sql-setting-value "timezone") zone))
             (west (if (sql-interval-p zone)
                       (sql-timezone-interval-displacement zone -1)
                       (- (sql-timezone-named-offset name second t))))
             (shift (sql-timezone-signed-int32 (- (sql-timetz-zone-west value) west))))
        (return-from eval-sql-timezone
          (make-sql-timetz (mod (+ (sql-timetz-microseconds value) (* shift 1000000))
                                +sql-microseconds-per-day+)
                           west))))
    (when (or (= value +int8-min+) (= value +int8-max+))
      (return-from eval-sql-timezone value))
    (let* ((wall-p (eq type :timestamp))
           (displacement
             (if (sql-interval-p zone)
                 (sql-timezone-interval-displacement zone (if wall-p 1 -1))
                 (let* ((second (+ 946684800 (floor value 1000000)))
                        (offset (sql-timezone-named-offset zone second (not wall-p))))
                   (if wall-p offset (- offset)))))
           (result (- value (* displacement 1000000))))
      (unless (<= -211813488000000000 result 9223371331199999999)
        (ereport "22008" "timestamp out of range"))
      result)))

(defun eval-sql-pg-typeof (call values)
  "Return the analyzed argument type, including the UNKNOWNOID of undecorated literals."
  (declare (ignore values))
  (let ((argument (first (third call))))
    (or (expression-named-row-type-oid argument)
        (sql-native-signature-type-oid
         (if (in-unknown-constant-p argument) :unknown (expr-type argument))))))

(defun eval-sql-pg-collation-for (call values)
  "Report the input expression's collation after evaluating the argument."
  (declare (ignore values))
  (let* ((argument (first (third call)))
         (type (expr-type argument)))
    (multiple-value-bind (oid explicit-p) (expr-collation argument)
      (cond
        ((and (in-unknown-constant-p argument) (not explicit-p)) +null+)
        ((zerop (sql-type-collation-oid type))
         (ereport "42804" "collations are not supported by type ~a"
                  (sql-type-display-name type)))
        (t (sql-collation-display-name oid))))))

(defun eval-sql-extract (call values)
  "Dispatch on the analyzed source type because dates and times both use integers."
  (destructuring-bind (field source) values
    (ecase (expr-type (second (third call)))
      (:date (sql-extract-date-field field source))
      (:interval (sql-extract-interval-field field source))
      (:timestamp (sql-extract-timestamp-field field source nil))
      (:timestamptz (sql-extract-timestamp-field field source t))
      ((:time :timetz) (sql-extract-clock-field field source)))))

(defun sql-extract-clock-component (unit clock zone)
  "Return a clock or zone component from microseconds and seconds west of UTC."
  (ecase unit
    (:hour (make-sql-decimal (truncate clock 3600000000) 0))
    (:minute (make-sql-decimal (rem (truncate clock 60000000) 60) 0))
    (:second (make-sql-decimal (rem clock 60000000) 6))
    (:millisecond (make-sql-decimal (rem clock 60000000) 3))
    (:microsecond (make-sql-decimal (rem clock 60000000) 0))
    (:epoch (make-sql-decimal (+ clock (* zone 1000000)) 6))
    (:timezone (make-sql-decimal (- zone) 0))
    (:timezone-hour (make-sql-decimal (truncate (- zone) 3600) 0))
    (:timezone-minute (make-sql-decimal (rem (truncate (- zone) 60) 60) 0))))

(defun sql-extract-clock-field (field value)
  "Extract wall-clock or zone components, preserving the requested numeric scale."
  (let* ((name (string-downcase field))
         (zoned-p (sql-timetz-p value))
         (clock (if zoned-p (sql-timetz-microseconds value) value))
         (zone (if zoned-p (sql-timetz-zone-west value) 0))
         (type (if zoned-p "time with time zone" "time without time zone"))
         (unit (sql-extract-unit name type)))
    (unless (or (member unit '(:hour :minute :second :millisecond :microsecond :epoch))
                (and zoned-p (member unit '(:timezone :timezone-hour :timezone-minute))))
      (ereport "0A000" "unit ~s not supported for type ~a" name type))
    (sql-extract-clock-component unit clock zone)))

(defun sql-unicode-normal-form (name)
  (or (and (every (lambda (character) (< (char-code character) 128)) name)
           (cdr (assoc name +sql-unicode-normal-forms+ :test #'string-equal)))
      (ereport "22023" "invalid normalization form: ~a" name)))

(defun sql-unicode-normalize (source form)
  (sb-unicode:normalize-string source (sql-unicode-normal-form form)))

(defun sql-unicode-normalized-p (source form)
  (sb-unicode:normalized-p source (sql-unicode-normal-form form)))

(defun sql-trim-ends (source items left-p right-p)
  "Remove members of ITEMS from the selected ends of a string or octet vector."
  (let* ((size (length source))
         (start (if left-p
                    (or (position-if-not (lambda (item) (find item items)) source) size)
                    0))
         (end (if right-p
                  (let ((last (position-if-not (lambda (item) (find item items))
                                               source :start start :from-end t)))
                    (if last (1+ last) start))
                  size)))
    (subseq source start end)))

(defun sql-trim-both (source &optional (items " "))
  (sql-trim-ends source items t t))

(defun sql-trim-leading (source &optional (items " "))
  (sql-trim-ends source items t nil))

(defun sql-trim-trailing (source &optional (items " "))
  (sql-trim-ends source items nil t))

(defun sql-position (source needle)
  "Return the one-based character or byte position of NEEDLE in SOURCE."
  (let ((index (search needle source)))
    (if index (1+ index) 0)))

(defun sql-bit-position (source needle)
  "Return the first one-based match, with zero for an empty source."
  (if (zerop (length source)) 0 (sql-position source needle)))

(defun eval-sql-text-position (call arguments)
  "Check the text search's input collation before finding the first match."
  (when (getf (cdddr call) :indeterminate-collation-p)
    (report-indeterminate-comparison-collation "="))
  (apply #'sql-position arguments))

(defun sql-text-starts-with (source prefix)
  "Compare only the source prefix under the supported deterministic collations."
  (let ((length (length prefix)))
    (and (>= (length source) length)
         (not (mismatch source prefix :end1 length)))))

(defun eval-sql-starts-with (call arguments)
  "Check the input collation before comparing the text prefix."
  (when (getf (cdddr call) :indeterminate-collation-p)
    (report-indeterminate-comparison-collation "^@"))
  (apply #'sql-text-starts-with arguments))

(defun sql-overlay (source replacement start &optional (count (length replacement)) bit-result-p)
  "Replace a character, byte, or bit range using one-based bounds.
Copy both source ranges directly into the result to avoid substring temporaries."
  (when (<= start 0)
    (ereport "22011" "negative substring length not allowed"))
  (let* ((resume (+ start count))
         (size (length source))
         (replacement-size (length replacement)))
    (when (> resume +int4-max+)
      (ereport "22003" "integer out of range"))
    (let* ((prefix (min size (1- start)))
           (suffix (min size (max 0 (1- resume))))
           (result-length (+ prefix replacement-size (- size suffix))))
      (when bit-result-p (check-sql-bit-result-length result-length))
      (let ((result (make-array result-length :element-type (array-element-type source))))
        (replace result source :end2 prefix)
        (replace result replacement :start1 prefix)
        (replace result source :start1 (+ prefix replacement-size) :start2 suffix)
        result))))

(defun sql-bit-overlay (source replacement start &optional (count (length replacement)))
  "Apply OVERLAY with the bit-string result length limit."
  (sql-overlay source replacement start count t))

(defun sql-substring-range (start length length-p)
  "Return a zero-based offset and a count, or NIL count for the tail."
  (when (and length-p (minusp length))
    (ereport "22011" "negative substring length not allowed"))
  (let ((adjusted (max 1 start)))
    (values (1- adjusted)
            (unless (or (not length-p) (> (+ start length) +int4-max+))
              (max 0 (- (+ start length) adjusted))))))

(defun sql-substring (value start &optional (length nil length-p))
  "Apply SQL substring bounds to characters, octets, or bits in VALUE."
  (multiple-value-bind (offset count) (sql-substring-range start length length-p)
    (let* ((size (length value))
           (begin (min size offset))
           (end (if count (min size (+ begin count)) size)))
      (subseq value begin end))))

(defun sql-text-left (text count)
  "Take COUNT characters from the left, or omit its absolute count from the right."
  (let ((size (length text)))
    (subseq text 0 (if (minusp count) (max 0 (+ size count)) (min count size)))))

(defun sql-text-right (text count)
  "Take COUNT characters from the right, or omit its absolute count from the left."
  (let ((size (length text)))
    (subseq text (if (minusp count) (min (- count) size) (max 0 (- size count))))))

(defvar *toast-slice-current* nil)

(defun eval-toast-substring (arguments context type)
  "Evaluate a selected external bytea or text substring at its projection position."
  (let ((bounds (mapcar (lambda (argument) (eval-expr argument nil)) (rest arguments))))
    (when (member +null+ bounds)
      ;; Full text materialization validated UTF-8 even when a bound was NULL.
      (when (eq type :text)
        (destructuring-bind (toast pointer snapshot environment) context
          (declare (ignore environment))
          (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
          (toast-fetch-text-slice toast pointer snapshot 0 0
                                  :index-reader #'select-toast-index-reader)))
      (return-from eval-toast-substring +null+))
    (when (and (eq type :text) (rest bounds) (minusp (second bounds)))
      ;; Preserve full-materialization error ordering for corrupt text.
      (destructuring-bind (toast pointer snapshot environment) context
        (declare (ignore environment))
        (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
        (toast-fetch-text-slice toast pointer snapshot 0 0
                                :index-reader #'select-toast-index-reader)))
    (multiple-value-bind (offset count)
        (sql-substring-range (first bounds) (second bounds) (not (null (rest bounds))))
      (destructuring-bind (toast pointer snapshot environment) context
        (declare (ignore environment))
        (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
        (if (eq type :bytea)
            (toast-fetch-value-slice toast pointer snapshot offset (or count #x40000000)
                                     :index-reader #'select-toast-index-reader)
            (toast-fetch-text-slice toast pointer snapshot offset count
                                    :index-reader #'select-toast-index-reader))))))

(defun varchar-text-column-argument (argument &optional (signature nil signature-p))
  "Unwrap a varchar column's byte-preserving cast to text.
If supplied, SIGNATURE must be the exact native text binding for inline length counts."
  (if (and (consp argument) (eq (first argument) :cast)
           (eq (expr-type argument) :text)
           (consp (second argument)) (eq (first (second argument)) :col)
           (eq (expr-type (second argument)) :varchar)
           (or (not signature-p) (equal signature '(:text))))
      (second argument)
      argument))

(defun toast-length-mode (expression)
  "Identify the TOAST length operation shared by projection planning and evaluation."
  (let ((name (second expression))
        (arguments (third expression)))
    (when (and arguments (null (rest arguments)))
      (let ((type (expr-type (first arguments))))
        (cond
          ((string= name "octet_length")
           (when (member type '(:text :varchar :bytea)) :octets))
          ((eq type :bytea)
           (when (string= name "length") :octets))
          ((and (member type '(:text :varchar))
                (member name '("length" "char_length" "character_length") :test #'string=))
           :characters))))))

(defun eval-toast-length (mode context)
  "Evaluate a direct external length projection without materializing the value."
  (destructuring-bind (toast pointer snapshot environment) context
    (declare (ignore environment))
    (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
    (ecase mode
      (:octets (toast-raw-value-size toast pointer snapshot))
      (:characters (toast-map-text-characters toast pointer snapshot nil
                                              :index-reader #'select-toast-index-reader)))))

(defun scalar-builtin-record-fields (builtin)
  "Resolve a record field binding at use time so reloads see the current fields."
  (when builtin
    (let ((result (scalar-builtin-result-type builtin)))
      (when (and (consp result) (eq (car result) :record))
        (symbol-value (cdr result))))))

(defun check-record-set-call-context ()
  (unless *select-set-functions-allowed-p*
    (ereport "0A000" "~a"
             (if *analyzing-call-arguments-p*
                 "set-returning functions are not allowed in CALL arguments"
                 "set-returning functions are not allowed in this context")))
  (when *inside-aggregate-input-p*
    (ereport "0A000" "aggregate function calls cannot contain set-returning functions")))

(defun make-record-set-call (builtin arguments)
  (list :set-func (scalar-builtin-name builtin) arguments :type :record :typmod -1
                                                          :builtin-argument-types (scalar-builtin-canonical-signature builtin)
                                                          :fields (scalar-builtin-record-fields builtin)))

(defun resolve-random-call-overload (name arguments schema signature candidates)
  "Select a random or setseed overload using the uncoerced call signature."
  (handler-case
      (resolve-scalar-builtin name candidates arguments)
    (pg-error (condition)
      (let ((state (pg-error-sqlstate condition)))
        (unless (member state '("42883" "42725") :test #'equal)
          (error condition))
        (report-numeric-function-resolution-error
         name arguments :schema schema :signature signature
         :ambiguous-p (equal state "42725"))))))

(defun resolve-random-call-parameters (name arguments parameters scope schema signature candidates)
  "Select the numeric overload before typing deferred random bounds or a seed."
  (let ((selected (resolve-random-call-overload name arguments schema signature candidates)))
    (loop for argument in arguments for parameter in parameters
          for type in (scalar-builtin-argument-types selected)
          collect (if parameter
                      (resolve-deferred-query-parameter parameter type scope)
                      argument))))

(defun report-named-variadic-placement (name &optional signature procedure-p)
  "Report that the selected overload maps the decorated argument to an earlier slot."
  (ereport "42883" "~a"
           (if signature
               (format nil "~:[function~;procedure~] ~a(~a) does not exist" procedure-p name signature)
               (format nil "function ~a with these arguments does not exist" name))
           :hint "The VARIADIC parameter must be placed last, even when using argument names."))

(defun analyze-random-arguments (arguments table name schema variadic candidates)
  "Analyze random/setseed arguments in caller order, then bind random's min/max.
Return the original signature separately so resolution errors retain argument
names and unknown types.  setseed has no catalog argument names."
  (let* ((unresolved nil)
         (analyzed
           (loop for argument in arguments for index from 0
                 for input = (if (eq (first argument) :named-arg) (third argument) argument)
                 collect (or (analyze-common-type-input input table t)
                             (progn
                               (push (cons index input) unresolved)
                               (list :const +null+ :type :text)))))
         (argument-names nil) (names nil)
         (slots (make-array 2 :initial-element nil))
         (parameter-slots (when unresolved (make-array 2 :initial-element nil)))
         (position 0) (invalid nil) (overlapping nil) (misplaced-variadic-p nil))
    ;; transformFuncCall transforms every argument before ParseFuncOrColumn
    ;; checks named notation; an invalid expression takes precedence.
    (loop for argument in arguments
          for value in analyzed
          for input-index from 0
          do (let* ((named (eq (first argument) :named-arg))
                    (arg-name (and named (second argument)))
                    (index (if named (position arg-name '("min" "max") :test #'equal)
                               (prog1 position (incf position)))))
               (when (and (not named) names)
                 (ereport "42601" "positional argument cannot follow named argument"))
               (when (and named (member arg-name names :test #'equal))
                 (ereport "42601" "argument name ~s used more than once" arg-name))
               (when (and named index (< index position)) (setf overlapping t))
               (when (and variadic named index (= input-index (1- (length arguments)))
                          (/= index input-index))
                 (setf misplaced-variadic-p t))
               (when named (push arg-name names))
               (push arg-name argument-names)
               (if (and index (< index 2) (not (aref slots index)))
                   (progn
                     (setf (aref slots index) value)
                     (when parameter-slots
                       (setf (aref parameter-slots index) (cdr (assoc input-index unresolved)))))
                   (setf invalid t))))
    (let ((signature (call-signature analyzed (nreverse argument-names))))
      (when (and names
                 (or (every (lambda (item) (equal (scalar-builtin-name item) "setseed")) candidates)
                     invalid
                     (not (every #'identity slots))))
        (report-numeric-function-resolution-error
         name analyzed :schema schema :signature signature :named-p t :overlapping-p overlapping))
      (let ((ordered (if names (coerce slots 'list) analyzed)))
        (when misplaced-variadic-p
          (resolve-random-call-overload name ordered schema signature candidates)
          (report-named-variadic-placement
           (if schema (format nil "~a.~a" schema name) name) signature))
        (when unresolved
          (let ((parameters (if names (coerce parameter-slots 'list)
                                (loop for index below (length ordered)
                                      collect (cdr (assoc index unresolved))))))
            (setf ordered (resolve-random-call-parameters name ordered parameters table schema signature candidates))))
        (values ordered signature)))))

(defun scalar-builtin-call-policy-p (candidates policies)
  (some (lambda (builtin) (member (scalar-builtin-implicit-arguments-p builtin) policies))
        candidates))

(defun numeric-function-p (name &optional (candidates (gethash name *scalar-builtin-descriptors*)))
  "Recognize registered math calls that use the numeric diagnostic path."
  (scalar-builtin-call-policy-p candidates '(:numeric :random)))

(defun numeric-function-argument-count-p (name count)
  "Match the supported numeric pg_proc overloads before checking argument names."
  (some (lambda (builtin) (= count (length (scalar-builtin-argument-types builtin))))
        (gethash name *scalar-builtin-descriptors*)))

(defun report-numeric-function-resolution-error
    (name args &key schema signature ambiguous-p named-p overlapping-p)
  "Report supported numeric lookup failures using the caller's uncoerced types.
Like ParseFuncOrColumn, distinguish ambiguous candidates from missing functions;
for missing functions, count takes precedence over overlapping or unknown names,
then argument types. Only ambiguity and type failures carry the cast hint."
  (let ((wrong-count (not (numeric-function-argument-count-p name (length args)))))
    (ereport (if ambiguous-p "42725" "42883") "function ~a(~a) ~a"
             (if schema (format nil "~a.~a" schema name) name)
             (or signature (call-signature args))
             (if ambiguous-p "is not unique" "does not exist")
             :detail (cond (ambiguous-p "Could not choose a best candidate function.")
                           (wrong-count "No function of that name accepts the given number of arguments.")
                           (overlapping-p "In the closest available match, an argument was specified both positionally and by name.")
                           (named-p "No function of that name accepts the given argument names.")
                           (t "No function of that name accepts the given argument types."))
             :hint (when (or ambiguous-p (and (not wrong-count) (not named-p) (not overlapping-p)))
                     "You might need to add explicit type casts."))))

(defun analyze-numeric-call-arguments (name arguments table &optional schema)
  "Match ParseFuncOrColumn's errors for numeric calls using named notation."
  (let ((analyzed (mapcar (lambda (argument)
                            (analyze-expr (if (eq (first argument) :named-arg)
                                              (third argument) argument) table))
                          arguments))
        (names nil)
        (argument-names nil))
    ;; transformFuncCall analyzes all arguments before checking named notation.
    ;; These numeric pg_proc entries have no proargnames, so no named call binds.
    (dolist (argument arguments)
      (let ((arg-name (and (eq (first argument) :named-arg) (second argument))))
        (when (and (null arg-name) names)
          (ereport "42601" "positional argument cannot follow named argument"))
        (when (and arg-name (member arg-name names :test #'equal))
          (ereport "42601" "argument name \"~a\" used more than once" arg-name))
        (when arg-name (push arg-name names))
        (push arg-name argument-names)))
    ;; Lookup rejects these names regardless of types; arity determines which
    ;; ParseFuncOrColumn detail is reported, using the uncoerced signature.
    (report-numeric-function-resolution-error
     name analyzed :schema schema :named-p t
     :signature (call-signature analyzed (nreverse argument-names)))))

(defun native-catalog-named-signature (builtin)
  "Expose catalogued input names and defaults to named argument resolution."
  (let* ((name (scalar-builtin-name builtin))
         (types (scalar-builtin-argument-types builtin))
         (entry (native-procedure-entry name types)))
    (loop for parameter in (sixth entry)
          for type in types
          for index from 0
          for default = (nth index (tenth entry))
          collect (list parameter type
                        (if default
                            (ecase (first default)
                              ((:bool :const) (second default))
                              (:bound-default (second (second default))))
                            :required)))))

(defvar *query-parameter-types* nil)

(declaim (ftype function query-parameter-slot))

(defun infer-query-parameter-type (raw type)
  "Assign TYPE to an unspecified parameter in a typed expression position."
  (when (and type (eq (first raw) :parameter)
             (null (query-parameter-slot (second raw) *query-parameter-types*)))
    (setf (aref *query-parameter-types* (1- (second raw))) type)))

(defun catalog-call-argument-index (raw position signature)
  (if (eq (first raw) :named-arg)
      (position (second raw) signature :key #'first :test #'equal)
      position))

(defun untyped-query-parameter-p (input)
  (and (eq (first input) :parameter)
       (null (query-parameter-slot (second input) *query-parameter-types*))))

(defun query-parameter-under-collation (input)
  "Return the raw parameter operand of a chain of COLLATE clauses."
  (loop while (eq (first input) :collate)
        do (setf input (second input)))
  (when (eq (first input) :parameter) input))

(defun untyped-query-parameter-occurrence-p (input)
  "Recognize an untyped parameter through any explicit COLLATE wrappers."
  (untyped-query-parameter-p
   (if (eq (first input) :collate) (query-parameter-under-collation input) input)))

(defun resolve-deferred-parameter-collation (input)
  "Resolve nested COLLATE names in the order the parser encounters them."
  (when (eq (first input) :collate)
    (resolve-deferred-parameter-collation (second input))
    (resolve-sql-collation (or (third input) "default") (fourth input))))

(defvar *prepared-coercions* nil
  "Literal values and parameter collation decisions selected at Parse.")

(defvar *record-prepared-coercions-p* nil)

(defun remember-prepared-coercion (key value)
  "Save a coercion result for subsequent analyses of the same prepared SQL."
  (when *record-prepared-coercions-p*
    (unless *prepared-coercions*
      (setf *prepared-coercions* (make-hash-table :test #'equal)))
    (setf (gethash key *prepared-coercions*) value))
  value)

(defun resolve-deferred-query-parameter (input type table &optional builtin-name)
  "Assign the selected type to a previously untyped parameter occurrence."
  (let* ((collate-p (eq (first input) :collate))
         (parameter (if collate-p (query-parameter-under-collation input) input))
         (collation (when collate-p (resolve-deferred-parameter-collation input)))
         (number (second parameter))
         (inferred (query-parameter-slot number *query-parameter-types*)))
    (case type
      (:any (report-unresolved-query-parameter number))
      ((:anyarray :anyelement)
       ;; C also has unnest(tsvector) and unnest(anymultirange).
       (when (equal builtin-name "unnest")
         (ereport "42725" "function unnest(unknown) is not unique"))
       (ereport "42804" "could not determine polymorphic type because input has type unknown")))
    (when (and inferred (not (eq inferred type)))
      (ereport "42P08" "inconsistent types deduced for parameter $~d" number))
    (infer-query-parameter-type parameter type)
    (let ((expression (analyze-expr parameter table)))
      (when collate-p
        (if (plusp (sql-type-collation-oid type))
            (annotate-expression-collation expression collation t)
            (remember-prepared-coercion input type)))
      expression)))

(defun analyze-catalog-call-inputs (arguments table &key signature defer-untyped-p before-named-validation)
  "Analyze catalog arguments in caller order and validate named argument syntax.
When deferring untyped parameters, also return their raw forms by input position.
BEFORE-NAMED-VALIDATION lets aggregate FILTER follow its operands and precede lookup."
  (let* ((unresolved nil)
         (analyzed
           (loop for raw in arguments for position from 0
                 for named = (eq (first raw) :named-arg)
                 for input = (if named (third raw) raw)
                 for index = (catalog-call-argument-index raw position signature)
                 collect (progn
                           (when index
                             (infer-query-parameter-type input (second (nth index signature))))
                           (let ((untyped-p (and defer-untyped-p (untyped-query-parameter-occurrence-p input))))
                             (when defer-untyped-p (push (and untyped-p input) unresolved))
                             (if untyped-p
                                 (progn (resolve-deferred-parameter-collation input)
                                        (list :const +null+ :type :text))
                                 (analyze-expr input table))))))
         (names nil))
    (when before-named-validation (funcall before-named-validation))
    (dolist (raw arguments)
      (let ((name (and (eq (first raw) :named-arg) (second raw))))
        (when (and (null name) names)
          (ereport "42601" "positional argument cannot follow named argument"))
        (when (and name (member name names :test #'equal))
          (ereport "42601" "argument name ~s used more than once" name))
        (when name (push name names))))
    (values analyzed names (nreverse unresolved))))

(defun analyze-named-builtin-arguments (name arguments table variadic signature)
  "Bind supplied arguments and defaults using the catalog parameter order."
  (multiple-value-bind (analyzed names) (analyze-catalog-call-inputs arguments table :signature signature)
    (let* ((assigned (make-array (length signature) :initial-element nil))
           (slots (make-array (length signature) :initial-element nil))
           (bindings nil))
      (loop for raw in arguments for expression in analyzed
            for position from 0
            for index = (catalog-call-argument-index raw position signature)
            for type = (and index (< index (length signature)) (second (nth index signature)))
            do (unless (and type (not (aref assigned index))
                            (or (in-unknown-constant-p expression)
                                (sql-implicit-coercion-p (expr-type expression) type)))
                 (ereport "42883" "function ~a with these arguments does not exist" name))
               (setf (aref assigned index) t)
               (push (list index expression type) bindings))
      (when (and variadic names (/= (caar bindings) (1- (length arguments))))
        (report-named-variadic-placement name))
      (loop for (parameter type default) in signature for index from 0
            unless (aref assigned index)
              do (when (eq default :required)
                   (ereport "42883" "function ~a(~a) does not exist" name (call-signature analyzed)))
                 (setf (aref slots index) (list :const default :type type :typmod -1)))
      (dolist (binding (nreverse bindings))
        (destructuring-bind (index expression type) binding
          (setf (aref slots index) (coerce-common-expression expression type))))
      (coerce slots 'list))))

(defun sql-create-physical-slot (name immediately-reserve temporary)
  (let ((slot (wal-create-physical-replication-slot
               name :immediately-reserve immediately-reserve :temporary temporary)))
    (make-sql-record :fields +physical-slot-create-result-fields+
                     :values (vector (wal-replication-slot-name slot)
                                     (or (wal-replication-slot-restart-lsn slot) +null+)))))

(defun sql-create-logical-slot (name plugin temporary twophase failover)
  (make-sql-record :fields +physical-slot-create-result-fields+
                   :values (vector name (create-sql-logical-replication-slot
                                         name plugin temporary twophase failover))))

(defun sql-advance-replication-slot (name lsn)
  (make-sql-record :fields +physical-slot-advance-result-fields+
                   :values (vector name (wal-advance-physical-replication-slot
                                         name lsn :allow-standby-logical t))))

(defun sql-drop-replication-slot (name)
  (wal-drop-replication-slot name)
  nil)

(defun analyze-call-argument-list (name arguments table &optional variadic schema
                                                          (candidates (gethash name *scalar-builtin-descriptors*)))
  "Analyze call arguments, binding supported named arguments."
  (let ((parameters (or (scalar-builtin-named-parameters candidates)
                        (when (and (not (scalar-builtin-call-policy-p candidates '(:random)))
                                   (some (lambda (arg) (eq (first arg) :named-arg)) arguments))
                          (loop for builtin in candidates
                                for signature = (native-catalog-named-signature builtin)
                                when (and signature
                                          (<= (count :required signature :key #'third)
                                              (length arguments) (length signature))
                                          (every (lambda (argument)
                                                   (or (not (eq (first argument) :named-arg))
                                                       (catalog-call-argument-index argument nil signature)))
                                                 arguments))
                                  return signature)))))
    (cond (parameters
           (analyze-named-builtin-arguments name arguments table variadic parameters))
          ((scalar-builtin-call-policy-p candidates '(:catalog-nullary))
           (analyze-catalog-call-inputs arguments table))
          ((scalar-builtin-call-policy-p candidates '(:format))
           (loop for input in arguments
                 for position from 0
                 collect (cond ((eq (first input) :named-arg)
                                (ereport "42883" "function ~a with named arguments does not exist" name))
                               ((and (zerop position) (untyped-query-parameter-p input))
                                (resolve-deferred-query-parameter input :text table))
                               ((and variadic (untyped-query-parameter-occurrence-p input))
                                (list :const +null+ :type :text))
                               (t (analyze-expr input table)))))
          ((scalar-builtin-call-policy-p candidates '(:random))
           (analyze-random-arguments arguments table name schema variadic candidates))
          ((and (numeric-function-p name candidates)
                (some (lambda (argument) (eq (first argument) :named-arg)) arguments))
           (analyze-numeric-call-arguments name arguments table schema))
          ((some (lambda (argument) (eq (first argument) :named-arg)) arguments)
           (analyze-catalog-call-inputs arguments table :defer-untyped-p t)
           (ereport "42883" "function ~a with named arguments does not exist" name))
          ((or (null candidates)
               (and variadic (some #'scalar-builtin-variadic-analyzer candidates)))
           (analyze-catalog-call-inputs arguments table :defer-untyped-p t))
          (t (mapcar (lambda (argument) (analyze-expr argument table)) arguments)))))

(defun analyze-numeric-overload (name candidates args first-type)
  "Use the preferred numeric domain when it remains visible in the selected namespace."
  (flet ((preferred-p (builtin)
           (eq first-type (first (scalar-builtin-argument-types builtin)))))
    (let ((preferred (remove-if-not #'preferred-p candidates)))
      (analyze-scalar-builtin
       name
       (if (and (null preferred) candidates (native-call-namespace-overrides-p)
                (some #'preferred-p (gethash name *scalar-builtin-descriptors*)))
           candidates
           preferred)
       args *defer-function-constant-coercion-p*))))

(defun check-trunc-overload-ambiguity (name arguments)
  ;; C also considers macaddr and macaddr8 when the unary argument is unknown.
  (when (and (string= name "trunc") (null (rest arguments))
             (in-unknown-constant-p (first arguments)))
    (ereport "42725" "function ~a(~a) is not unique" name (call-signature arguments))))

(defun analyze-basic-numeric-function (name args &optional (candidates (gethash name *scalar-builtin-descriptors*)))
  "Choose the preferred numeric domain before checking the catalog signature."
  (let* ((argument (first args))
         (unknown-p (in-unknown-constant-p argument))
         (type (expr-type argument)))
    (check-trunc-overload-ambiguity name args)
    (analyze-numeric-overload name candidates args
                              (cond ((= (length args) 2) :numeric)
                                    ((and (not unknown-p)
                                          (or (string= name "abs") (eq type :numeric)))
                                     type)
                                    (t :float8)))))

(defun sql-finite-numeric-scale (value)
  (if (sql-numeric-special-p value) +null+ (sql-numeric-scale value)))

(defun sql-finite-numeric-min-scale (value)
  (if (sql-numeric-special-p value) +null+ (sql-numeric-min-scale value)))

(defun sql-numeric-increment (value)
  (sql-numeric-arithmetic "+" value 1))

(defun sql-numeric-smaller (left right)
  "Choose the right operand on a tie, preserving its display scale."
  (if (minusp (sql-numeric-compare left right)) left right))

(defun sql-numeric-larger (left right)
  "Choose the right operand on a tie, preserving its display scale."
  (if (plusp (sql-numeric-compare left right)) left right))

(defun preferred-numeric-input-type (args)
  "Prefer float8 unless a known numeric argument can keep all inputs in numeric."
  (if (and (some (lambda (arg) (and (not (in-unknown-constant-p arg))
                                    (eq (expr-type arg) :numeric))) args)
           (notany (lambda (arg) (member (expr-type arg) '(:float4 :float8))) args))
      :numeric :float8))

(defun analyze-power-function (name args &optional (candidates (gethash name *scalar-builtin-descriptors*)))
  "Resolve power operands using the preferred domain and the registry signature."
  (analyze-numeric-overload name candidates args (preferred-numeric-input-type args)))

(defun width-bucket-threshold-type (arguments)
  "Choose the compatible scalar type for an operand and array of thresholds."
  (destructuring-bind (operand array) arguments
    (let ((element (if (eq (expr-type array) :int2vector) :int2
                       (sql-array-element-type (expr-type array)))))
      (unless (and (or element (in-unknown-constant-p array))
                   (or (null element) (in-unknown-constant-p operand)
                       (eq (sql-type-category element) (sql-type-category (expr-type operand)))))
        (ereport "42883" "function width_bucket(~a) does not exist" (call-signature arguments)))
      ;; anycompatible considers the scalar before the array element.
      (handler-case
          (common-expression-type
           (if element (list operand (list :col 0 :type element :typmod -1)) (list operand))
           "width_bucket")
        (pg-error (error)
          (if (member (pg-error-sqlstate error) '("42804" "42846") :test #'string=)
              (ereport "42883" "function width_bucket(~a) does not exist" (call-signature arguments))
              (error error)))))))

(defun width-bucket-threshold-array-type (type)
  (or (sql-array-type type)
      (ereport "42704" "could not find array type for data type ~a"
               (typed-arg-name (list :col 0 :type type)))))

(defun analyze-width-bucket (args candidates)
  "Resolve compatible thresholds or select the catalog's preferred range signature."
  (case (length args)
    (2
     (let* ((builtin (find :anycompatible candidates
                           :key (lambda (item) (first (scalar-builtin-argument-types item)))))
            (signature (scalar-builtin-argument-types builtin))
            (type (width-bucket-threshold-type args))
            (inputs (if *defer-function-constant-coercion-p*
                        args
                        (let ((array-type (width-bucket-threshold-array-type type))
                              (array (second args)))
                          (list (coerce-common-expression (first args) type)
                                (if (eq (expr-type array) :int2vector)
                                    (list :cast array :type array-type :typmod -1)
                                    (coerce-common-expression array array-type)))))))
       (list :func "width_bucket" inputs :type (scalar-builtin-result-type builtin) :typmod -1
                                         :builtin-argument-types signature)))
    (4
     (analyze-numeric-overload "width_bucket" candidates args
                               (preferred-numeric-input-type (subseq args 0 3))))
    (otherwise (ereport "42883" "function width_bucket(~a) does not exist" (call-signature args)))))

(defun sql-width-bucket-timetz-bytes (elements)
  "Serialize non-NULL timetz elements in the tested C peer's little-endian 16-byte aligned layout.
The 12-byte payload contains an int64 time and int32 zone followed by padding."
  (let ((bytes (make-array (* 16 (length elements)) :element-type '(unsigned-byte 8) :initial-element 0)))
    (loop for value across elements for offset from 0 by 16 do
      (dotimes (i 8)
        (setf (aref bytes (+ offset i)) (ldb (byte 8 (* i 8)) (sql-timetz-microseconds value))))
      (dotimes (i 4)
        (setf (aref bytes (+ offset 8 i)) (ldb (byte 8 (* i 8)) (sql-timetz-zone-west value)))))
    bytes))

(defun sql-width-bucket-timetz-at (bytes index)
  "Decode a timetz at INDEX using C width_bucket_array_fixed's 12-byte typlen stride.
The tested peer stores aligned 16-byte elements, so later reads can span elements;
this models that platform-specific behavior rather than a portable C layout."
  (let ((offset (* 12 index)))
    (labels ((signed-word (start count)
               (let ((word (loop for i below count
                                 sum (ash (aref bytes (+ offset start i)) (* i 8)))))
                 (if (logbitp (1- (* count 8)) word) (- word (ash 1 (* count 8))) word))))
      (make-sql-timetz (signed-word 0 8) (signed-word 8 4)))))

(defun sql-width-bucket-array (value array)
  ;; C width_bucket_array searches ascending thresholds for the first greater value.
  (when (> (length (sql-array-dimensions array)) 1)
    (ereport "2202E" "thresholds must be one-dimensional array"))
  (let* ((timetz-p (eq (sql-array-element-type-id array) :timetz))
         (elements (sql-array-elements array)))
    (when (find +null+ elements)
      (ereport "22004" "thresholds array must not contain NULLs"))
    (let ((left 0) (right (length elements))
                   (bytes (and timetz-p (sql-width-bucket-timetz-bytes elements))))
      (loop while (< left right)
            for mid = (floor (+ left right) 2)
            for comparison = (if timetz-p
                                 (sql-timetz-compare-wrapping value (sql-width-bucket-timetz-at bytes mid))
                                 (compare-3way value (aref elements mid)))
            do (if (< comparison 0) (setf right mid) (setf left (1+ mid))))
      left)))

(defun sql-width-bucket-range (operand bound1 bound2 count)
  ;; C width_bucket_float8/width_bucket_numeric: equal-width ascending or
  ;; descending buckets, with exterior buckets 0 and COUNT+1.
  (when (<= count 0) (ereport "2201G" "count must be greater than zero"))
  (let* ((float-p (floatp bound1))
         (nan-p (lambda (v) (if float-p (sb-ext:float-nan-p v) (eq v :numeric-nan))))
         (infinite-p (lambda (v) (if float-p (sb-ext:float-infinity-p v)
                                     (member v '(:numeric-positive-infinity :numeric-negative-infinity)))))
         (compare (if float-p #'sql-float-compare #'sql-numeric-compare)))
    (when (or (funcall nan-p bound1) (funcall nan-p bound2))
      (ereport "2201G" "lower and upper bounds cannot be NaN"))
    (when (or (funcall infinite-p bound1) (funcall infinite-p bound2))
      (ereport "2201G" "lower and upper bounds must be finite"))
    (let ((direction (funcall compare bound1 bound2)))
      (when (zerop direction) (ereport "2201G" "lower bound cannot equal upper bound"))
      (let ((first-cmp (funcall compare operand bound1))
            (second-cmp (funcall compare operand bound2)))
        (cond ((if (minusp direction) (< first-cmp 0) (> first-cmp 0)) 0)
              ((if (minusp direction) (>= second-cmp 0) (<= second-cmp 0))
               (when (= count +int4-max+) (ereport "22003" "integer out of range"))
               (1+ count))
              (float-p
               (let* ((a (if (minusp direction) operand bound1))
                      (b (if (minusp direction) bound1 operand))
                      (upper (if (minusp direction) bound2 bound1))
                      (lower (if (minusp direction) bound1 bound2))
                      (wide (> (- (rational upper) (rational lower)) (rational most-positive-double-float)))
                      (fraction (if wide
                                    (/ (- (/ a 2d0) (/ b 2d0)) (- (/ upper 2d0) (/ lower 2d0)))
                                    (/ (- a b) (- upper lower)))))
                 (1+ (min (1- count) (truncate (* count fraction))))))
              (t (1+ (floor (* count (- (sql-numeric-rational operand)
                                        (sql-numeric-rational bound1)))
                            (- (sql-numeric-rational bound2)
                               (sql-numeric-rational bound1))))))))))

(defun analyze-numeric-function (name candidates args schema &optional signature)
  "Resolve a numeric catalog call, retaining its original diagnostic signature.
Argument transformation and named-notation validation happen before this call,
so a nested argument error keeps its own diagnostics."
  (handler-case
      (let* ((canonical-name (scalar-builtin-name (first candidates)))
             (implementation (when (every (lambda (item)
                                            (equal canonical-name (scalar-builtin-name item)))
                                          candidates)
                               canonical-name)))
        (cond
          ((equal implementation "width_bucket")
           (analyze-width-bucket args candidates))
          ((member implementation '("abs" "sign" "round" "trunc" "ceil" "ceiling" "floor"
                                    "sqrt" "exp" "ln" "log" "log10")
                   :test #'equal)
           (analyze-basic-numeric-function implementation args candidates))
          ((member implementation '("power" "pow") :test #'equal)
           (analyze-power-function implementation args candidates))
          (t (analyze-scalar-builtin name candidates args *defer-function-constant-coercion-p*))))
    (pg-error (condition)
      (if (member (pg-error-sqlstate condition) '("42883" "42725") :test #'string=)
          (report-numeric-function-resolution-error
           name args :schema schema :signature signature
                     :ambiguous-p (string= (pg-error-sqlstate condition) "42725"))
          (error condition)))))

(defun report-qualified-routine-lookup-failure (name schema arguments table order analyzed-arguments)
  "Report a qualified lookup failure using the types seen before FILTER."
  (let* ((args (or analyzed-arguments
                   (analyze-catalog-call-inputs arguments table :defer-untyped-p t)))
         (names (mapcar (lambda (argument)
                          (when (eq (first argument) :named-arg)
                            (second argument)))
                        arguments))
         (misplaced-order-p (> (length order) 1)))
    (unless (sql-namespace-oid schema)
      (ereport "3F000" "schema ~s does not exist" schema))
    (ereport "42883" "function ~a.~a(~a) does not exist"
             schema name (call-signature args names)
             :detail (when misplaced-order-p
                       "No aggregate function matches the given name and argument types.")
             :hint (when misplaced-order-p
                     "Perhaps you misplaced ORDER BY; ORDER BY must appear after all regular arguments of the aggregate."))))

(defvar *view-literal-bindings* nil
  "Map view syntax nodes to constants resolved at definition time.")

(defvar *view-routine-bindings* nil
  "Map raw call sites to their selected identity during CREATE VIEW.")

(defvar *view-routine-array-tails* nil
  "Canonical array arguments retained when saving a bound call.")

(defvar *rendering-bound-view-p* nil
  "Preserve qualification needed to recreate the view's native calls.")

(defun record-view-regclass-literal (syntax name sequence relation &optional numeric-oid)
  (when syntax
    (when (and (typep relation 'pg-index) (not (pg-index-logical-visible-p relation)))
      (ereport "42P01" "index \"~a\" is not available" name))
    (setf (gethash syntax *view-literal-bindings*)
          (cond (sequence (list :view-bound-sequence (pg-sequence-name sequence)
                                (pg-sequence-oid sequence) numeric-oid))
                (relation (list :view-bound-nonsequence name
                                (etypecase relation
                                  (pg-class (pg-class-oid relation))
                                  (pg-index (pg-index-oid relation)))
                                numeric-oid))
                (t (list :view-unresolved-regclass name numeric-oid))))))

(defun coerce-sequence-builtin-arguments (arguments types)
  "Resolve unknown sequence inputs as regclass and retain view dependencies."
  (let ((argument (first arguments)))
    (when (and *view-literal-bindings* (not *defer-function-constant-coercion-p*)
               (in-unknown-constant-p argument) (stringp (second argument)))
      (let ((literal (second argument))
            (syntax (and *view-literal-bindings* (view-constant-source argument))))
        (cond ((string= literal "-")
               (record-view-regclass-literal syntax literal nil nil 0))
              ((and (plusp (length literal))
                    (every (lambda (character) (char<= #\0 character #\9)) literal))
               (let ((oid (sql-oid-input literal)))
                 (when syntax
                   (record-view-regclass-literal
                    syntax literal
                    (loop for sequence being the hash-values of (catalog-visible-sequences (current-database))
                          when (eql oid (pg-sequence-oid sequence)) return sequence)
                    (or (find-table-by-oid oid) (find-index-by-oid oid)
                        (lookup-sql-system-relation oid))
                    oid))))
              (t
               (multiple-value-bind (name sequence relation) (check-sequence-function-relation literal)
                 (record-view-regclass-literal syntax name sequence relation))))))
    (cons (if (and (eq (first types) :regclass)
                   (not *defer-function-constant-coercion-p*))
              (coerce-in-constant argument :regclass)
              argument)
          (mapcar #'coerce-common-expression (rest arguments) (rest types)))))

(defun check-sequence-function-relation (name &optional require-sequence-p)
  "Resolve a sequence call's relation without relocking an analysis caller.

Unknown literals name any relation, like regclassin.  Check the sequence kind
only when a non-NULL call executes; explicit text arguments arrive here then."
  (with-write-lock-if-needed
    (let ((sequence (lookup-sequence name))
          (relation (or (lookup-table name) (lookup-index name))))
      (unless (or sequence relation)
        (ereport "42P01" "relation \"~a\" does not exist" name))
      (when (and require-sequence-p (not sequence))
        (ereport "42809" "\"~a\" is not a sequence" name))
      (values name sequence relation))))

(defun sql-array-argument-element-type (type)
  "Return the element type of arrays and the catalog's array-shaped vector types."
  (case type
    (:int2vector :int2)
    (:oidvector :oid)
    (otherwise (sql-array-element-type type))))

(defun analyze-variadic-any-call (name candidates args variadic)
  "Resolve a variadic-any native call while retaining the caller's argument types."
  (let ((arity (length args)))
    (when (> arity 100)
      (ereport "54023" "cannot pass more than 100 arguments to a function"))
    (when variadic
      (unless (= arity 1)
        (ereport "42883" "function ~a(~a) does not exist" name (call-signature args)))
      (let ((type (expr-type (first args))))
        (unless (sql-array-argument-element-type type)
          (ereport "42804" "VARIADIC argument must be an array"))))
    (let ((builtin (scalar-builtin-for-evaluation candidates arity (first args))))
      (list :func name args :type (scalar-builtin-result-type builtin) :typmod -1
                            :variadic variadic
                            :builtin-argument-types (scalar-builtin-argument-types builtin)))))

(defun analyze-format-call (name candidates arguments variadic)
  "Coerce the leading text argument and preserve the output types of variadic values."
  (let* ((control (first arguments))
         (candidate (and control
                         (scalar-builtin-for-evaluation candidates (length arguments) control)))
         (packed-p (and variadic candidate
                        (eq (car (last (scalar-builtin-argument-types candidate))) :variadic-any))))
    (unless (and candidate
                 (or (in-unknown-constant-p control)
                     (sql-implicit-coercion-p (expr-type control) :text))
                 (or (not packed-p) (= (length arguments) 2)))
      (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments)))
    (when (> (length arguments) 100)
      (ereport "54023" "cannot pass more than 100 arguments to a function"))
    (when packed-p
      (let ((type (expr-type (second arguments))))
        (unless (sql-array-argument-element-type type)
          (ereport "42804" "VARIADIC argument must be an array"))))
    (let ((inputs (cons (coerce-scalar-builtin-argument control :text) (rest arguments))))
      (inherit-expression-collation
       (list :func name inputs :type :text :typmod -1 :variadic packed-p
                               :builtin-argument-types (scalar-builtin-argument-types candidate))
       inputs))))

(defun eval-sql-format (call values)
  (let ((types (mapcar #'expr-type (rest (third call))))
        (control (first values)))
    (when (typep control '(vector (unsigned-byte 8)))
      (setf control (bytes->string control)))
    (if (getf (cdddr call) :variadic)
        (let* ((array (second values))
               (type (sql-array-argument-element-type (first types)))
               (elements (cond ((eq array +null+) nil)
                               ((sql-array-p array) (sql-array-elements array))
                               (t array))))
          (sql-text-format control elements (make-list (length elements) :initial-element type)))
        (sql-text-format control (rest values) types))))

(defun analyze-concat-call (name candidates arguments variadic)
  "Resolve CONCAT through the variadic-any registry and derive its text collation."
  (unless arguments
    (ereport "42883" "function ~a() does not exist" name))
  (inherit-expression-collation (analyze-variadic-any-call name candidates arguments variadic) arguments))

(defun join-sql-concat-values (separator values inputs packed-p)
  "Write each non-NULL value using the output function for its expression type."
  (when (or (eq separator +null+) (and packed-p (eq (first values) +null+)))
    (return-from join-sql-concat-values +null+))
  (when (typep separator '(vector (unsigned-byte 8)))
    (setf separator (bytes->string separator)))
  (with-output-to-string (out)
    (let ((first-p t))
      (flet ((emit (value type)
               (unless (eq value +null+)
                 (unless first-p (write-string separator out))
                 (write-string (pg.sql-runtime::sql-format-value-text value type) out)
                 (setf first-p nil))))
        (if packed-p
            (let* ((array (first values))
                   (elements (if (sql-array-p array) (sql-array-elements array) array))
                   (type (sql-array-argument-element-type (expr-type (first inputs)))))
              (loop for element across elements for index from 1
                    when (zerop (logand index 4095)) do (check-for-interrupts)
                      do (emit element type)))
            (loop for value in values for input in inputs
                  do (emit value (expr-type input))))))))

(defun eval-sql-concat (call values)
  (join-sql-concat-values "" values (third call) (getf (cdddr call) :variadic)))

(defun eval-sql-concat-ws (call values)
  "Join non-NULL values using their PostgreSQL text output and the supplied separator."
  (join-sql-concat-values (first values) (rest values) (rest (third call))
                          (getf (cdddr call) :variadic)))

(defun scalar-builtin-variadic-analyzer (builtin)
  "Find the input-packing policy for a registered variadic evaluator."
  (let ((evaluator (scalar-builtin-evaluator builtin)))
    (when (and (consp evaluator) (member (first evaluator) '(:call :iterator)))
      (third evaluator))))
