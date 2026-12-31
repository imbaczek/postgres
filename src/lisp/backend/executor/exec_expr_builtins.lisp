;;;; Evaluate builtins that need the analyzed call, its argument types or collation.

(in-package #:pg)

(defun check-case-mapping-collation (call name)
  "Report an indeterminate collation for a strict text case-mapping call."
  (when (and call (zerop (expr-collation (first (third call)))))
    (ereport "42P22" "could not determine which collation to use for ~a() function" name
             :hint "Use the COLLATE clause to set the collation explicitly.")))

(defun eval-sql-lower (call arguments)
  "Check lower's input collation before applying the C/POSIX case mapping."
  (check-case-mapping-collation call "lower")
  (sql-lower-c (first arguments)))

(defun eval-sql-upper (call arguments)
  "Match formatting.c:asc_toupper for the supported C/POSIX collation."
  (check-case-mapping-collation call "upper")
  (map 'string (lambda (character)
                 (let ((code (char-code character)))
                   (if (<= 97 code 122) (code-char (- code 32)) character)))
       (first arguments)))

(defun eval-sql-initcap (call arguments)
  "Capitalize ASCII alphanumeric runs as PostgreSQL does for C/POSIX."
  (check-case-mapping-collation call "initcap")
  (let ((in-word-p nil))
    (map 'string
         (lambda (character)
           (let* ((code (char-code character))
                  (letter-p (or (<= 65 code 90) (<= 97 code 122)))
                  (result (cond ((not letter-p) character)
                                (in-word-p (char-downcase character))
                                (t (char-upcase character)))))
             (setf in-word-p (or letter-p (<= 48 code 57)))
             result))
         (first arguments))))

(defun eval-sql-regex-substring (call arguments)
  "Check the regex function's input collation before compiling its pattern."
  (when (getf (cdddr call) :indeterminate-collation-p)
    (report-indeterminate-comparison-collation "~"))
  (apply #'sql-regex-substring arguments))

(defun eval-sql-regexp-like (call arguments)
  "Check SQL match flags before reporting an unresolved input collation."
  (when (getf (cdddr call) :indeterminate-collation-p)
    (sql-regexp-like-flags (or (third arguments) ""))
    (report-indeterminate-comparison-collation "~"))
  (apply #'sql-regexp-like arguments))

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
                 (let* ((second (postgres-timestamp-to-unix-seconds value))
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

(defun eval-sql-text-position (call arguments)
  "Check the text search's input collation before finding the first match."
  (when (getf (cdddr call) :indeterminate-collation-p)
    (report-indeterminate-comparison-collation "="))
  (apply #'sql-position arguments))

(defun eval-sql-starts-with (call arguments)
  "Check the input collation before comparing the text prefix."
  (when (getf (cdddr call) :indeterminate-collation-p)
    (report-indeterminate-comparison-collation "^@"))
  (apply #'sql-text-starts-with arguments))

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
