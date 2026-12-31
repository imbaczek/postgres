;;;; Value operations for pattern matching, bit strings, integers and arrays.

(in-package #:pg)

(defun like-operator-p (operator)
  (member operator '("~~" "!~~" "~~*" "!~~*") :test #'string=))

(defun pattern-comparison-operator-p (operator)
  (or (like-operator-p operator) (regex-operator-p operator)
      (string= operator "^@")))

(defun sql-lower-c (value)
  "Match formatting.c:asc_tolower for the supported C/POSIX collation."
  (map 'string (lambda (character) (code-char (ascii-lower-code (char-code character)))) value))

(defun sql-text-starts-with (source prefix)
  "Compare only the source prefix under the supported deterministic collations."
  (let ((length (length prefix)))
    (and (>= (length source) length)
         (not (mismatch source prefix :end1 length)))))

(defun sql-like-escape (pattern escape)
  "Translate an explicit LIKE escape to the matcher's backslash convention."
  (when (> (length escape) 1)
    (ereport "22025" "invalid escape string"))
  (let* ((text-p (stringp pattern))
         (backslash (if text-p #\\ 92))
         (escape-character (unless (zerop (length escape)) (elt escape 0))))
    (if (eql escape-character backslash)
        pattern
        (let ((output (make-array (length pattern)
                                  :element-type (if text-p 'character '(unsigned-byte 8))
                                  :adjustable t :fill-pointer 0))
              (escaped-p nil))
          (loop for character across pattern
                do (cond (escaped-p
                          (vector-push-extend character output)
                          (setf escaped-p nil))
                         ((eql character escape-character)
                          (vector-push-extend backslash output)
                          (setf escaped-p t))
                         (t
                          (when (eql character backslash)
                            (vector-push-extend backslash output))
                          (vector-push-extend character output))))
          output))))

(defun sql-like-match-p (value pattern)
  "Match LIKE wildcards by character for text and by byte for bytea."
  (let* ((text-p (stringp value))
         (many (if text-p #\% 37))
         (one (if text-p #\_ 95))
         (escape (if text-p #\\ 92))
         (input 0)
         (token 0)
         (retry-input nil)
         (retry-token nil))
    (loop while (< input (length value))
          for item = (when (< token (length pattern)) (elt pattern token))
          do (cond
               ((eql item many)
                ;; A percent and adjacent underscores can match a single run.
                ;; Check its trailing escape even if the underscores use all input.
                (loop while (< token (length pattern))
                      for wildcard = (elt pattern token)
                      do (cond ((eql wildcard many) (incf token))
                               ((eql wildcard one)
                                (when (= input (length value))
                                  (return-from sql-like-match-p nil))
                                (incf input)
                                (incf token))
                               (t (return))))
                (when (= token (length pattern))
                  (return-from sql-like-match-p t))
                (when (and (= (1+ token) (length pattern))
                           (eql (elt pattern token) escape))
                  (ereport "22025" "LIKE pattern must not end with escape character"))
                (setf retry-input input retry-token token))
               (t
                (let ((escaped-p (eql item escape)))
                  (when escaped-p
                    (when (= (1+ token) (length pattern))
                      (ereport "22025" "LIKE pattern must not end with escape character"))
                    (setf item (elt pattern (1+ token))))
                  (cond ((or (eql item (elt value input)) (and (not escaped-p) (eql item one)))
                         (incf input)
                         (incf token (if escaped-p 2 1)))
                        (retry-token
                         (setf input (incf retry-input) token retry-token))
                        (t (return-from sql-like-match-p nil)))))))
    (loop while (and (< token (length pattern)) (eql (elt pattern token) many))
          do (incf token))
    (= token (length pattern))))

(defun like-infix-literal (pattern fold-p)
  "Prepare a text search key only for %literal%. The scalar matcher
retains patterns with more wildcards, escape handling or errors."
  (let ((end (1- (length pattern))))
    (when (and (plusp end) (char= (char pattern 0) #\%) (char= (char pattern end) #\%)
               (loop for i from 1 below end never (member (char pattern i) '(#\_ #\\ #\%))))
      (let ((literal (subseq pattern 1 end)))
        (if fold-p (sql-lower-c literal) literal)))))

(defun sql-like-operator (operator value pattern &optional literal)
  "LITERAL is a pre-folded key from LIKE-INFIX-LITERAL for a bound scan.
ILIKE under C can test that key without allocating a lowercased row."
  (let* ((fold-p (find #\* operator))
         (matches
           (cond (literal
                  (not (null (if fold-p
                                 (search literal value
                                         :test (lambda (a b) (= (char-code a) (ascii-lower-code (char-code b)))))
                                 (search literal value :test #'char=)))))
                 (fold-p (sql-like-match-p (sql-lower-c value) (sql-lower-c pattern)))
                 (t (sql-like-match-p value pattern)))))
    (if (char= (char operator 0) #\!) (not matches) matches)))

(defun sql-byte-bit-operation (value index input-type bit-p set-p new-value)
  "Apply the C bytea or bit indexing and copy-on-write semantics."
  (let ((limit (if (and bit-p (eq input-type :bytea)) (* 8 (length value)) (length value))))
    (unless (<= 0 index (1- limit))
      (if (eq input-type :bit)
          (ereport "2202E" "bit index ~d out of valid range (0..~d)" index (1- limit))
          (ereport "2202E" "index ~d out of valid range, 0..~d" index (1- limit))))
    (when (and set-p bit-p (not (member new-value '(0 1))))
      (ereport "22023" "new bit must be 0 or 1"))
    (if (eq input-type :bit)
        (if set-p
            (let ((copy (copy-seq value)))
              (setf (char copy index) (if (zerop new-value) #\0 #\1))
              copy)
            (if (char= (char value index) #\1) 1 0))
        (let* ((byte-index (if bit-p (floor index 8) index))
               (byte (aref value byte-index))
               (bit (and bit-p (mod index 8))))
          (if set-p
              (let ((copy (copy-seq value)))
                (setf (aref copy byte-index)
                      (if bit-p
                          (if (zerop new-value) (logandc2 byte (ash 1 bit))
                              (logior byte (ash 1 bit)))
                          (logand new-value 255)))
                copy)
              (if bit-p (if (logbitp bit byte) 1 0) byte))))))

(defun sql-get-byte (value index)
  (sql-byte-bit-operation value index :bytea nil nil nil))

(defun sql-set-byte (value index new-value)
  (sql-byte-bit-operation value index :bytea nil t new-value))

(defun sql-bytea-get-bit (value index)
  (sql-byte-bit-operation value index :bytea t nil nil))

(defun sql-bytea-set-bit (value index bit)
  (sql-byte-bit-operation value index :bytea t t bit))

(defun sql-bit-get-bit (value index)
  (sql-byte-bit-operation value index :bit t nil nil))

(defun sql-bit-set-bit (value index bit)
  (sql-byte-bit-operation value index :bit t t bit))

(defun sql-integer-abs (input type)
  "ABS already produces an integer. Only the result width needs checking."
  (pg.sql-runtime:check-sql-integer-width (abs input) type))

(defun sql-integer-bitwise (op l r type)
  "Evaluate bitwise operators on already coerced, non-NULL integer operands.
C's signed shifts can be undefined or implementation-defined. Match the x86
behavior used by the C peer: mask the count, promote int2 to 32 bits, then
truncate and interpret the result at TYPE's signed width."
  (let* ((bits (ecase type (:int2 16) (:int4 32) (:int8 64)))
         (shift-bits (if (= bits 16) 32 bits))
         (raw (cond ((string= op "&") (logand l r))
                    ((string= op "|") (logior l r))
                    ((string= op "#") (logxor l r))
                    ((string= op "<<") (ash l (mod r shift-bits)))
                    (t (ash l (- (mod r shift-bits))))))
         (unsigned (ldb (byte bits 0) raw)))
    (if (logbitp (1- bits) unsigned) (- unsigned (ash 1 bits)) unsigned)))

(defun sql-negate-value (type value)
  "Negate a non-NULL operand with the overflow rules of its SQL type."
  (case type
    (:interval (sql-interval-add (make-sql-interval 0 0 0) value t))
    (:numeric (sql-numeric-negate value))
    ((:int2 :int4 :int8) (sql-cast-value (- value) type type -1))
    (otherwise (- value))))

(defun sql-array-dims (array)
  "Render bounds even when they are one-based. Catalog vectors are zero-based."
  (if (sql-array-p array)
      (let ((dimensions (sql-array-dimensions array)))
        (if dimensions
            (with-output-to-string (output)
              (loop for low in (sql-array-lower-bounds array)
                    for length in dimensions
                    do (format output "[~d:~d]" low (+ low length -1))))
            +null+))
      (format nil "[0:~d]" (1- (length array)))))

(defun sql-array-ndims (array)
  (if (sql-array-p array)
      (let ((rank (length (sql-array-dimensions array))))
        (if (plusp rank) rank +null+))
      1))

(defun sql-array-cardinality (array)
  (length (if (sql-array-p array) (sql-array-elements array) array)))

(defun sql-array-length (array dimension)
  "Return the requested dimension length, preserving int2vector's single dimension."
  (if (sql-array-p array)
      (let ((dimensions (sql-array-dimensions array)))
        (if (<= 1 dimension (length dimensions))
            (nth (1- dimension) dimensions)
            +null+))
      (if (= dimension 1) (length array) +null+)))

(defun sql-array-lower (array dimension)
  "Return the requested lower bound or SQL NULL for an absent dimension."
  (if (sql-array-p array)
      (let ((bounds (sql-array-lower-bounds array)))
        (if (<= 1 dimension (length bounds)) (nth (1- dimension) bounds) +null+))
      (if (= dimension 1) 0 +null+)))

(defun sql-array-upper (array dimension)
  "Return the requested upper bound, including lower minus one for an empty dimension."
  (let ((lower (sql-array-lower array dimension)))
    (if (eq lower +null+) +null+
        (+ lower (sql-array-length array dimension) -1))))

(defun sql-concatenate-arrays (left right)
  "Join arrays along the outer dimension, retaining its lower bound."
  (cond ((eq left +null+) right)
        ((eq right +null+) left)
        ((zerop (length (sql-array-elements right))) left)
        ((zerop (length (sql-array-elements left))) right)
        (t
         (let* ((left-dims (sql-array-dimensions left))
                (right-dims (sql-array-dimensions right))
                (left-bounds (sql-array-lower-bounds left))
                (right-bounds (sql-array-lower-bounds right))
                (difference (- (length left-dims) (length right-dims)))
                (outer (if (minusp difference) right left))
                (outer-dims (sql-array-dimensions outer)))
           (unless (and (<= -1 difference 1)
                        (equal (if (minusp difference) left-dims (rest left-dims))
                               (if (plusp difference) right-dims (rest right-dims)))
                        (equal (if (minusp difference) left-bounds (rest left-bounds))
                               (if (plusp difference) right-bounds (rest right-bounds))))
             (ereport "2202E" "cannot concatenate incompatible arrays"))
           (make-sql-array
            :element-type-id (sql-array-element-type-id outer)
            :elements (concatenate 'vector (sql-array-elements left) (sql-array-elements right))
            :dimensions (cons (+ (first outer-dims)
                                 (if (zerop difference) (first right-dims) 1))
                              (rest outer-dims))
            :lower-bounds (sql-array-lower-bounds outer))))))
