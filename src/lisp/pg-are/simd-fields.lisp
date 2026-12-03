;;;; Short delimited capture records on x86-64 with AVX2 and BMI2.
(in-package #:pg-are)

(defmacro field-mask-instruction (instruction bits mask)
  `(sb-c::inline-vop (((b sb-vm::unsigned-reg sb-vm::unsigned-num) ,bits)
                      ((m sb-vm::unsigned-reg sb-vm::unsigned-num) ,mask))
       ((r sb-vm::unsigned-reg sb-vm::unsigned-num))
     (sb-assem:inst ,instruction r b m)))

(defmacro field-popcount (word)
  `(the (integer 0 64)
        (sb-c::inline-vop (((x sb-vm::unsigned-reg sb-vm::unsigned-num) ,word))
            ((n sb-vm::unsigned-reg sb-vm::unsigned-num))
          (sb-assem:inst sb-x86-64-asm::popcnt n x))))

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
                       (sb-simd-avx:vzeroupper))))))
         ;; STOPS includes the endpoint of the last field. PEXT selects,
         ;; in field order, the bits at those endpoints. An endpoint
         ;; immediately after another separator (or at zero) is empty.
         (stops (logior mask (ash 1 size)))
         (after-one (logior 1 (ldb (byte 64 0) (ash mask 1))))
         (after-two (logior 2 (ldb (byte 64 0) (ash mask 2))))
         (empty (field-mask-instruction sb-x86-64-asm::pext after-one stops)))
    ;; For a nonempty singleton the separator two bytes back (or the
    ;; virtual separator before byte zero) must be present.
    (when (and (= (field-popcount stops) count)
               (not (logtest empty required))
               (zerop (logandc2 single (field-mask-instruction sb-x86-64-asm::pext after-two stops))))
      ;; PDEP maps a selected field bit back to the byte position of its
      ;; endpoint. Only nonempty fields with a positive class need a scan.
      (loop with fields of-type (unsigned-byte 32) = (logandc2 classes empty)
            while (plusp fields)
            for bit of-type (unsigned-byte 32) = (logand fields (- fields))
            for from of-type fixnum =
                                    (if (= bit 1) start
                                        (let ((previous (field-mask-instruction sb-x86-64-asm::pdep (ash bit -1) mask)))
                                          (the fixnum (+ start 1 (are-mask-ctz64 previous)))))
            for endpoint = (field-mask-instruction sb-x86-64-asm::pdep bit stops)
            for to of-type fixnum = (the fixnum (+ start (are-mask-ctz64 endpoint)))
            do (loop for p of-type fixnum from from below to
                     unless (logtest bit (aref accept (char-code (char text p))))
                       do (return-from are-vector-scan-short-fields nil))
               (setf fields (logand fields (1- fields))))
      (let ((starts (or starts (make-array count))) (ends (or ends (make-array count)))
                                                    (slot 0) (last (1- count)))
        (declare (type fixnum slot last))
        (setf (svref starts 0) start (svref ends last) end)
        (macrolet ((field (delta)
                     `(let ((p (the fixnum (+ start (are-mask-ctz64 mask)))))
                        (setf (svref ends (+ slot ,delta)) p
                              (svref starts (+ slot ,delta 1)) (the fixnum (1+ p))
                              mask (logand mask (1- mask))))))
          (loop while (<= (+ slot 4) last)
                do (field 0) (field 1) (field 2) (field 3) (incf slot 4))
          (loop while (< slot last) do (field 0) (incf slot)))
        (if into-p
            (values start end count)
            (values start end starts ends))))))

(defun are-install-short-field-scanner ()
  ;; Recheck CPUID after a saved image starts on another machine.
  (setf *are-vector-scan-short-fields*
        (when (and (are-avx2-supported-p)
                   (>= (sb-vm::%cpu-identification 0 0) 7)
                   (logbitp 23 (nth-value 2 (sb-vm::%cpu-identification 1 0)))
                   (logbitp 8 (nth-value 1 (sb-vm::%cpu-identification 7 0))))
          #'are-vector-scan-short-fields)))

(are-install-short-field-scanner)
(pushnew 'are-install-short-field-scanner sb-ext:*init-hooks*)
