;;;; Read and validate the on-disk bootstrap verifier for role creation and startup.

(in-package #:pg)

(defun authentication-entry-exists-p (path)
  (handler-case (progn (sb-posix:lstat (namestring path)) t)
    (sb-posix:syscall-error (condition)
      (if (= sb-posix:enoent (sb-posix:syscall-errno condition)) nil (error condition)))))

(defun bootstrap-scram-hex (text size)
  (unless (= (length text) (* 2 size))
    (error "invalid bootstrap SCRAM verifier"))
  (let ((bytes (make-array size :element-type '(unsigned-byte 8))))
    (dotimes (index size bytes)
      (let* ((offset (* 2 index))
             (high (digit-char-p (char text offset) 16))
             (low (digit-char-p (char text (1+ offset)) 16)))
        (unless (and high low) (error "invalid bootstrap SCRAM verifier"))
        (setf (aref bytes index) (+ (* 16 high) low))))))

(defconstant +bootstrap-scram-maximum-bytes+ 255)

(defun bootstrap-scram-path-p (name)
  (equal name "global/pg_bootstrap_scram"))

(defun read-bootstrap-scram-stream (stream)
  (let* ((stat (sb-posix:fstat (sb-sys:fd-stream-fd stream)))
         (mode (sb-posix:stat-mode stat))
         (buffer (make-string (1+ +bootstrap-scram-maximum-bytes+))))
    (unless (and (sb-posix:s-isreg mode) (zerop (logand mode #o077))
                 (= (sb-posix:stat-uid stat) (sb-posix:geteuid)))
      (error "invalid bootstrap SCRAM verifier file"))
    (let ((count (read-sequence buffer stream)))
      (unless (and (< 1 count (length buffer))
                   (char= (char buffer (1- count)) #\Newline)
                   (loop for i below count always (< (char-code (char buffer i)) 128)))
        (error "invalid bootstrap SCRAM verifier file"))
      (let ((fields (uiop:split-string (subseq buffer 0 (1- count)) :separator " ")))
        (unless (= 5 (length fields)) (error "invalid bootstrap SCRAM verifier"))
        (destructuring-bind (tag rounds salt stored server) fields
          (unless (and (string= tag "PGSCRAM1") (plusp (length rounds)) (every #'digit-char-p rounds))
            (error "invalid bootstrap SCRAM verifier"))
          (let ((iterations (parse-integer rounds)))
            (unless (<= 1 iterations #x7fffffff)
              (error "invalid bootstrap SCRAM iteration count"))
            (values (list (bootstrap-scram-hex salt 16) iterations
                          (bootstrap-scram-hex stored 32) (bootstrap-scram-hex server 32))
                    (subseq buffer 0 count))))))))

(defun read-bootstrap-scram-verifier ()
  "Load the private bootstrap verifier and return its validated file text as a second value."
  (let ((path (pgdata-path "global/pg_bootstrap_scram")))
    (if *physical-image-context*
        (with-physical-image-input (stream path :external-format :latin-1)
          (read-bootstrap-scram-stream stream))
        (sb-sys:without-interrupts
          (let ((fd nil) (stream nil))
            (unwind-protect
                 (progn
                   (setf fd (port-open-file (namestring path)
                                            (logior sb-posix:o-rdonly sb-posix:o-nofollow
                                                    sb-posix:o-nonblock))
                         stream (sb-sys:make-fd-stream fd :input t :element-type 'character
                                                          :external-format :latin-1))
                   (sb-sys:with-local-interrupts (read-bootstrap-scram-stream stream)))
              (if stream (close stream) (when fd (sb-posix:close fd)))))))))
