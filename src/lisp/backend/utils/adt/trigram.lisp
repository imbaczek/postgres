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

(defun trigram-word-code (character)
  "Fold ASCII letters in place while scanning. Other C word characters are digits."
  (let ((code (char-code character)))
    (cond ((<= 65 code 90) (+ code 32))
          ((or (<= 97 code 122) (<= 48 code 57)) code))))

(defun trigram-code (a b c)
  (if (< (logior a b c) 128)
      (logior (ash a 16) (ash b 8) c)
      (trigram-compact-code (string->bytes (map 'string #'code-char (list a b c))))))

(defun trigram-set (text &optional pattern-p)
  "Return the sorted unique trgm2int codes. A word contributes at most
one more code than characters. Separators pay for all but the first.
For a LIKE pattern require only codes shared by every matching string.
A dangling escape forces scalar evaluation, which may signal 22025."
  (declare (type string text))
  (let ((codes (make-array (1+ (length text)) :element-type '(unsigned-byte 32)
                                              :fill-pointer 0))
        (a 32)
        (b 32))
    (flet ((emit (c)
             (when a (vector-push (trigram-code a b c) codes))
             (setf a b b c)))
      (loop for index from 0 below (length text)
            for character = (char text index)
            for escaped-p = (and pattern-p (char= character #\\))
            do (when escaped-p
                 (when (= (incf index) (length text))
                   (return-from trigram-set nil))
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
    (sort codes #'<)
    (let ((n 0))
      (loop for code across codes
            unless (and (plusp n) (= code (aref codes (1- n))))
              do (setf (aref codes n) code) (incf n))
      (setf (fill-pointer codes) n))
    codes))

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

(defun sql-similarity (left right)
  (trigram-set-similarity (trigram-set left) (trigram-set right)))

(defun sql-similarity-op (left right)
  (>= (sql-similarity left right) (session-trigram-threshold)))
