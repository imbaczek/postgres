;;;; varbit.c fixed-bit expression input and explicit casts.
(in-package #:pg)

(defconstant +sql-bit-max-typmod+ (* 10485760 8))
(defconstant +sql-bit-max-input-length+ #x7ffffff8)

(declaim (ftype function sql-cast-integer-input))

(defun sql-bit-validate-typmod (length)
  (when (< length 1)
    (ereport "22023" "length for type bit must be at least 1"))
  (when (> length +sql-bit-max-typmod+)
    (ereport "22023" "length for type bit cannot exceed ~d" +sql-bit-max-typmod+))
  length)

(defun sql-bit-input (text &optional (typmod -1))
  "Match bit_in; a supplied input typmod requires exact length before digit checks."
  (let* ((prefix (and (plusp (length text)) (char text 0)))
         (hex-p (and prefix (find prefix "xX")))
         (offset (if (and prefix (find prefix "bBxX")) 1 0))
         (size (- (length text) offset))
         (bit-length (* size (if hex-p 4 1))))
    (when (> bit-length +sql-bit-max-input-length+)
      (ereport "54000" "bit string length exceeds the maximum allowed (~d)" +sql-bit-max-input-length+))
    (when (and (plusp typmod) (/= bit-length typmod))
      (ereport "22026" "bit string length ~d does not match type bit(~d)" bit-length typmod))
    (let ((result (make-string bit-length :initial-element #\0)))
      (loop for position from offset below (length text)
            for character = (char text position)
            for index from 0
            do (if hex-p
                   (let ((digit (and (< (char-code character) 128) (digit-char-p character 16))))
                     (unless digit (ereport "22P02" "\"~a\" is not a valid hexadecimal digit" character))
                     (dotimes (bit 4)
                       (when (logbitp (- 3 bit) digit)
                         (setf (char result (+ (* index 4) bit)) #\1))))
                   (progn
                     (unless (find character "01")
                       (ereport "22P02" "\"~a\" is not a valid binary digit" character))
                     (setf (char result index) character))))
      result)))

(defun sql-bitwise-logical (operator left right)
  "Combine equally sized bit strings, retaining their logical length."
  (let ((operation (cond ((string= operator "&") :and)
                         ((string= operator "|") :or)
                         (t :xor)))
        (length (length left)))
    (unless (= length (length right))
      (ereport "22026" "cannot ~a bit strings of different sizes" operation))
    (map 'base-string
         (lambda (a b)
           (if (ecase operation
                 (:and (and (char= a #\1) (char= b #\1)))
                 (:or (or (char= a #\1) (char= b #\1)))
                 (:xor (char/= a b)))
               #\1 #\0))
         left right)))

(defun check-sql-bit-result-length (length)
  "Reject bit-string results that cannot be represented in PostgreSQL."
  (when (> length +sql-bit-max-input-length+)
    (ereport "54000" "bit string length exceeds the maximum allowed (~d)" +sql-bit-max-input-length+)))

(defun sql-bit-concat (left right)
  "Join bit strings without padding between their logical boundaries."
  (check-sql-bit-result-length (+ (length left) (length right)))
  (concatenate 'base-string left right))

(defun sql-bit-complement (bits)
  (map 'base-string (lambda (bit) (if (char= bit #\0) #\1 #\0)) bits))

(defun sql-bit-shift (bits count left-p)
  "Shift a fixed-width bit string, reversing direction for a negative count."
  (if (zerop count)
      bits
      (let* ((length (length bits))
             (amount (min (abs count) length))
             (result (make-string length :element-type 'base-char :initial-element #\0)))
        (if (if (minusp count) (not left-p) left-p)
            (replace result bits :start2 amount)
            (replace result bits :start1 amount))
        result)))

(defun sql-bit-support-compare (left right)
  "Compare the padded octets used by C bit_cmp without packing both strings."
  (let* ((left-length (length left))
         (right-length (length right))
         (first (mismatch left right)))
    (unless first
      (return-from sql-bit-support-compare 0))
    (let* ((start (logandc2 first 7))
           (delta (when (< start (min left-length right-length))
                    (loop for index from first below (+ start 8)
                          for weight = (ash 128 (- start first)) then (ash weight -1)
                          sum (- (if (and (< index left-length)
                                          (char= (char left index) #\1)) weight 0)
                                 (if (and (< index right-length)
                                          (char= (char right index) #\1)) weight 0))))))
      (if (and delta (not (zerop delta)))
          delta
          (signum (- left-length right-length))))))

(defun pack-sql-bit-bytes (bits bytes start)
  "Write MSB-first bits into a zero-initialized region."
  (loop for bit across bits for index from 0
        when (char= bit #\1)
          do (setf (ldb (byte 1 (- 7 (logand index 7)))
                        (aref bytes (+ start (ash index -3))))
                   1))
  bytes)

(defun unpack-sql-bit-bytes (bytes start count)
  "Decode COUNT bits from a bounds-checked payload, ignoring padding."
  (let ((bits (make-string count :element-type 'base-char :initial-element #\0)))
    (dotimes (index count bits)
      (when (logbitp (- 7 (logand index 7)) (aref bytes (+ start (ash index -3))))
        (setf (char bits index) #\1)))))

(defun sql-bit-resize (bits typmod)
  "Explicit bit casts preserve leftmost bits and zero-pad on the right."
  (if (or (<= typmod 0) (= typmod (length bits))) bits
      (let ((result (make-string typmod :initial-element #\0)))
        (replace result bits :end2 (min typmod (length bits)))
        result)))

(defun sql-integer-to-bit (value typmod)
  "Keep low bits and sign-extend at the left, matching bitfromint4/bitfromint8."
  (let* ((size (if (<= 1 typmod +sql-bit-max-input-length+) typmod 1))
         (result (make-string size :initial-element #\0)))
    (dotimes (index size result)
      (when (logbitp index value)
        (setf (char result (- size index 1)) #\1)))))

(defun sql-bit-to-integer (bits width)
  "Interpret the bit pattern at destination width, not the string's own width."
  (when (> (length bits) width)
    (ereport "22003" "~a out of range" (if (= width 32) "integer" "bigint")))
  (let ((value (if (zerop (length bits)) 0 (parse-integer bits :radix 2))))
    (if (logbitp (1- width) value) (- value (ash 1 width)) value)))
