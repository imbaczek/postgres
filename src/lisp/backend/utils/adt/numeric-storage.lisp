;;;; PostgreSQL packed finite Numeric representation (numeric.c:make_result).
(in-package #:pg)

(declaim (inline numeric-encoding-groups write-numeric-digits))

(defun numeric-encoding-groups (value &optional limit)
  "Return the aligned magnitude, base-10000 group count, weight, scale and sign.
An optional byte budget rules out very large inputs before digit counting.
The caller accounts for its own header before checking the final weight."
  (unless (or (integerp value) (sql-decimal-p value))
    (error "Packed numeric requires a finite value"))
  (let ((scale (sql-numeric-scale value))
        (coefficient (sql-numeric-coefficient value)))
    (unless (typep scale '(integer 0 16383))
      (error "Invalid packed numeric scale"))
    ;; Each base-10000 group fits in 14 bits.
    (when (and limit (> (integer-length coefficient) (* 7 limit)))
      (return-from numeric-encoding-groups nil))
    (let* ((magnitude (* (abs coefficient) (sql-numeric-power-of-ten (mod (- scale) 4))))
           (groups (if (zerop magnitude) 0 (ceiling (sql-numeric-digit-count magnitude) 4)))
           (weight (if (zerop groups) 0 (- groups (ceiling scale 4) 1))))
      (values magnitude groups weight scale (minusp coefficient)))))

(defun write-numeric-digits (bytes start end magnitude groups store)
  "Emit GROUPS base-10000 digits with STORE and return the end after trimming
low zero groups. Both byte orders encode zero identically. Split large
coefficients in half to avoid dividing an entire bignum once per digit."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type (and fixnum unsigned-byte) start end groups)
           (type unsigned-byte magnitude)
           (type function store)
           (dynamic-extent store))
  (labels ((write-part (position number count)
             (declare (type (and fixnum unsigned-byte) position count))
             (if (<= count 4)
                 ;; Four base-10000 digits fit in a positive 64-bit Lisp fixnum.
                 (let ((value number))
                   (declare (type (integer 0 9999999999999999) value))
                   (loop for offset downfrom (- position 2) by 2 repeat count
                         do (multiple-value-bind (quotient digit) (truncate value 10000)
                              (funcall store bytes offset digit)
                              (setf value quotient))))
                 (let ((low (floor count 2)))
                   (multiple-value-bind (high-part low-part)
                       (truncate number (sql-numeric-power-of-ten (* 4 low)))
                     (write-part (- position (* 2 low)) high-part (- count low))
                     (write-part position low-part low))))))
    (write-part end magnitude groups))
  (loop while (and (> end start) (zerop (page-u16 bytes (- end 2))))
        do (decf end 2))
  end)

(defun sql-numeric-to-packed-octets (value &key (varlena-header-p t) limit)
  "Encode finite Numeric as little-endian base-10000 digits.
Heap tuple formation supplies its own varlena header. JSONB uses the complete datum.
Keep the display scale when stripping low zero groups, as in numeric.c's
make_result_safe. For speculative writes LIMIT bounds the workspace before
zero groups are stripped. A NIL result requests the scalar path."
  (multiple-value-bind (magnitude groups weight scale negative) (numeric-encoding-groups value limit)
    (unless magnitude (return-from sql-numeric-to-packed-octets nil))
    (let* ((short (and (<= scale 63) (<= -64 weight 63)))
           (start (if varlena-header-p 4 0))
           (digits-start (+ start (if short 2 4)))
           (size (+ digits-start (* 2 groups))))
      (when (and limit (> size limit)) (return-from sql-numeric-to-packed-octets nil))
      (unless (<= -32768 weight 32767)
        (error "Packed numeric weight out of range"))
      (let ((bytes (make-array size :element-type '(unsigned-byte 8))))
        (if short
            (page-set-u16 bytes start
                          (logior #x8000 (if negative #x2000 0)
                                  (ash scale 7) (logand weight #x7f)))
            (progn
              (page-set-u16 bytes start (logior (if negative #x4000 0) scale))
              (page-set-u16 bytes (+ start 2) (logand weight #xffff))))
        (let ((end (write-numeric-digits bytes digits-start size magnitude groups #'page-set-u16)))
          (when varlena-header-p (page-set-u32 bytes 0 (ash end 2)))
          (if (= end size) bytes (subseq bytes 0 end)))))))

(defun sql-numeric-from-packed-payload (bytes start end)
  "Decode a finite packed Numeric payload bounded by START and END."
  (labels ((bad () (ereport "XX001" "invalid packed numeric")))
    (unless (<= 0 start (+ start 2) end (length bytes))
      (bad))
    (let* ((header (page-u16 bytes start))
           (kind (logand header #xc000))
           (short (= kind #x8000))
           (digits-start (+ start (if short 2 4))))
      (unless (and (member kind '(#x0000 #x4000 #x8000))
                   (>= end digits-start)
                   (evenp (- end digits-start)))
        (bad))
      (let* ((negative (if short (logbitp 13 header) (= kind #x4000)))
             (scale (if short (ldb (byte 6 7) header) (logand header #x3fff)))
             (encoded-weight (if short (logand header #x7f) (page-u16 bytes (+ start 2))))
             (weight (if short
                         (if (logbitp 6 encoded-weight) (- encoded-weight 128) encoded-weight)
                         (if (logbitp 15 encoded-weight) (- encoded-weight 65536) encoded-weight)))
             (count (/ (- end digits-start) 2))
             (accumulator
               (combine-numeric-digits
                count 4
                (lambda (i)
                  (let ((digit (page-u16 bytes (+ digits-start (* i 2)))))
                    (unless (< digit 10000) (bad))
                    digit)))))
        (decimal-from-numeric-groups accumulator count weight scale negative :stored t)))))

(defun sql-numeric-from-packed-octets (bytes)
  "Decode finite Numeric with a four-byte header.
Noncanonical zero digits and weights are accepted."
  (check-type bytes (vector (unsigned-byte 8)))
  (unless (and (>= (length bytes) 6)
               (= (page-u32 bytes 0) (ash (length bytes) 2)))
    (ereport "XX001" "invalid packed numeric"))
  (sql-numeric-from-packed-payload bytes 4 (length bytes)))

(defun sql-numeric-to-varlena-payload (value &optional limit)
  "Encode numeric VALUE without the outer varlena header. LIMIT bounds
speculative storage, as for the packed finite form. Return NIL to defer."
  (when (and limit (< limit 2)) (return-from sql-numeric-to-varlena-payload nil))
  (let ((special (case value
                   (:numeric-nan #xc000)
                   (:numeric-positive-infinity #xd000)
                   (:numeric-negative-infinity #xf000))))
    (if special
        (let ((bytes (make-array 2 :element-type '(unsigned-byte 8))))
          (page-set-u16 bytes 0 special)
          bytes)
        (sql-numeric-to-packed-octets value :varlena-header-p nil :limit limit))))

(defun short-numeric-payload-may-match-p (key page start end)
  "Compare canonical short Numeric payloads with the same display scale.
Pass unfamiliar layouts through to the ordinary decimal comparator."
  (let ((digits-start (+ start 2)))
    (or (< end (+ digits-start 2))
        (oddp (- end digits-start))
        (/= (logand (page-u16 page start) #xdf80)
            (logand (page-u16 key 0) #xdf80))
        (zerop (page-u16 page digits-start))
        (zerop (page-u16 page (- end 2)))
        (and (= (length key) (- end start))
             (zerop (compare-octet-vector-to-span key page start (- end start)))))))

(defun sql-numeric-from-varlena-payload (payload &key (start 0) (end (length payload)))
  "Decode finite or special Numeric from an octet span."
  (check-type payload (vector (unsigned-byte 8)))
  (unless (<= 0 start (+ start 2) end (length payload))
    (ereport "XX001" "invalid packed numeric"))
  (let ((header (page-u16 payload start)))
    (if (= (logand header #xc000) #xc000)
        (progn
          (unless (= (+ start 2) end) (ereport "XX001" "invalid packed numeric"))
          (case header
            (#xc000 :numeric-nan)
            (#xd000 :numeric-positive-infinity)
            (#xf000 :numeric-negative-infinity)
            (otherwise (ereport "XX001" "invalid packed numeric"))))
        (sql-numeric-from-packed-payload payload start end))))
