;;;; Search ordered int4 window keys without unpacking or retaining a row.

(in-package #:pg)

(defun compact-window-prefix-end (indices leading trailing start)
  "Return the first ordinal outside START's key group and the one or two key values.
INDICES is the immutable permutation of a packed int4 window run. Equal
prefixes are contiguous regardless of sort direction. Probe the neighbor
first to keep singleton partitions constant time."
  (declare (type (simple-array (unsigned-byte 32) (*)) indices)
           (type (simple-array (signed-byte 32) (*)) leading)
           (type (or null (simple-array (signed-byte 32) (*))) trailing)
           (type fixnum start)
           (optimize (speed 3) (safety 1)))
  (let* ((slot (aref indices start))
         (a (aref leading slot))
         (b (when trailing (aref trailing slot)))
         (next (1+ start))
         (end (length indices)))
    (flet ((same-p (ordinal)
             (let ((i (aref indices ordinal)))
               (and (= a (aref leading i))
                    (or (not trailing) (= b (aref trailing i)))))))
      (when (and (< next end) (same-p next))
        (incf next)
        (loop while (< next end)
              for mid = (+ next (ash (- end next) -1))
              do (if (same-p mid) (setf next (1+ mid)) (setf end mid))))
      (values next a b))))
