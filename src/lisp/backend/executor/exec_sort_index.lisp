;;;; Iterate immutable sort permutations and locate integer window partitions.

(in-package #:pg)

(defstruct (compact-sort-index (:constructor make-compact-sort-index (run indices)))
  "The immutable permutation of a single resident sort run."
  (run nil :read-only t) (indices nil :read-only t))

(defun compact-sort-index-item (index ordinal &optional scratch private-p)
  "Reuse the envelope and, for private scratch only, its row buffers."
  (read-compact-sort-run-item (compact-sort-index-run index)
                              (aref (compact-sort-index-indices index) ordinal) scratch private-p))

(defun make-compact-sort-run-reader (run order &optional borrow-p)
  "Share the immutable permutation with independent readers."
  (let* ((indices (compact-sort-run-permutation run order))
         (index (make-compact-sort-index run indices))
         (envelope nil)
         (position 0))
    (values
     (make-sql-iterator
      (lambda ()
        (when (< position (length indices))
          (setf envelope (compact-sort-index-item index position envelope borrow-p))
          (incf position)
          (values envelope t))))
     index)))

(defun window-sort-partition-bounds (index start key-count &optional (key-p t))
  "Return the exclusive end, optional key and end-of-run flag.
Only the initial slice needs a key. Sliding readers serve relative
lookups and never update a ranking transition."
  (let* ((indices (compact-sort-index-indices index))
         (run (compact-sort-index-run index))
         (size (length indices)))
    (assert (and (<= 0 key-count 2) (or (< key-count 2) (compact-sort-run-trailing run))))
    (when (zerop key-count)
      (return-from window-sort-partition-bounds (values size (when key-p #()) t)))
    (let ((trailing (when (= key-count 2) (compact-sort-run-trailing run))))
      (multiple-value-bind (end a b)
          (compact-window-prefix-end indices (compact-sort-run-leading run) trailing start)
        (values end (when key-p (if trailing (vector a b) (vector a))) (= end size))))))

(defun compact-window-singletons-p (index prefix)
  "Check adjacent integer keys before unpacking rows. NIL compares the
complete sort key for RANGE peers. Whole partitions use only their PREFIX
columns, with zero meaning one group for the entire input."
  (let* ((indices (compact-sort-index-indices index))
         (run (compact-sort-index-run index))
         (leading (compact-sort-run-leading run))
         (trailing (and (or (null prefix) (= prefix 2)) (compact-sort-run-trailing run))))
    (declare (type (simple-array (unsigned-byte 32) (*)) indices)
             (type (simple-array (signed-byte 32) (*)) leading)
             (type (or null (simple-array (signed-byte 32) (*))) trailing)
             (optimize (speed 3)))
    (when (eql prefix 0) (return-from compact-window-singletons-p nil))
    (loop for i from 1 below (length indices)
          for left = (aref indices (1- i))
          for right = (aref indices i)
          when (zerop (mod i +radix-sort-chunk-positions+)) do (check-for-interrupts)
            never (and (= (aref leading left) (aref leading right))
                       (or (null trailing) (= (aref trailing left) (aref trailing right)))))))
