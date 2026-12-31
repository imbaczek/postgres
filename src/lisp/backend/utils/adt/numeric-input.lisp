;;;; Text input and checked digit assembly for exact numeric values.

(in-package #:pg)

(defun sql-number-digit-p (character radix)
  (and character (< (char-code character) 128) (digit-char-p character radix)))

(defparameter +sql-numeric-whitespace+ (mapcar #'code-char '(9 10 11 12 13 32)))

(declaim (inline combine-numeric-digits))

(defun combine-numeric-digits (count width next)
  "Read COUNT digits of WIDTH decimal places in input order.
PARSE-INTEGER and a running multiply-add both copy an ever larger bignum
per digit. Combine wide ranges in halves, as write-packed-numeric-digits
does for output. NEXT validates each digit in its native representation."
  (declare (type (and fixnum unsigned-byte) count)
           (type (member 1 4) width)
           (type function next)
           (dynamic-extent next))
  (let ((limit (if (= width 1) +numeric-fixnum-digits+ 4))
        (base (if (= width 1) 10 10000)))
    (labels ((read-part (start size)
               (if (<= size limit)
                   (loop with value of-type fixnum = 0
                         for i from start repeat size
                         do (setf value (+ (* base value) (funcall next i)))
                         finally (return value))
                   (let* ((low (floor size 2))
                          (high (- size low))
                          (left (read-part start high))
                          (right (read-part (+ start high) low)))
                     (if (zerop left) right
                         (+ (* left (sql-numeric-power-of-ten (* width low))) right))))))
      (read-part 0 count))))

(defun wide-numeric-input-coefficient (input start digits scale)
  "Read an already validated decimal significand, skipping its dot and separators.
Check the storage limit after the exponent and trailing syntax, before building
a bignum. Leading zeroes don't contribute to weight, even at negative scales."
  (loop while (plusp digits)
        do (case (char input start)
             (#\0 (decf digits))
             ((#\_ #\.))
             (otherwise (return)))
           (incf start)
           (when (zerop (logand start 4095)) (check-for-interrupts)))
  (when (and (plusp digits) (> digits (+ +numeric-max-integral-digits+ scale)))
    (ereport "22003" "value overflows numeric format"))
  (combine-numeric-digits
   digits 1
   (lambda (i)
     (when (= 4095 (logand i 4095)) (check-for-interrupts))
     (loop for c = (char input start)
           do (incf start)
           unless (or (char= c #\_) (char= c #\.))
             return (- (char-code c) (char-code #\0))))))

(declaim (inline decimal-from-numeric-groups))

(defun decimal-from-numeric-groups (value count weight scale negative &key stored)
  "Place the decimal point in COUNT validated base-10000 digits.
A signed 16-bit WEIGHT allows at most 32768 groups before the point.
numeric_recv truncates excess digits. Stored values must be exact."
  (let* ((power (+ scale (* 4 (- (1+ weight) count))))
         (coefficient
           (cond ((zerop value) 0)
                 ((minusp power)
                  (multiple-value-bind (q remainder)
                      (floor value (sql-numeric-power-of-ten (- power)))
                    (when (and stored (plusp remainder))
                      (ereport "XX001" "invalid packed numeric"))
                    q))
                 (t (* value (sql-numeric-power-of-ten power))))))
    (make-sql-decimal (if negative (- coefficient) coefficient) scale)))

(defun read-numeric-radix-digits (input start base invalid)
  "Read unsigned binary, octal or hex digits after a prefix.
As in set_var_from_non_decimal_integer_str, check the numeric weight
after each int64 group, before reporting any trailing junk. PARSE-INTEGER
also accepts signs and lacks PostgreSQL's digit separator rules."
  (declare (type string input)
           (type fixnum start)
           (type (member 2 8 16) base)
           (type function invalid)
           (dynamic-extent invalid))
  ;; SBCL would fold a literal EXPT into a large FASL integer and allocate
  ;; 2.5 GiB reconstructing it. Use the existing power function at load time.
  (let ((limit (load-time-value (sql-numeric-power-of-ten +numeric-max-integral-digits+) t))
        (group-limit (floor +int8-max+ base))
        (coefficient 0) (chunk 0) (bits 0)
        (digits 0) (group 0) (multiplier 1)
        (position start))
    (declare (type fixnum bits digits position)
             (type (unsigned-byte 63) group multiplier))
    (flet ((flush-group (&optional last)
             ;; Accumulate short groups locally. Rebuilding the whole 435412-bit
             ;; value for every int64 group would copy hundreds of megabytes.
             (setf chunk (+ (* chunk multiplier) group))
             (incf bits (1- (integer-length multiplier)))
             ;; The bound can only be reached once the combined bit length
             ;; permits it. Preserve overflow timing at the original group.
             (when (or last (>= bits 4096)
                       (>= (+ (integer-length coefficient) bits) (integer-length limit)))
               (setf coefficient (if (zerop coefficient) chunk (+ (ash coefficient bits) chunk))
                     chunk 0 bits 0)
               (when (>= coefficient limit)
                 (ereport "22003" "value overflows numeric format")))
             (setf group 0 multiplier 1)))
      (loop while (< position (length input))
            for char = (char input position)
            for value = (sql-number-digit-p char base)
            do (cond (value
                      (when (> multiplier group-limit) (flush-group))
                      (setf group (+ (* group base) value)
                            multiplier (* multiplier base))
                      (incf digits) (incf position)
                      (when (zerop (logand digits 4095)) (check-for-interrupts)))
                     ((char= char #\_)
                      (incf position)
                      (unless (and (< position (length input)) (sql-number-digit-p (char input position) base))
                        (funcall invalid)))
                     (t (return))))
      (when (zerop digits) (funcall invalid))
      (if (and (zerop bits) (zerop coefficient))
          (setf coefficient group)
          (flush-group t))
      (unless (= position (length input)) (funcall invalid))
      coefficient)))

(defun sql-numeric-input (text)
  "Read decimal or radix-prefixed integer input and numeric special values without the Lisp reader."
  (let* ((input (string-trim +sql-numeric-whitespace+ text))
         (length (length input)) (position 0) (sign 1) (coefficient 0) (start 0)
         (digits 0) (fractional 0) (exponent 0))
    (labels ((peek () (when (< position length) (char input position)))
             (bad () (ereport "22P02" "invalid input syntax for type numeric: ~s" text))
             (digit () (sql-number-digit-p (peek) 10))
             (read-digits (fraction-p)
               (loop for value = (digit) while value
                     do (when (< digits +numeric-fixnum-digits+)
                          (setf coefficient (+ (* coefficient 10) value)))
                        (incf position) (incf digits)
                        (when (zerop (logand digits 4095)) (check-for-interrupts))
                        (when fraction-p (incf fractional))
                        (when (eql (peek) #\_)
                          (incf position) (unless (digit) (bad))))))
      (when (and (peek) (find (peek) "+-"))
        (when (char= (peek) #\-) (setf sign -1)) (incf position))
      (unless (or (digit) (eql (peek) #\.))
        ;; Like numeric_in, accept either sign for infinity but none for NaN.
        (cond ((string-equal input "nan") (return-from sql-numeric-input :numeric-nan))
              ((or (string-equal input "inf" :start1 position)
                   (string-equal input "infinity" :start1 position))
               (return-from sql-numeric-input
                 (if (minusp sign) :numeric-negative-infinity :numeric-positive-infinity)))
              (t (bad))))
      ;; Non-decimal input is an integer.  As in numeric_in, one underscore
      ;; may follow the base prefix or a digit, and must precede a digit.
      (when (and (< (+ position 1) length) (eql (peek) #\0))
        (let ((base (case (char-downcase (char input (1+ position)))
                      (#\x 16) (#\o 8) (#\b 2))))
          (when base
            (return-from sql-numeric-input
              (make-sql-decimal (* sign (read-numeric-radix-digits input (+ position 2) base #'bad)) 0)))))
      (setf start position)
      (read-digits nil)
      (when (eql (peek) #\.) (incf position) (read-digits t))
      (when (zerop digits) (bad))
      ;; set_var_from_str rejects an excessive exponent while scanning it,
      ;; before trailing syntax is checked.  Storage bounds are checked later,
      ;; after numeric_in has checked the remaining input for junk.
      (when (and (peek) (find (peek) "eE"))
        (incf position)
        (let ((exponent-sign 1) (exponent-digits 0))
          (when (and (peek) (find (peek) "+-"))
            (when (char= (peek) #\-) (setf exponent-sign -1)) (incf position))
          (loop for value = (digit) while value
                do (setf exponent (+ (* exponent 10) value))
                   (incf position) (incf exponent-digits)
                   (when (zerop (logand exponent-digits 4095)) (check-for-interrupts))
                   (when (> exponent (floor +int4-max+ 2))
                     (ereport "22003" "value overflows numeric format"))
                   (when (eql (peek) #\_) (incf position) (unless (digit) (bad))))
          (when (zerop exponent-digits) (bad))
          (setf exponent (* exponent-sign exponent))))
      (unless (= position length) (bad))
      (let ((scale (- fractional exponent)))
        (when (> scale 16383)
          (ereport "22003" "value overflows numeric format"))
        (if (> digits +numeric-fixnum-digits+)
            (setf coefficient (wide-numeric-input-coefficient input start digits scale))
            (check-sql-numeric-weight coefficient scale))
        (if (minusp scale)
            (make-sql-decimal
             (if (zerop coefficient) 0 (* sign coefficient (sql-numeric-power-of-ten (- scale)))) 0)
            (make-sql-decimal (* sign coefficient) scale))))))
