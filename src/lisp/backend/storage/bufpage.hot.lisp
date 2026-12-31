;;;; Packed byte ordering shared by page and complete-vector comparisons.

(in-package #:pg)

(declaim (sb-ext:maybe-inline compare-packed-octet-spans))

(defun compare-packed-octet-spans (left left-start left-size right right-start right-size &optional (start 0))
  "Order two bounded byte spans after START equal prefix bytes. The sign
gives their order. Callers doing three-way dispatch must take SIGNUM."
  (declare (type (simple-array (unsigned-byte 8) (*)) left right)
           (type fixnum left-start left-size right-start right-size start)
           (optimize (speed 3) (safety 1)))
  (loop for i from start below (min left-size right-size)
        for j from (+ right-start start)
        for a = (aref left (the fixnum (+ left-start i)))
        for b = (aref right j)
        unless (= a b) return (- a b)
          finally (return (- left-size right-size))))
