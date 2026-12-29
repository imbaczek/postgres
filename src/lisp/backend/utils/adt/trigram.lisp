;;;; pg_trgm's padded, case-insensitive sets for UTF8 with LC_CTYPE=C.
(in-package #:pg)

(defun trigram-compact-code (bytes)
  "Pack a three-character UTF8 span wider than three bytes as trgm2int does.
PostgreSQL uses its legacy CRC here. WAL uses CRC32C, whose polynomial
and byte order both differ. C character classification currently excludes
multibyte word characters, so the codec is qualified separately."
  (let ((crc #xffffffff))
    (loop for octet across bytes
          for index = (logxor (ash crc -24) octet)
          do (dotimes (bit 8)
               (setf index (logxor (ash index -1) (if (oddp index) #xedb88320 0))))
             (setf crc (logxor index (ldb (byte 32 0) (ash crc 8)))))
    (let ((value (logxor crc #xffffffff)))
      #+little-endian
      (logior (ash (ldb (byte 8 0) value) 16)
              (logand value #xff00)
              (ldb (byte 8 16) value))
      #-little-endian
      (ash value -8))))

(declaim (inline trigram-word-code trigram-code))

(declaim (inline ascii-lower-code))

(defun ascii-lower-code (code)
  "C/POSIX case folding is identical on Unicode scalar values and UTF-8 bytes."
  (if (<= 65 code 90) (+ code 32) code))

(defun trigram-word-code (character)
  "Fold ASCII letters in place while scanning. Other C word characters are digits."
  (let ((code (ascii-lower-code (char-code character))))
    (when (or (<= 97 code 122) (<= 48 code 57)) code)))

(defun trigram-code (a b c)
  (if (< (logior a b c) 128)
      (logior (ash a 16) (ash b 8) c)
      (trigram-compact-code (string->bytes (map 'string #'code-char (list a b c))))))

(declaim (inline map-trigram-codes))

(defun map-trigram-codes (text function &optional pattern-p)
  "Emit packed trigrams in input order, including duplicates. A bulk
writer groups by code and TID, so it needs neither a sorted set nor an
encoded index key per occurrence. A LIKE wildcard breaks a word boundary.
Return NIL on a dangling escape so the scalar matcher handles 22025."
  (declare (type string text))
  (let ((a 32)
        (b 32))
    (flet ((emit (c)
             (when a (funcall function (trigram-code a b c)))
             (setf a b b c)))
      (loop for index from 0 below (length text)
            for character = (char text index)
            for escaped-p = (and pattern-p (char= character #\\))
            do (when escaped-p
                 (when (= (incf index) (length text))
                   (return-from map-trigram-codes nil))
                 (setf character (char text index)))
               (let ((code (trigram-word-code character)))
                 (cond (code (emit code))
                       ((and pattern-p (not escaped-p) (find character "%_"))
                        ;; Unknown word boundary on both sides. No padding
                        ;; or window spanning this wildcard is mandatory.
                        (setf a nil b nil))
                       (t
                        (when (and b (/= b 32)) (emit 32))
                        (setf a 32 b 32)))))
      (when (and b (/= b 32)) (emit 32)))
    t))

(defconstant +short-trigram-count+ 64
  "Bound both the insertion sort and the stack buffers used by scalar calls.")

(defun sort-unique-trigrams (codes)
  "Sort and compact a private vector with a fill pointer, as in generate_trgm.
SBCL SORT spends most of a short recheck in generic vector access. Use
insertion sort on the unboxed prefix only while its cost is bounded."
  (declare (type (vector (unsigned-byte 32)) codes)
           (optimize (speed 3)))
  (let ((data (sb-ext:array-storage-vector codes))
        (count (length codes))
        (unique 0))
    (declare (type (simple-array (unsigned-byte 32) (*)) data))
    (if (> count +short-trigram-count+)
        (sort codes #'<)
        (loop for i from 1 below count
              for x = (aref data i)
              do (loop for j from i downto 1
                       for prior = (aref data (1- j))
                       while (> prior x)
                       do (setf (aref data j) prior)
                       finally (setf (aref data j) x))))
    (dotimes (i count)
      (let ((code (aref data i)))
        (unless (and (plusp unique) (= code (aref data (1- unique))))
          (setf (aref data unique) code)
          (incf unique))))
    (setf (fill-pointer codes) unique))
  codes)

(defun trigram-set (text &optional pattern-p scratch)
  "Return the sorted unique trgm2int codes. A word contributes at most
one more code than characters. Separators pay for all but the first.
SCRATCH is an optional empty vector borrowed until the caller consumes the set."
  (let ((codes (if (and scratch (< (length text) (array-total-size scratch)))
                   scratch
                   (make-array (1+ (length text)) :element-type '(unsigned-byte 32)
                                                  :fill-pointer 0))))
    (when (map-trigram-codes text (lambda (code) (vector-push code codes)) pattern-p)
      (sort-unique-trigrams codes))))

(defun trigram-set-similarity (left right)
  "Merge sorted sets and round the intersection/union score as C float4."
  (declare (type (vector (unsigned-byte 32)) left right))
  (let ((n (length left))
        (m (length right))
        (i 0) (j 0) (common 0))
    (declare (type fixnum i j common))
    (when (or (zerop n) (zerop m))
      (return-from trigram-set-similarity 0f0))
    (loop while (and (< i n) (< j m))
          for a = (aref left i)
          for b = (aref right j)
          do (cond ((< a b) (incf i))
                   ((> a b) (incf j))
                   (t (incf i) (incf j) (incf common))))
    (/ (float common 1f0) (float (- (+ n m) common) 1f0))))

(defun sql-similarity (left right &optional right-set)
  "Neither trigram set escapes this comparison. Scan filters may supply
the precomputed right-hand key, which can live across many rechecks."
  (let ((a (make-array +short-trigram-count+ :element-type '(unsigned-byte 32) :fill-pointer 0))
        (b (unless right-set
             (make-array +short-trigram-count+ :element-type '(unsigned-byte 32) :fill-pointer 0))))
    (declare (dynamic-extent a b))
    (trigram-set-similarity (trigram-set left nil a) (or right-set (trigram-set right nil b)))))

(defun sql-similarity-op (left right &optional right-set)
  (>= (sql-similarity left right right-set) (session-trigram-threshold)))
