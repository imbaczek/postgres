;;;; Allocation-free JSON string escaping for bounded output writers.

(in-package #:pg)

(declaim (inline json-escape-letter))

(defun json-escape-letter (character)
  "Return the character following a JSON backslash, or NIL for plain text."
  (declare (type character character))
  (case character
    ((#\" #\\) character)
    (#\Backspace #\b)
    (#\Page #\f)
    (#\Newline #\n)
    (#\Return #\r)
    (#\Tab #\t)
    (otherwise (and (< (char-code character) 32) #\u))))

(defun fill-json-string-block (value start output)
  "Escape VALUE from START into caller scratch of at least six characters.
Return the next input position and number of output characters. Keep each
escape intact so the caller can send the block directly to a character stream."
  (declare (type string value) (type fixnum start)
           (type (simple-array character (*)) output)
           (optimize (speed 3) (safety 1)))
  (let ((used 0) (last (- (length output) 6)))
    (declare (type fixnum used last))
    (flet ((put (c) (setf (schar output used) c) (incf used)))
      (declare (inline put))
      (loop for index fixnum from start below (length value)
            while (<= used last)
            do (let* ((c (char value index))
                      (letter (json-escape-letter c)))
                 (cond (letter
                        (put #\\)
                        (put letter)
                        (when (char= letter #\u)
                          (let ((code (char-code c)))
                            (put #\0)
                            (put #\0)
                            (put (char "01" (ash code -4)))
                            (put (char "0123456789abcdef" (logand code 15))))))
                       (t (put c))))
            finally (return (values index used))))))
