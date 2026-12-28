;;;; brin_minmax.lisp -- Fixed-width BRIN min/max operator classes.

(in-package #:pg)

(defconstant +brin-default-pages-per-range+ 128)

(defun brin-pages-per-range (index)
  (or (pg-index-pages-per-range index) +brin-default-pages-per-range+))

(defstruct brin-summary
  "A missing summary is NIL. A building summary receives concurrent
insertions but cannot exclude any heap block. In a finished summary,
NIL extrema distinguish an all-NULL range from a range with values.
HAS-NULLS-P distinguishes an all-NULL range from an empty one."
  (building-p nil :type boolean)
  (has-nulls-p nil :type boolean)
  (minimum nil :type (or null (signed-byte 64)))
  (maximum nil :type (or null (signed-byte 64))))

(declaim (inline brin-add-value))

(defun brin-add-value (summary value)
  "Widen SUMMARY in place and return true only if it changed.
The supported integer, date and timestamp classes all have native
signed order, including the reserved infinities."
  (let ((min (brin-summary-minimum summary)))
    (cond ((eq value +null+)
           (unless (brin-summary-has-nulls-p summary)
             (setf (brin-summary-has-nulls-p summary) t)))
          ((not min)
           (setf (brin-summary-minimum summary) value
                 (brin-summary-maximum summary) value)
           t)
          ((< value min) (setf (brin-summary-minimum summary) value) t)
          ((> value (brin-summary-maximum summary))
           (setf (brin-summary-maximum summary) value) t))))

(defun brin-merge-summary (target source)
  "Merge the extrema and NULL flag collected by a concurrent writer.
The caller owns TARGET and controls its publication state."
  (when (brin-summary-has-nulls-p source) (brin-add-value target +null+))
  (when (brin-summary-minimum source)
    (brin-add-value target (brin-summary-minimum source))
    (brin-add-value target (brin-summary-maximum source)))
  target)

(defun brin-consistent-p (summary keys)
  "Return true if the range might satisfy the conjunction of KEYS.
Each pair contains a B-tree strategy and a signed datum, or a NULL test
and no datum. As in brin_minmax_consistent, check equality against both
bounds. A missing or incomplete summary always requires a heap scan."
  (or (null summary) (brin-summary-building-p summary)
      (let ((low (brin-summary-minimum summary))
            (high (brin-summary-maximum summary)))
        (loop for (strategy . value) in keys
              always (case strategy
                       (:is-null (brin-summary-has-nulls-p summary))
                       (:not-null low)
                       (otherwise
                        (and low
                             (ecase strategy
                               (1 (< low value))
                               (2 (<= low value))
                               (3 (<= low value high))
                               (4 (>= high value))
                               (5 (> high value))))))))))
