;;;; partition-routing.lisp -- Lookup cost independent of heap and WAL traffic.

(in-package #:pg)

(defun partition-routing-fixture (type origin size)
  "Permute 8192 probes, with one gap per four keys. Prepare boxed keys
before measuring so the allocation counter covers only the search."
  (let* ((bounds (loop for i below size
                       for lo = (+ origin (* 4 i))
                       collect (make-partition-bound :oid (+ i 10) :name (write-to-string i)
                                                     :parent-oid 1 :attnum 1 :lower lo :upper (+ lo 3))))
         (descriptor (build-range-descriptor 1 1 type 1 bounds))
         (keys (make-array 8192))
         (sum 0))
    (dotimes (i (length keys))
      (let* ((j (mod (+ 17 (* 7919 i)) (* 4 size)))
             (expected (unless (= 3 (mod j 4)) (+ 10 (floor j 4)))))
        (setf (svref keys i) (+ origin j))
        (let ((bound (find-range-partition descriptor (svref keys i))))
          (assert (eql expected (and bound (partition-bound-oid bound)))))
        (incf sum (or expected 0))))
    (values descriptor keys sum)))

(defun partition-routing-checksum (descriptor keys repetitions)
  (declare (type simple-vector keys) (type fixnum repetitions))
  (let ((result 0))
    (declare (type fixnum result))
    (dotimes (i repetitions result)
      (loop for key across keys
            for bound = (find-range-partition descriptor key)
            when bound do (incf result (the fixnum (partition-bound-oid bound)))))))

(defun measure-partition-routing (&optional (repetitions 128))
  "Use fresh descriptors for each pass. Check the entire probe vector
before warmup and the accumulated result after the timed calls."
  (loop for (type origin) in '((:int8 -8192) (:timestamp 767101234567890)
                               (:timestamptz -764023487654321) (:int8 -9223372036854775808))
        do (dolist (size '(8 128 2048))
             (multiple-value-bind (descriptor keys expected)
                 (partition-routing-fixture type origin size)
               (partition-routing-checksum descriptor keys 8)
               (let* ((before (sb-ext:get-bytes-consed))
                      (cpu (get-internal-run-time))
                      (sum (partition-routing-checksum descriptor keys repetitions))
                      (elapsed (- (get-internal-run-time) cpu))
                      (allocated (- (sb-ext:get-bytes-consed) before)))
                 (assert (= sum (* repetitions expected)))
                 (format t "~&ROUTE ~a ~d ~d ~d ~d ~d ~d~%"
                         type origin size (* (length keys) repetitions)
                         (round (* elapsed 1000000000) internal-time-units-per-second) allocated sum))))))
