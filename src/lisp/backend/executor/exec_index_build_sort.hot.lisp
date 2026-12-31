;;;; Stable byte passes for private B-tree builds.

(in-package #:pg)

(defun radix-sort-index-byte (entries offset heads tails)
  "Relink equal-width keys stably by one byte, preserving the TID order of
ties. The caller checked key representation and reserved both workspaces.
Bound each uninterrupted batch without testing the index on every entry."
  (declare (type list entries)
           (type (integer 0 23) offset)
           (type (simple-vector 256) heads tails)
           (optimize (speed 3)))
  (fill heads nil)
  (loop while entries
        do (check-for-interrupts)
           (loop repeat 4096 while entries
                 for cell = entries
                 for key of-type (simple-array (unsigned-byte 8) (*)) = (btree-logical-key (caar cell))
                 for digit = (aref key offset)
                 do (setf entries (cdr cell))
                    (if (aref heads digit)
                        (setf (cdr (aref tails digit)) cell)
                        (setf (aref heads digit) cell))
                    (setf (aref tails digit) cell)))
  ;; Terminate the highest bucket, then splice lower buckets before it.
  (loop for digit downfrom 255 to 0
        when (aref heads digit)
          do (setf (cdr (aref tails digit)) entries
                   entries (aref heads digit)))
  entries)
