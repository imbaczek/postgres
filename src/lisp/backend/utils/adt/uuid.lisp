;;;; uuid.lisp -- SQL UUID values and their PostgreSQL input/output forms.

(in-package #:pg)

(defconstant +sql-uuid-size+ 16)

(defstruct (sql-uuid (:constructor %make-sql-uuid (bytes)) (:copier nil))
  "A UUID owns its octets. Keep the backing vector private and copy across buffers."
  (bytes (error "UUID octets required")
   :type (simple-array (unsigned-byte 8) (16)) :read-only t))

(defun sql-uuid-from-octets (source &optional (start 0) reuse)
  "Read one UUID from SOURCE without retaining the input buffer.
REUSE may supply an exclusively owned UUID whose previous value is dead."
  (unless (<= 0 start (+ start +sql-uuid-size+) (length source))
    (error "invalid UUID byte range"))
  (when (and (sql-uuid-p reuse) (typep start 'fixnum)
             (typep source '(simple-array (unsigned-byte 8) (*))))
    (locally (declare (optimize (speed 3)))
      (replace (sql-uuid-bytes reuse) source :start2 start :end2 (+ start +sql-uuid-size+)))
    (return-from sql-uuid-from-octets reuse))
  (%make-sql-uuid
   (if (typep source '(simple-array (unsigned-byte 8) (*)))
       (subseq source start (+ start +sql-uuid-size+))
       (let ((bytes (make-array +sql-uuid-size+ :element-type '(unsigned-byte 8))))
         (replace bytes source :start2 start :end2 (+ start +sql-uuid-size+))
         bytes))))

(defun sql-uuid-copy-octets (value target &optional (start 0))
  "Copy VALUE to writable octets in TARGET at START."
  (unless (<= 0 start (+ start +sql-uuid-size+) (length target))
    (error "invalid UUID byte range"))
  (replace target (sql-uuid-bytes value) :start1 start))

(defun sql-uuid-from-bytea (value)
  (unless (= (length value) +sql-uuid-size+)
    (ereport "22P03" "invalid input length for type uuid"))
  (sql-uuid-from-octets value))

(defun sql-uuid-to-bytea (value)
  (copy-seq (sql-uuid-bytes value)))

(defun sql-uuid-hex-value (character)
  (cond ((char<= #\0 character #\9) (- (char-code character) (char-code #\0)))
        ((char<= #\a character #\f) (+ 10 (- (char-code character) (char-code #\a))))
        ((char<= #\A character #\F) (+ 10 (- (char-code character) (char-code #\A))))))

(defun sql-uuid-input (source)
  "Parse 32 ASCII hex digits with optional braces and four-digit separators."
  (let* ((length (length source))
         (braced (and (plusp length) (char= (char source 0) #\{)))
         (cursor (if braced 1 0))
         (bytes (make-array +sql-uuid-size+ :element-type '(unsigned-byte 8))))
    (flet ((invalid () (ereport "22P02" "invalid input syntax for type uuid: ~s" source)))
      (dotimes (i +sql-uuid-size+)
        (unless (<= (+ cursor 2) length) (invalid))
        (let ((high (sql-uuid-hex-value (char source cursor)))
              (low (sql-uuid-hex-value (char source (1+ cursor)))))
          (unless (and high low) (invalid))
          (setf (aref bytes i) (+ (ash high 4) low)))
        (incf cursor 2)
        (when (and (oddp i) (< i (1- +sql-uuid-size+)) (< cursor length)
                   (char= (char source cursor) #\-))
          (incf cursor)))
      (when braced
        (unless (and (< cursor length) (char= (char source cursor) #\})) (invalid))
        (incf cursor))
      (unless (= cursor length) (invalid)))
    (%make-sql-uuid bytes)))

(defconstant +sql-uuid-text-size+ 36)

(declaim (inline write-sql-uuid-text))

(defun write-sql-uuid-text (value target cursor)
  "Store the canonical spelling and return its exclusive end. The caller
must reserve 36 positions. DataRow can use its octet buffer directly
because every character written by uuid_out is ASCII."
  (declare (type (or simple-string (simple-array (unsigned-byte 8) (*))) target)
           (type fixnum cursor))
  (let ((hex "0123456789abcdef"))
    (flet ((emit (character)
             (if (stringp target)
                 (setf (char target cursor) character)
                 (setf (aref target cursor) (char-code character)))
             (incf cursor)))
      (loop for octet across (sql-uuid-bytes value)
            for i from 0
            do (when (member i '(4 6 8 10)) (emit #\-))
               (emit (char hex (ash octet -4)))
               (emit (char hex (logand octet 15))))))
  cursor)

(defun sql-uuid-output (value)
  "Return the canonical lowercase 8-4-4-4-12 spelling."
  (let ((output (make-string +sql-uuid-text-size+)))
    (write-sql-uuid-text value output 0)
    output))

(defun sql-uuid-compare (left right &optional difference-p)
  "Compare UUIDs in unsigned octet order, optionally returning the first difference."
  (declare (optimize (speed 3) (safety 1)))
  (let* ((a (sql-uuid-bytes left)) (b (sql-uuid-bytes right))
                                   (difference (- (aref a 0) (aref b 0))))
    (unless (zerop difference)
      (return-from sql-uuid-compare (if difference-p difference (if (minusp difference) -1 1))))
    (let ((start #-(and sbcl 64-bit) 1
                 #+(and sbcl 64-bit)
                 ;; Word equality skips shared octets independently of endianness.
                 (cond ((/= (sb-kernel:%vector-raw-bits a 0)
                            (sb-kernel:%vector-raw-bits b 0)) 1)
                       ((/= (sb-kernel:%vector-raw-bits a 1)
                            (sb-kernel:%vector-raw-bits b 1)) 8)
                       (t (return-from sql-uuid-compare 0)))))
      (loop for i of-type fixnum from start below 16
            for diff = (- (aref a i) (aref b i))
            unless (zerop diff) return (if difference-p diff (if (minusp diff) -1 1))
              finally (return 0)))))

(defun sql-uuid-hash (value)
  (postgres-hash-octets (sql-uuid-bytes value)))

(defun sql-uuid-hash-extended (value seed)
  (postgres-hash-octets-extended (sql-uuid-bytes value) seed))
