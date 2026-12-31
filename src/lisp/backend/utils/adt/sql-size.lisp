;;;; SQL byte count formatting and parsing with PostgreSQL unit boundaries.

(in-package #:pg)

(defparameter +sql-size-units+ '("bytes" "kB" "MB" "GB" "TB" "PB"))

(defun sql-size-pretty (size)
  "Render a byte count using PostgreSQL's signed rounding and unit boundaries."
  (when (sql-numeric-special-p size)
    (return-from sql-size-pretty (format nil "~a PB" (sql-numeric-output size))))
  (let ((bytes (sql-numeric-rational size)))
    (when (< (abs bytes) 10240)
      (return-from sql-size-pretty (format nil "~a bytes" (sql-numeric-output size))))
    ;; Carry one fractional bit so half units round away from zero.
    (loop with magnitude = (truncate (abs bytes) 512)
          for (unit . remaining) on (rest +sql-size-units+)
          when (or (null remaining) (< magnitude 20479))
            return (format nil "~d ~a" (* (signum (numerator bytes))
                                          (ash (1+ magnitude) -1)) unit)
          do (setf magnitude (ash magnitude -10)))))

(defun sql-size-bytes (text)
  "Parse a decimal byte count and optional size unit, then convert it to bigint.
Scan the decimal prefix because numeric input also accepts radix prefixes,
underscores and special values that PostgreSQL rejects as sizes."
  (let* ((space +sql-numeric-whitespace+)
         (input (string-trim space text))
         (end (length input)))
    (labels ((peek (position)
               (when (< position end) (char input position)))
             (skip-sign (position)
               (if (find (peek position) "+-") (1+ position) position))
             (skip-digits (position)
               (or (position-if-not (lambda (character) (sql-number-digit-p character 10))
                                    input :start position)
                   end)))
      (let* ((start (skip-sign 0))
             (whole-end (skip-digits start))
             (fraction-start (if (eql (peek whole-end) #\.) (1+ whole-end) whole-end))
             (number-end (skip-digits fraction-start)))
        (when (and (= start whole-end) (= fraction-start number-end))
          (ereport "22023" "invalid size: \"~a\"" text))
        ;; C locates the exponent with strtol, which skips leading whitespace.
        ;; Numeric input then rejects whitespace inside the captured number.
        (when (find (peek number-end) "eE")
          (let* ((exponent (position-if-not (lambda (character) (member character space))
                                            input :start (1+ number-end)))
                 (digits (and exponent (skip-sign exponent)))
                 (exponent-end (and digits (skip-digits digits))))
            (when (and exponent-end (> exponent-end digits))
              (setf number-end exponent-end))))
        (let* ((number (sql-numeric-input (subseq input 0 number-end)))
               (unit (string-left-trim space (subseq input number-end)))
               (power (or (position unit +sql-size-units+
                                    :test #'string-equal)
                          (when (or (zerop (length unit)) (string-equal unit "B")) 0))))
          (unless power
            (ereport "22023" "invalid size: \"~a\"" text
                     :detail (format nil "Invalid size unit: \"~a\"." unit)
                     :hint "Valid units are \"bytes\", \"B\", \"kB\", \"MB\", \"GB\", \"TB\", and \"PB\"."))
          (sql-cast-value (if (zerop power) number
                              (sql-numeric-arithmetic "*" number (ash 1 (* 10 power))))
                          :numeric :int8 -1))))))
