;;;; Short delimited capture records on x86-64 with AVX2 and BMI2.
(in-package #:pg-are)

(defun are-vector-scan-short-fields (text start end code count required single classes accept
                                     &optional (starts nil into-p) ends)
  "Scan an anchored record whose fields exclude their common separator.
The caller supplies a valid 32..63-byte slice and a validated field plan.
Each mask uses one bit per byte, including one extra bit for the end of
the slice. A supplied pair of capture vectors has room for COUNT entries.
A successful match writes absolute offsets. A miss leaves supplied vectors
untouched. Supply both vectors or neither."
  (declare (type simple-base-string text)
           (type (integer 6 32) count)
           (type fixnum start end)
           (type (unsigned-byte 32) required single classes)
           (type (unsigned-byte 8) code)
           (type (simple-array (unsigned-byte 32) (256)) accept)
           (type (or null simple-vector) starts ends)
           (optimize (speed 3) (safety 0)))
  (let* ((size (the (integer 32 63) (- end start)))
         (table *are-byte-broadcast-table*)
         ;; Both 32-byte loads stay in the slice.  Shifting the second mask
         ;; to its slice offset merges the overlapping bytes without duplicates.
         (mask (sb-sys:with-pinned-objects (text table)
                 (let ((data (sb-sys:vector-sap text))
                       (sep (are-s8-vec (sb-sys:vector-sap table) code)))
                   (flet ((mask-at (base)
                            (sb-simd-avx2:u8.32-movemask
                             (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref data base) sep))))
                     (declare (inline mask-at))
                     (prog1 (logior (mask-at start)
                                    (ash (mask-at (the fixnum (- end 32))) (- size 32)))
                       (sb-simd-avx:vzeroupper)))))))
    (when (are-bmi2-validate-short-fields text start size count required single classes accept mask)
      (write-short-field-captures start end count mask starts ends into-p))))

(defun are-install-short-field-scanner ()
  ;; Recheck CPUID after a saved image starts on another machine.
  (setf *are-vector-scan-short-fields*
        (when (and (are-avx2-supported-p) (are-bmi2-field-ops-p))
          #'are-vector-scan-short-fields)))

(are-install-short-field-scanner)
(pushnew 'are-install-short-field-scanner sb-ext:*init-hooks*)
