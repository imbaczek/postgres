;;;; Scalar BMI2 validation for the short-record separator masks.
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

#-pg-are-coverage
(declaim (inline are-bmi2-validate-short-fields))
#+pg-are-coverage
(declaim (notinline are-bmi2-validate-short-fields))

(defun are-bmi2-validate-short-fields (text start size count required single classes accept mask)
  "Check widths and classes in an already collected separator mask."
  (declare (type simple-base-string text)
           (type fixnum start)
           (type (integer 32 63) size)
           (type (integer 6 32) count)
           (type (unsigned-byte 32) required single classes)
           (type (unsigned-byte 64) mask)
           (type (simple-array (unsigned-byte 32) (256)) accept)
           (optimize (speed 3) (safety 0)))
  ;; STOPS includes the endpoint of the last field. PEXT selects,
  ;; in field order, the bits at those endpoints. An endpoint
  ;; immediately after another separator (or at zero) is empty.
  (let* ((stops (logior mask (ash 1 size)))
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
                       do (return-from are-bmi2-validate-short-fields nil))
               (setf fields (logand fields (1- fields))))
      t)))

(defun are-bmi2-field-ops-p ()
  (and (>= (sb-vm::%cpu-identification 0 0) 7)
       (logbitp 23 (nth-value 2 (sb-vm::%cpu-identification 1 0)))
       (logbitp 8 (nth-value 1 (sb-vm::%cpu-identification 7 0)))))

#+sb-unicode
(defun are-bmi2-scan-swar-fields (text start end code count required single classes accept
                                  &optional (starts nil into-p) ends)
  "Collect the separator mask with SWAR, then validate it with BMI2."
  (declare (type simple-base-string text)
           (type fixnum start end)
           (type (integer 6 32) count)
           (type (unsigned-byte 8) code)
           (type (unsigned-byte 32) required single classes)
           (type (simple-array (unsigned-byte 32) (256)) accept)
           (type (or null simple-vector) starts ends)
           (optimize (speed 3) (safety 0)))
  (let ((mask (are-swar-short-field-mask text start end code))
        (size (the (integer 32 63) (- end start))))
    (when (are-bmi2-validate-short-fields text start size count required single classes accept mask)
      (write-short-field-captures start end count mask starts ends into-p))))
