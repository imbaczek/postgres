;;;; partbounds.lisp -- Canonical bounds for one-column RANGE partitioning.

(in-package #:pg)

(declaim (inline partition-datum<))

(defun partition-datum< (left right)
  "Order canonical keys, keeping timestamp infinities inside the domain.
Do not increment an inclusive endpoint. Either bigint extreme can be data."
  (cond ((and (typep left 'fixnum) (typep right 'fixnum)) (< left right))
        ((or (eq left :maxvalue) (eq right :minvalue)) nil)
        ((or (eq left :minvalue) (eq right :maxvalue)) t)
        (t (< (the (signed-byte 64) left) (the (signed-byte 64) right)))))

(defun partition-contains-p (bound key)
  "Test the same constraint for direct leaf access, routing and ATTACH."
  (and (not (eq key +null+))
       (not (partition-datum< key (partition-bound-lower bound)))
       (partition-datum< key (partition-bound-upper bound))))

(defun validate-range-bound (bound)
  (let ((lower (partition-bound-lower bound))
        (upper (partition-bound-upper bound)))
    (unless (and (or (eq lower :minvalue) (typep lower '(signed-byte 64)))
                 (or (eq upper :maxvalue) (typep upper '(signed-byte 64)))
                 (partition-datum< lower upper))
      (ereport "42P17" "empty or invalid range bound for partition ~s" (partition-bound-name bound)))))

(defun build-range-descriptor (parent-oid attnum type generation bounds)
  "Sort a private copy and check every adjacency before publishing a version.
The storage representation of all supported keys is signed microseconds
or a signed bigint. No collation or session state is needed after coercion."
  (unless (and (typep parent-oid '(integer 1 *)) (typep attnum '(integer 1 *))
               (typep generation '(integer 1 *)) (member type '(:int8 :timestamp :timestamptz)))
    (ereport "42P17" "invalid RANGE partition descriptor"))
  (let* ((ranges (map 'simple-vector #'identity bounds))
         (seen (make-hash-table :test #'equal :size (* 2 (length ranges)))))
    (loop for bound across ranges
          for oid = (partition-bound-oid bound)
          for name = (partition-bound-name bound)
          do (unless (and (eql parent-oid (partition-bound-parent-oid bound))
                          (eql attnum (partition-bound-attnum bound))
                          (typep oid '(integer 1 *)) (/= parent-oid oid) (stringp name)
                          (not (gethash oid seen)) (not (gethash name seen)))
               (ereport "42P17" "invalid RANGE partition identity"))
             (setf (gethash oid seen) t (gethash name seen) t)
             (validate-range-bound bound))
    (sort ranges #'partition-datum< :key #'partition-bound-lower)
    (loop for current across ranges
          and previous = nil then current
          when (and previous (partition-datum< (partition-bound-lower current)
                                               (partition-bound-upper previous)))
            do (ereport "42P17" "partition ~s would overlap partition ~s"
                        (partition-bound-name current) (partition-bound-name previous)))
    (%make-partition-descriptor :parent-oid parent-oid :attnum attnum :type type
                                :generation generation :ranges ranges)))

(declaim (inline range-lower-bounds-through))

(defun range-lower-bounds-through (ranges key)
  "Count the lower endpoints at or below KEY. Both routing and pruning
need this insertion point, including when KEY lands in a gap."
  (declare (type simple-vector ranges))
  (loop with low = 0
        with high = (length ranges)
        while (< low high)
        for middle = (ash (+ low high) -1)
        do (if (partition-datum< key (partition-bound-lower (svref ranges middle)))
               (setf high middle)
               (setf low (1+ middle)))
        finally (return low)))

(defun find-range-partition (descriptor key)
  "Find the last lower bound at or below KEY. A gap or SQL NULL has no leaf."
  (unless (eq key +null+)
    (let* ((ranges (partition-descriptor-ranges descriptor))
           (pos (range-lower-bounds-through ranges key)))
      (when (plusp pos)
        (let ((bound (svref ranges (1- pos))))
          (when (partition-datum< key (partition-bound-upper bound))
            bound))))))
