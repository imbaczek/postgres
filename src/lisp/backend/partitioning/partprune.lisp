;;;; partprune.lisp -- Proofs that a RANGE leaf cannot satisfy a filter.

(in-package #:pg)

(defun range-comparison-mask (ranges operator value)
  "Return one bit per range in descriptor order. High bits beyond the
last range are ignored, so -1 means every partition, even an empty tree.
For strict greater-than, keep the interval containing VALUE. Avoid
successor arithmetic at either extreme of the key domain."
  (let* ((cut (range-lower-bounds-through ranges value))
         (idx (1- cut))
         (left (when (plusp cut) (svref ranges idx)))
         (inside (and left (partition-datum< value (partition-bound-upper left)))))
    (cond ((string= operator "=") (if inside (ash 1 idx) 0))
          ((string= operator "<") (1- (ash 1 (if (and left (eql value (partition-bound-lower left)))
                                                 idx cut))))
          ((string= operator "<=") (1- (ash 1 cut)))
          ((or (string= operator ">") (string= operator ">=")) (ash -1 (if inside idx cut)))
          (t -1))))

(defun partition-qual-mask (descriptor offset qual)
  "Intersect AND terms and union OR arms. An unproved arm admits all
leaves. Use resolved comparison inputs only. Reading a bound parameter
cannot execute an expression that the ordinary filter might skip."
  (let ((key (+ offset (partition-descriptor-attnum descriptor)))
        (type (partition-descriptor-type descriptor)))
    (labels ((comparison (form)
               (declare (special *query-parameter-values*))
               (multiple-value-bind (attnum operator value value-type probe)
                   (index-comparison-constant form)
                 (unless (eql key attnum) (return-from comparison -1))
                 (when probe
                   (unless (bound-scan-parameter-p probe)
                     (return-from comparison -1))
                   (setf value (query-parameter-slot (second probe) *query-parameter-values*)))
                 (cond ((eq value +null+) 0)
                       ((index-key-value-fits-p value value-type type)
                        (range-comparison-mask (partition-descriptor-ranges descriptor) operator value))
                       (t -1))))
             (walk (form)
               (case (first form)
                 (:and (logand (walk (second form)) (walk (third form))))
                 (:or (logior (walk (second form)) (walk (third form))))
                 (:is-null (if (and (not (third form)) (eq (first (second form)) :col)
                                    (eql (second (second form)) key))
                               0 -1))
                 (:binop (comparison form))
                 (otherwise -1))))
      (walk qual))))
