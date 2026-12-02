(in-package #:pg-are)

(defun are-vector-probe (text start end low high outside-p)
  "Return the first matching string offset, or NIL and the first unscanned offset.
Select codes in [LOW, HIGH], or codes outside it when OUTSIDE-P is true."
  (declare (ignorable start end low high outside-p)
           (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 32) low high))
  ;; The caller checks the subject bounds and the signed lane limits.
  ;; The loop issues a load only when every lane is within those bounds.
  (macrolet ((scan (lanes load broadcast greater-than or-mask movemask)
               (let ((full-mask (1- (ash 1 lanes))))
                 `(let ((lower (,broadcast low))
                        (upper (,broadcast high)))
                    (declare (optimize (speed 3) (safety 0)))
                    (loop for index of-type fixnum from start by ,lanes
                          while (<= index (- end ,lanes))
                          for block = ,load
                          for outside = (,movemask (,or-mask (,greater-than lower block)
                                                             (,greater-than block upper)))
                          for mask of-type (unsigned-byte 32) =
                                                              (if outside-p outside (logxor ,full-mask outside))
                          when (plusp mask)
                            return (values (+ index (1- (integer-length (logand mask (- mask)))))
                                           index)
                          finally (return (values nil index)))))))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (etypecase text
          (simple-base-string
           (scan 32 (sb-simd-avx2:s8.32-sap-ref data index)
                 sb-simd-avx2:s8.32-broadcast sb-simd-avx2:s8.32>
                 sb-simd-avx2:u8.32-or sb-simd-avx2:u8.32-movemask))
          ((simple-array character (*))
           (scan 8 (sb-simd-avx2:s32.8-sap-ref data index)
                 sb-simd-avx2:s32.8-broadcast sb-simd-avx2:s32.8>
                 sb-simd-avx2:u32.8-or sb-simd-avx2:u32.8-movemask)))))))

(defun are-install-vector-probe ()
  ;; SBCL's runtime flag includes OS support for saving XMM/YMM state.
  (let ((address (sb-sys:find-foreign-symbol-address "avx2_supported")))
    (setf *are-vector-probe*
          (when (and address (plusp (sb-sys:sap-ref-32 (sb-sys:int-sap address) 0)))
            #'are-vector-probe))))

(are-install-vector-probe)
;; Recheck the runtime flag if an image is started on another CPU.
(pushnew 'are-install-vector-probe sb-ext:*init-hooks*)
