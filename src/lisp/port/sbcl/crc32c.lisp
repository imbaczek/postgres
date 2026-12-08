;;;; Native x86-64 Castagnoli CRC32C support.
;;;; The scalar instruction sequence follows src/port/pg_crc32c_sse42.c.
(in-package #:pg)

(eval-when (:compile-toplevel)
  (require :sb-simd))

(eval-when (:load-toplevel :execute)
  ;; A checked FASL replay supplies the SIMD package and type identities.
  (unless (member :pg-precompiled-simd-runtime *features*)
    (require :sb-simd)))

(defvar *native-crc32c-sse42-available-p* nil
  "Cached SSE4.2 support for serial CRC32C instructions.")

(defvar *native-crc32c-pclmul-available-p* nil
  "Cached support for the CRC32C folding kernel: SSE4.2 and PCLMUL.")

(defvar *native-crc32c-vpclmul-available-p* nil
  "Cached VPCLMULQDQ support with usable 256-bit vector registers.")

(defparameter *native-crc32c-constants*
  (make-array 8 :element-type '(unsigned-byte 64)
                :initial-contents '(#xf20c0dfe #x493c7d27 0 0
                                    #x740eef02 #x9e4addf8 #x3da6d0cb #xba4fc28e))
  "Castagnoli residues for folding 16, 64 and 32 bytes.
The two unused slots retain the constant layout used by the IEEE helpers.
The residues agree with PostgreSQL's vector CRC32C implementation.")

(defun refresh-native-crc32c-support ()
  "Refresh optional instruction support on load and saved-image startup.
The folding kernel needs SSE4.2 for its final reduction as well as PCLMUL.
Clear the caches first so an unsuccessful probe cannot retain old host state."
  (setf *native-crc32c-sse42-available-p* nil
        *native-crc32c-pclmul-available-p* nil
        *native-crc32c-vpclmul-available-p* nil)
  (handler-case
      (let* ((ecx (nth-value 2 (sb-vm::%cpu-identification 1 0)))
             (sse42 (logbitp 20 ecx)))
        (setf *native-crc32c-sse42-available-p* sse42
              *native-crc32c-pclmul-available-p* (and sse42 (logbitp 1 ecx)))
        (when (and *native-crc32c-pclmul-available-p*
                   (>= (sb-vm::%cpu-identification 0 0) 7)
                   (logbitp 10 (nth-value 2 (sb-vm::%cpu-identification 7 0))))
          ;; The runtime flag also verifies that the OS saves XMM/YMM state.
          (let ((address (sb-sys:find-foreign-symbol-address "avx2_supported")))
            (setf *native-crc32c-vpclmul-available-p*
                  (and address (plusp (sb-sys:sap-ref-32 (sb-sys:int-sap address) 0)))))))
    (error () nil))
  (values *native-crc32c-sse42-available-p* *native-crc32c-pclmul-available-p*))

(eval-when (:load-toplevel :execute)
  (refresh-native-crc32c-support)
  (pushnew 'refresh-native-crc32c-support sb-ext:*init-hooks*))

(defmacro %native-crc32c-serial-raw (bytes start end seed)
  "Update an uncomplemented CRC32C state using SSE4.2.
The caller supplies a simple octet vector, valid nonnegative fixnum bounds,
a 32-bit raw seed and an SSE4.2 CPU. Loads are unchecked. The descriptor
remains live throughout the VOP, and the result cannot alias its inputs."
  `(sb-c::inline-vop
       (((array sb-vm::descriptor-reg) ,bytes)
        ((start sb-vm::unsigned-reg sb-vm::unsigned-num) ,start)
        ((end sb-vm::unsigned-reg sb-vm::unsigned-num) ,end)
        ((seed sb-vm::unsigned-reg sb-vm::unsigned-num) ,seed)
        ((cursor sb-vm::unsigned-reg))
        ((limit sb-vm::signed-reg)))
       ((result sb-vm::unsigned-reg sb-vm::unsigned-num :from :load))
     (sb-vm::move cursor start)
     (sb-vm::move result seed)
     (sb-assem:inst sb-x86-64-asm::lea limit (sb-x86-64-asm::ea -7 end))
     (let ((words (sb-assem:gen-label))
           (word-test (sb-assem:gen-label))
           (bytes (sb-assem:gen-label))
           (byte-test (sb-assem:gen-label))
           (skip-dword (sb-assem:gen-label)))
       (sb-assem:inst sb-x86-64-asm::jmp word-test)
       (sb-assem:emit-label words)
       (sb-assem:inst sb-x86-64-asm::crc32 :qword result
                      (sb-x86-64-asm::ea 1 array cursor))
       (sb-assem:inst sb-x86-64-asm::add cursor 8)
       (sb-assem:emit-label word-test)
       ;; Signed limits preserve the empty and short-slice cases.
       (sb-assem:inst sb-x86-64-asm::cmp cursor limit)
       (sb-assem:inst sb-x86-64-asm::jmp :l words)
       (sb-assem:inst sb-x86-64-asm::lea limit (sb-x86-64-asm::ea -3 end))
       (sb-assem:inst sb-x86-64-asm::cmp cursor limit)
       (sb-assem:inst sb-x86-64-asm::jmp :ge skip-dword)
       (sb-assem:inst sb-x86-64-asm::crc32 :dword
                      (sb-x86-64-asm::get-gpr :dword (sb-c:tn-offset result))
                      (sb-x86-64-asm::ea 1 array cursor))
       (sb-assem:inst sb-x86-64-asm::add cursor 4)
       (sb-assem:emit-label skip-dword)
       (sb-assem:inst sb-x86-64-asm::jmp byte-test)
       (sb-assem:emit-label bytes)
       (sb-assem:inst sb-x86-64-asm::crc32 :byte result
                      (sb-x86-64-asm::ea 1 array cursor))
       (sb-assem:inst sb-x86-64-asm::inc cursor)
       (sb-assem:emit-label byte-test)
       (sb-assem:inst sb-x86-64-asm::cmp cursor end)
       (sb-assem:inst sb-x86-64-asm::jmp :b bytes))))

(sb-c:defknown %native-crc32c-word ((unsigned-byte 32) (unsigned-byte 64))
    (unsigned-byte 32) (sb-c:movable sb-c:flushable)
  :overwrite-fndb-silently t)

(sb-c:define-vop (%native-crc32c-word)
  (:translate %native-crc32c-word)
  (:args (crc :scs (sb-vm::unsigned-reg) :target result)
         (word :scs (sb-vm::unsigned-reg)))
  (:arg-types sb-vm::unsigned-num sb-vm::unsigned-num)
  (:temporary (:sc sb-vm::unsigned-reg) scratch)
  (:results (result :scs (sb-vm::unsigned-reg)))
  (:result-types sb-vm::unsigned-num)
  (:generator 2
              (cond ((sb-c:location= crc result)
                     (sb-assem:inst sb-x86-64-asm::crc32 :qword result word))
                    ((not (sb-c:location= word result))
                     (sb-vm::move result crc)
                     (sb-assem:inst sb-x86-64-asm::crc32 :qword result word))
                    (t
                     ;; Preserve WORD before moving CRC into an aliased result register.
                     (sb-vm::move scratch word)
                     (sb-vm::move result crc)
                     (sb-assem:inst sb-x86-64-asm::crc32 :qword result scratch)))))

(defun %native-crc32c-word (crc word)
  "Update a raw CRC32C state with one 64-bit word.
The caller establishes SSE4.2 support. Compiled calls use the intrinsic."
  (declare (ignore crc word))
  (error "The CRC32C word intrinsic must be compiled."))

(sb-c:defknown %native-crc32c-clmul-256
    (sb-simd-avx2:u64.4 sb-simd-avx2:u64.4 (unsigned-byte 8))
    sb-simd-avx2:u64.4 (sb-c:movable sb-c:flushable)
  :overwrite-fndb-silently t)
(sb-c:define-vop (%native-crc32c-clmul-256)
  (:translate %native-crc32c-clmul-256)
  (:args (left :scs (sb-vm::int-avx2-reg)) (right :scs (sb-vm::int-avx2-reg)))
  (:info selector)
  (:arg-types sb-vm::simd-pack-256-ub64 sb-vm::simd-pack-256-ub64 (:constant (unsigned-byte 8)))
  (:results (result :scs (sb-vm::int-avx2-reg)))
  (:result-types sb-vm::simd-pack-256-ub64)
  (:generator 4
              (sb-assem:inst sb-x86-64-asm::vpclmulqdq result left right selector)))
(defun %native-crc32c-clmul-256 (left right selector)
  (declare (ignore left right selector))
  (error "The CRC32C intrinsic must be compiled."))
(sb-c:defknown %native-crc32c-split-256 (sb-simd-avx2:u64.4)
    (values sb-simd-sse2:u64.2 sb-simd-sse2:u64.2)
    ()
  :overwrite-fndb-silently t)
(sb-c:define-vop (%native-crc32c-split-256)
  (:translate %native-crc32c-split-256)
  (:args (state :scs (sb-vm::int-avx2-reg)))
  (:arg-types sb-vm::simd-pack-256-ub64)
  (:temporary (:sc sb-vm::int-sse-reg) scratch)
  (:results (low :scs (sb-vm::int-sse-reg)) (high :scs (sb-vm::int-sse-reg)))
  (:result-types sb-vm::simd-pack-ub64 sb-vm::simd-pack-ub64)
  ;; This ends the only YMM live range in the kernel. Extract both lanes
  ;; with VEX instructions before entering the legacy SSE tail.
  (:generator 4
              (sb-assem:inst sb-x86-64-asm::vextracti128 scratch state 1)
              (sb-assem:inst sb-x86-64-asm::vextracti128 low state 0)
              (sb-assem:inst sb-x86-64-asm::vzeroupper)
              (sb-vm::move high scratch)))
(defun %native-crc32c-split-256 (state)
  (declare (ignore state))
  (error "The CRC32C intrinsic must be compiled."))
(defparameter *native-crc32c-vpclmul-constants*
  (let ((a (aref *native-crc32c-constants* 4))
        (b (aref *native-crc32c-constants* 5))
        (c (aref *native-crc32c-constants* 6))
        (d (aref *native-crc32c-constants* 7)))
    (make-array 8 :element-type '(unsigned-byte 64) :initial-contents (list a b a b c d c d)))
  "Replicate the 64-byte and 32-byte CRC32C factors in both 128-bit lanes.")

(sb-c:defknown %native-crc32c-seed-256 ((unsigned-byte 32)) sb-simd-avx2:u64.4
    (sb-c:movable sb-c:flushable) :overwrite-fndb-silently t)
(sb-c:define-vop (%native-crc32c-seed-256)
  (:translate %native-crc32c-seed-256)
  (:args (seed :scs (sb-vm::unsigned-reg)))
  (:arg-types sb-vm::unsigned-num)
  (:results (result :scs (sb-vm::int-avx2-reg)))
  (:result-types sb-vm::simd-pack-256-ub64)
  (:generator 2
              (sb-assem:inst sb-x86-64-asm::vmovd
                             (sb-c:make-random-tn (sb-c:sc-or-lose 'sb-vm::int-sse-reg) (sb-c:tn-offset result))
                             seed)))
(defun %native-crc32c-seed-256 (seed)
  "Place SEED in the low lane with VEX VMOVD, which clears the upper lanes.
The generic SIMD constructor can emit a legacy MOVQ and leave them live."
  (declare (ignore seed))
  (error "The CRC32C intrinsic must be compiled."))
(defmacro %native-crc32c-fold-256 (state next multipliers)
  "Fold each 128-bit lane, evaluating each pack expression once."
  (let ((current (gensym)) (following (gensym)) (factors (gensym)))
    `(let ((,current ,state) (,following ,next) (,factors ,multipliers))
       (declare (type sb-simd-avx2:u64.4 ,current ,following ,factors))
       (sb-simd-avx2:u64.4-xor
        (%native-crc32c-clmul-256 ,current ,factors #x00)
        (%native-crc32c-clmul-256 ,current ,factors #x11)
        ,following))))
(defmacro %native-crc32c-load-256 (bytes index &optional (offset 0))
  "Load 32 bytes from a checked slice without boxing a SIMD pack."
  `(sb-simd-avx2:u64.4! (sb-simd-avx::%u8.32-load ,bytes ,index ,offset)))
(defmacro %wal-crc32c-finish-pclmul (bytes start end state multipliers)
  "Fold remaining complete vectors and finish the CRC without boxing SIMD state.
Expanding in the kernel keeps the calls compiled as instructions. Older SBCL
can infer that the error-only intrinsic stubs in this file never return."
  (let ((data (gensym "BYTES"))
        (position (gensym "START"))
        (limit (gensym "END"))
        (fold (gensym "STATE"))
        (factors (gensym "MULTIPLIERS")))
    `(let ((,data ,bytes)
           (,position ,start)
           (,limit ,end)
           (,fold ,state)
           (,factors ,multipliers))
       (declare (type (simple-array (unsigned-byte 8) (*)) ,data)
                (type fixnum ,position ,limit)
                (type sb-simd-sse2:u64.2 ,fold ,factors))
       (loop for index of-type sb-int:index from ,position below (- ,limit 15) by 16
             do (setf ,fold (%native-ieee-crc32-fold
                             ,fold (%native-ieee-crc32-load ,data index) ,factors))
             finally (setf ,position index))
       ;; Hardware CRC32 supplies the x^32 factor when it reduces the last vector.
       (multiple-value-bind (low high) (sb-simd-sse2:u64.2-values ,fold)
         (let ((crc (%native-crc32c-word (%native-crc32c-word 0 low) high)))
           (declare (type (unsigned-byte 32) crc))
           (logxor (the (unsigned-byte 32) (%native-crc32c-serial-raw ,data ,position ,limit crc))
                   #xffffffff))))))
