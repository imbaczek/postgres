;;;; String, bit, array and Unicode functions over SQL values.

(in-package #:pg)

(defparameter +sql-unicode-normal-forms+
  '(("NFC" . :nfc) ("NFD" . :nfd) ("NFKC" . :nfkc) ("NFKD" . :nfkd)))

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

(defun sql-varlena-octet-length (value)
  "Read a scan-private size or count the octets of an ordinary SQL value."
  (typecase value
    (heap-inline-octet-count (heap-inline-octet-count-size value))
    (string (sql-text-octet-length value))
    (t (length value))))
