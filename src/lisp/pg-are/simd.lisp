;;;; AVX2 vector probes for pg-are (SBCL x86-64 with sb-simd-avx2).
;;;;
;;;; Design invariants shared by every kernel in this file:
;;;; 1. All vector operations use 256-bit YMM registers (32 bytes for
;;;;    SIMPLE-BASE-STRING, 8 code points for (SIMPLE-ARRAY CHARACTER (*))).
;;;;    Avoid 128-bit XMM constants/ops inside YMM loops: SBCL emits legacy
;;;;    non-VEX SSE instructions for 128-bit loads, causing AVX-SSE stalls.
;;;; 2. Callers validate START, END, and any lookahead delta (e.g. +1 or +DA)
;;;;    so every vector load stays strictly inside the pinned string buffer.
;;;; 3. Each probe returns (VALUES HIT-INDEX VECTOR-START) on a hit, or
;;;;    (VALUES NIL NEXT-INDEX) so the caller's scalar tail scans [NEXT-INDEX, END).
;;;; 4. High-bandwidth kernels unroll 2x or 4x per iteration to hide compare
;;;;    latency and saturate single-core DRAM bandwidth (~17-20 GiB/s).

(in-package #:pg-are)

(declaim (inline are-u8->s8))

(defun are-u8->s8 (byte)
  "Reinterpret an unsigned byte [0, 255] as a signed 8-bit integer [-128, 127]."
  (declare (type (unsigned-byte 32) byte) (optimize (speed 3) (safety 0)))
  (if (>= byte 128) (- byte 256) byte))

;;; Pre-filled 256 x 32-byte broadcast table and 32-byte u32(4) constant table.
;;; Loading YMM broadcast vectors via VMOVDQU (s8.32-sap-ref / u8.32-sap-ref)
;;; completely avoids SBCL's legacy non-VEX MOVQ XMM broadcasts and out-of-line
;;; SB-SIMD:S8/S32 calls, eliminating AVX-SSE state transition stalls on Intel CPUs.
(declaim (type (simple-array (signed-byte 8) (8192)) *are-byte-broadcast-table*)
         (type (simple-array (unsigned-byte 32) (8)) *are-u32-4-table* *are-u32-lowbyte-table*))

(defvar *are-byte-broadcast-table*
  (let ((table (make-array 8192 :element-type '(signed-byte 8))))
    (dotimes (b 256 table)
      (fill table (if (>= b 128) (- b 256) b) :start (ash b 5) :end (ash (1+ b) 5)))))

(defvar *are-u32-4-table*
  (make-array 8 :element-type '(unsigned-byte 32) :initial-element 4))

(defvar *are-u32-lowbyte-table*
  (make-array 8 :element-type '(unsigned-byte 32) :initial-element #xff))

(defmacro are-s8-vec (table-sap byte)
  `(sb-simd-avx2:s8.32-sap-ref ,table-sap (ash (logand (the fixnum ,byte) 255) 5)))

(defmacro are-u8-vec (table-sap byte)
  `(sb-simd-avx2:u8.32-sap-ref ,table-sap (ash (logand (the fixnum ,byte) 255) 5)))

(declaim (inline are-fill-s32-slot))
(defun are-fill-s32-slot (buf slot value)
  "Store 8 copies of 32-bit VALUE into BUF at 32-byte slot SLOT (4 u64 words)."
  (declare (type (simple-array (unsigned-byte 64) (*)) buf)
           (type fixnum slot)
           (type (unsigned-byte 32) value)
           (optimize (speed 3) (safety 0)))
  (let ((pair (logior value (ash value 32)))
        (base (ash slot 2)))
    (declare (type (unsigned-byte 64) pair) (type fixnum base))
    (setf (aref buf base) pair
          (aref buf (+ base 1)) pair
          (aref buf (+ base 2)) pair
          (aref buf (+ base 3)) pair))
  (values))

(defun are-vector-probe (text start end low high outside-p &optional fold-ascii-p)
  "Return the first matching string offset, or NIL and the first unscanned offset.
Select codes in [LOW, HIGH], or codes outside it when OUTSIDE-P is true.
When FOLD-ASCII-P is true, [LOW, HIGH] is a lowercase ASCII letter range and
input lanes are OR'd with #x20 before range testing."
  (declare (ignorable start end low high outside-p fold-ascii-p)
           (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 32) low high))
  ;; The caller checks the subject bounds and the signed lane limits.
  ;; The loop issues a load only when every lane is within those bounds.
  (macrolet ((scan-loop (lanes sap-ref lower-init upper-init greater-than or-mask and-mask movemask
                         outside-lit transform-op transform-arg)
               (let ((full-mask (1- (ash 1 lanes)))
                     (stride (* 4 lanes)))
                 (flet ((load-at (offset)
                          (let ((raw `(,sap-ref data ,offset)))
                            (if transform-op `(,transform-op ,raw ,transform-arg) raw)))
                        (hit-mask (vec)
                          (if outside-lit
                              `(,movemask ,vec)
                              `(logxor ,full-mask (,movemask ,vec)))))
                   `(let ((lower ,lower-init)
                          (upper ,upper-init)
                          (index start)
                          (limit4 (- end ,stride))
                          (limit1 (- end ,lanes)))
                      (declare (type fixnum index limit4 limit1)
                               (optimize (speed 3) (safety 0)))
                      (loop while (<= index limit4)
                            for b0 = ,(load-at 'index)
                            for b1 = ,(load-at `(+ index ,lanes))
                            for b2 = ,(load-at `(+ index ,(* 2 lanes)))
                            for b3 = ,(load-at `(+ index ,(* 3 lanes)))
                            for o0 = (,or-mask (,greater-than lower b0) (,greater-than b0 upper))
                            for o1 = (,or-mask (,greater-than lower b1) (,greater-than b1 upper))
                            for o2 = (,or-mask (,greater-than lower b2) (,greater-than b2 upper))
                            for o3 = (,or-mask (,greater-than lower b3) (,greater-than b3 upper))
                            for combined of-type (unsigned-byte 32) =
                            ,(if outside-lit
                                 `(,movemask (,or-mask (,or-mask o0 o1) (,or-mask o2 o3)))
                                 `(,movemask (,and-mask (,and-mask o0 o1) (,and-mask o2 o3))))
                            when ,(if outside-lit '(plusp combined) `(/= combined ,full-mask))
                              do ,@(loop for k below 4
                                         for sym in '(o0 o1 o2 o3)
                                         for off = (if (zerop k) 'index `(+ index ,(* k lanes)))
                                         collect `(let ((m ,(hit-mask sym)))
                                                    (declare (type (unsigned-byte 32) m))
                                                    (when (plusp m)
                                                      (return-from are-vector-probe-body
                                                        (values (+ ,off (are-mask-ctz m)) ,off)))))
                            do (incf index ,stride))
                      (loop while (<= index limit1)
                            for block = ,(load-at 'index)
                            for outside of-type (unsigned-byte 32) =
                                                                   (,movemask (,or-mask (,greater-than lower block)
                                                                                        (,greater-than block upper)))
                            for mask of-type (unsigned-byte 32) =
                            ,(if outside-lit 'outside `(logxor ,full-mask outside))
                            when (plusp mask)
                              return (values (+ index (are-mask-ctz mask)) index)
                            do (incf index ,lanes)
                            finally (return (values nil index)))))))
             (scan (lanes sap-ref lower-init upper-init greater-than or-mask and-mask movemask
                    &optional transform-op transform-arg)
               `(if outside-p
                    (scan-loop ,lanes ,sap-ref ,lower-init ,upper-init ,greater-than ,or-mask ,and-mask ,movemask
                               t ,transform-op ,transform-arg)
                    (scan-loop ,lanes ,sap-ref ,lower-init ,upper-init ,greater-than ,or-mask ,and-mask ,movemask
                               nil ,transform-op ,transform-arg))))
    (multiple-value-prog1
        (block are-vector-probe-body
          (etypecase text
            (simple-base-string
             (let ((tbl *are-byte-broadcast-table*))
               (sb-sys:with-pinned-objects (text tbl)
                 (let ((data (sb-sys:vector-sap text))
                       (tsap (sb-sys:vector-sap tbl)))
                   (declare (ignorable data))
                   (cond
                     (fold-ascii-p
                      (let ((bit (are-s8-vec tsap 32)))
                        (scan 32 sb-simd-avx2:s8.32-sap-ref
                              (are-s8-vec tsap low) (are-s8-vec tsap high)
                              sb-simd-avx2:s8.32> sb-simd-avx2:u8.32-or sb-simd-avx2:u8.32-and
                              sb-simd-avx2:u8.32-movemask
                              sb-simd-avx2:s8.32-or bit)))
                     ((<= high 127)
                      (scan 32 sb-simd-avx2:s8.32-sap-ref
                            (are-s8-vec tsap low) (are-s8-vec tsap high)
                            sb-simd-avx2:s8.32> sb-simd-avx2:u8.32-or sb-simd-avx2:u8.32-and
                            sb-simd-avx2:u8.32-movemask))
                     (t
                      (let ((bias (are-s8-vec tsap 128)))
                        (scan 32 sb-simd-avx2:s8.32-sap-ref
                              (are-s8-vec tsap (logand (- low 128) 255))
                              (are-s8-vec tsap (logand (- high 128) 255))
                              sb-simd-avx2:s8.32> sb-simd-avx2:u8.32-or sb-simd-avx2:u8.32-and
                              sb-simd-avx2:u8.32-movemask
                              sb-simd-avx2:s8.32-xor bias))))))))
            ((simple-array character (*))
             (let ((buf (make-array 12 :element-type '(unsigned-byte 64))))
               (declare (dynamic-extent buf))
               (are-fill-s32-slot buf 0 low)
               (are-fill-s32-slot buf 1 high)
               (are-fill-s32-slot buf 2 32)
               (sb-sys:with-pinned-objects (text buf)
                 (let ((data (sb-sys:vector-sap text))
                       (bsap (sb-sys:vector-sap buf)))
                   (declare (ignorable data))
                   (if fold-ascii-p
                       (let ((bit (sb-simd-avx2:s32.8-sap-ref bsap 16)))
                         (scan 8 sb-simd-avx2:s32.8-sap-ref
                               (sb-simd-avx2:s32.8-sap-ref bsap 0)
                               (sb-simd-avx2:s32.8-sap-ref bsap 8)
                               sb-simd-avx2:s32.8> sb-simd-avx2:u32.8-or sb-simd-avx2:u32.8-and
                               sb-simd-avx2:u32.8-movemask
                               sb-simd-avx2:s32.8-or bit))
                       (scan 8 sb-simd-avx2:s32.8-sap-ref
                             (sb-simd-avx2:s32.8-sap-ref bsap 0)
                             (sb-simd-avx2:s32.8-sap-ref bsap 8)
                             sb-simd-avx2:s32.8> sb-simd-avx2:u32.8-or sb-simd-avx2:u32.8-and
                             sb-simd-avx2:u32.8-movemask))))))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-probe-literals (text start end c0 c1 c2 c3)
  "Return the first offset matching any of C0..C3, or NIL and the first unscanned offset.
The caller checks 0 <= START <= END <= (LENGTH TEXT), C0..C3 < 256 for
SIMPLE-BASE-STRING, and C0..C3 <= #x7fffffff for (SIMPLE-ARRAY CHARACTER (*))."
  (declare (ignorable start end c0 c1 c2 c3)
           (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 32) c0 c1 c2 c3))
  (macrolet ((scan-base-aligned (match-form)
               `(if (< (the fixnum (- end start)) 32)
                    (values nil start)
                    (let* ((ptr (sb-sys:sap+ data start))
                           (end-ptr (sb-sys:sap+ data end))
                           (limit1 (sb-sys:sap+ end-ptr -32)))
                      (declare (optimize (speed 3) (safety 0)))
                      (let* ((block (sb-simd-avx2:s8.32-sap-ref ptr 0))
                             (m (sb-simd-avx2:u8.32-movemask ,match-form)))
                        (declare (type (unsigned-byte 32) m))
                        (when (plusp m)
                          (return-from are-vector-probe-literals-body
                            (values (the fixnum (+ start (are-mask-ctz m))) start))))
                      (setf ptr (sb-sys:int-sap (logand (+ (sb-sys:sap-int ptr) 32) (lognot 31))))
                      (when (>= (the fixnum (- end start)) 128)
                        (let ((limit4 (sb-sys:sap+ end-ptr -128)))
                          (loop while (sb-sys:sap<= ptr limit4)
                                for m0 = (let ((block (sb-simd-avx2:s8.32-sap-ref ptr 0))) ,match-form)
                                for m1 = (let ((block (sb-simd-avx2:s8.32-sap-ref ptr 32))) ,match-form)
                                for m2 = (let ((block (sb-simd-avx2:s8.32-sap-ref ptr 64))) ,match-form)
                                for m3 = (let ((block (sb-simd-avx2:s8.32-sap-ref ptr 96))) ,match-form)
                                when (plusp (sb-simd-avx2:u8.32-movemask
                                             (sb-simd-avx2:u8.32-or (sb-simd-avx2:u8.32-or m0 m1)
                                                                    (sb-simd-avx2:u8.32-or m2 m3))))
                                  do (let ((base (the fixnum (sb-sys:sap- ptr data))))
                                       (let ((b0 (sb-simd-avx2:u8.32-movemask m0)))
                                         (declare (type (unsigned-byte 32) b0))
                                         (when (plusp b0)
                                           (return-from are-vector-probe-literals-body
                                             (values (the fixnum (+ base (are-mask-ctz b0))) base))))
                                       (let ((b1 (sb-simd-avx2:u8.32-movemask m1)))
                                         (declare (type (unsigned-byte 32) b1))
                                         (when (plusp b1)
                                           (return-from are-vector-probe-literals-body
                                             (values (the fixnum (+ base 32 (are-mask-ctz b1)))
                                                     (the fixnum (+ base 32))))))
                                       (let ((b2 (sb-simd-avx2:u8.32-movemask m2)))
                                         (declare (type (unsigned-byte 32) b2))
                                         (when (plusp b2)
                                           (return-from are-vector-probe-literals-body
                                             (values (the fixnum (+ base 64 (are-mask-ctz b2)))
                                                     (the fixnum (+ base 64))))))
                                       (let ((b3 (sb-simd-avx2:u8.32-movemask m3)))
                                         (declare (type (unsigned-byte 32) b3))
                                         (return-from are-vector-probe-literals-body
                                           (values (the fixnum (+ base 96 (are-mask-ctz b3)))
                                                   (the fixnum (+ base 96))))))
                                do (setf ptr (sb-sys:sap+ ptr 128)))))
                      (loop while (sb-sys:sap<= ptr limit1)
                            for block = (sb-simd-avx2:s8.32-sap-ref ptr 0)
                            for m of-type (unsigned-byte 32) = (sb-simd-avx2:u8.32-movemask ,match-form)
                            when (plusp m)
                              do (let ((base (the fixnum (sb-sys:sap- ptr data))))
                                   (return-from are-vector-probe-literals-body
                                     (values (the fixnum (+ base (are-mask-ctz m))) base)))
                            do (setf ptr (sb-sys:sap+ ptr 32)))
                      (let ((tail (the fixnum (sb-sys:sap- ptr data))))
                        (when (< tail end)
                          (let* ((block (sb-simd-avx2:s8.32-sap-ref limit1 0))
                                 (shift (the (integer -31 -1) (- (the fixnum (- end 32)) tail)))
                                 (m (ash (sb-simd-avx2:u8.32-movemask ,match-form) shift)))
                            (declare (type (unsigned-byte 32) m))
                            (when (plusp m)
                              (return-from are-vector-probe-literals-body
                                (values (the fixnum (+ tail (are-mask-ctz m))) tail)))))
                        (return-from are-vector-probe-literals-body (values nil end))))))
             (scan-wide (v0-expr v1-expr v2-expr v3-expr)
               `(let ((v0 ,v0-expr)
                      (v1 ,v1-expr)
                      (v2 ,v2-expr)
                      (v3 ,v3-expr))
                  (declare (optimize (speed 3) (safety 0)))
                  (loop for index of-type fixnum from start by 8
                        while (<= index (- end 8))
                        for block = (sb-simd-avx2:s32.8-sap-ref data index)
                        for mask of-type (unsigned-byte 32) =
                                                            (sb-simd-avx2:u32.8-movemask
                                                             (sb-simd-avx2:u32.8-or
                                                              (sb-simd-avx2:u32.8-or (sb-simd-avx2:s32.8= block v0)
                                                                                     (sb-simd-avx2:s32.8= block v1))
                                                              (sb-simd-avx2:u32.8-or (sb-simd-avx2:s32.8= block v2)
                                                                                     (sb-simd-avx2:s32.8= block v3))))
                        when (plusp mask)
                          return (values (+ index (are-mask-ctz mask)) index)
                        finally (return (values nil index))))))
    (multiple-value-prog1
        (block are-vector-probe-literals-body
          (etypecase text
            (simple-base-string
             (let ((tbl *are-byte-broadcast-table*))
               (sb-sys:with-pinned-objects (text tbl)
                 (let ((data (sb-sys:vector-sap text))
                       (tsap (sb-sys:vector-sap tbl))
                       (folded (logior c0 32)))
                   (cond
                     ;; Exact 2-byte set differing only in bit 5 (e.g. ASCII case-folded letter).
                     ((and (= (logior c1 32) folded)
                           (= (logior c2 32) folded)
                           (= (logior c3 32) folded)
                           (or (zerop (logand c0 32)) (zerop (logand c1 32))
                               (zerop (logand c2 32)) (zerop (logand c3 32)))
                           (or (plusp (logand c0 32)) (plusp (logand c1 32))
                               (plusp (logand c2 32)) (plusp (logand c3 32))))
                      (let ((v0 (are-s8-vec tsap folded))
                            (vbit (are-s8-vec tsap 32)))
                        (scan-base-aligned
                         (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-or block vbit) v0))))
                     ;; At most two distinct bytes: avoid redundant VPCMPEQB/VPOR.
                     ((or (and (= c1 c0) (= c3 c2))
                          (and (= c2 c0) (= c3 c1))
                          (and (= c3 c0) (= c2 c1))
                          (and (= c1 c0) (= c2 c0))
                          (and (= c1 c0) (= c3 c0))
                          (and (= c2 c0) (= c3 c0))
                          (and (= c2 c1) (= c3 c1)))
                      (let* ((other (cond ((/= c1 c0) c1)
                                          ((/= c2 c0) c2)
                                          (t c3)))
                             (v0 (are-s8-vec tsap c0))
                             (v1 (are-s8-vec tsap other)))
                        (if (= other c0)
                            (scan-base-aligned (sb-simd-avx2:s8.32= block v0))
                            (scan-base-aligned
                             (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= block v0)
                                                    (sb-simd-avx2:s8.32= block v1))))))
                     (t
                      (let ((v0 (are-s8-vec tsap c0))
                            (v1 (are-s8-vec tsap c1))
                            (v2 (are-s8-vec tsap c2))
                            (v3 (are-s8-vec tsap c3)))
                        (scan-base-aligned
                         (sb-simd-avx2:u8.32-or
                          (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= block v0)
                                                 (sb-simd-avx2:s8.32= block v1))
                          (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= block v2)
                                                 (sb-simd-avx2:s8.32= block v3)))))))))))
            ((simple-array character (*))
             (let ((buf (make-array 16 :element-type '(unsigned-byte 64))))
               (declare (dynamic-extent buf))
               (are-fill-s32-slot buf 0 c0)
               (are-fill-s32-slot buf 1 c1)
               (are-fill-s32-slot buf 2 c2)
               (are-fill-s32-slot buf 3 c3)
               (sb-sys:with-pinned-objects (text buf)
                 (let ((data (sb-sys:vector-sap text))
                       (bsap (sb-sys:vector-sap buf)))
                   (scan-wide
                    (sb-simd-avx2:s32.8-sap-ref bsap 0) (sb-simd-avx2:s32.8-sap-ref bsap 8)
                    (sb-simd-avx2:s32.8-sap-ref bsap 16) (sb-simd-avx2:s32.8-sap-ref bsap 24))))))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-probe-pair (text start end c0 c1 delta fold0 fold1)
  "Return the first offset in [START, END) where TEXT[i] matches C0 and TEXT[i+DELTA] matches C1,
or NIL and the first unscanned offset.
The caller checks 0 <= START <= END <= (LENGTH TEXT), with both i and i+DELTA in bounds for all
i in [START, END), C0/C1 < 256 for SIMPLE-BASE-STRING, C0/C1 <= #x7fffffff for
(SIMPLE-ARRAY CHARACTER (*)), and 97 <= C <= 122 whenever FOLD0/FOLD1 is true."
  (declare (ignorable start end c0 c1 delta fold0 fold1)
           (type simple-string text) (type fixnum start end delta)
           (type (unsigned-byte 32) c0 c1))
  (macrolet ((scan (lanes sap-ref v0-expr v1-expr m0-expr m1-expr eq-op and-op or-op mask-or movemask folded-p &optional guard-p)
               (flet ((prefix-at (offset)
                        `(,eq-op ,(if folded-p
                                      `(,or-op (,sap-ref data ,offset) m0)
                                      `(,sap-ref data ,offset))
                                 v0))
                      (match-at (offset prefix)
                        `(let* ((raw1 (,sap-ref data (the fixnum (+ ,offset delta))))
                                (b1 ,(if folded-p `(,or-op raw1 m1) 'raw1)))
                           (,and-op ,prefix (,eq-op b1 v1)))))
                 `(let ((v0 ,v0-expr)
                        (v1 ,v1-expr)
                        (index start)
                        ,@(when folded-p
                            `((m0 ,m0-expr)
                              (m1 ,m1-expr))))
                    (declare (type fixnum index) (optimize (speed 3) (safety 0)))
                    (loop while (<= index (- end ,(* 4 lanes)))
                          for pa = ,(prefix-at 'index)
                          for pb = ,(prefix-at `(the fixnum (+ index ,lanes)))
                          for pc = ,(prefix-at `(the fixnum (+ index ,(* 2 lanes))))
                          for pd = ,(prefix-at `(the fixnum (+ index ,(* 3 lanes))))
                          ,@(when guard-p
                              `(when (plusp (,movemask (,mask-or (,mask-or pa pb) (,mask-or pc pd))))))
                          do (let ((a ,(match-at 'index 'pa))
                                   (b ,(match-at `(the fixnum (+ index ,lanes)) 'pb))
                                   (c ,(match-at `(the fixnum (+ index ,(* 2 lanes))) 'pc))
                                   (d ,(match-at `(the fixnum (+ index ,(* 3 lanes))) 'pd)))
                               (when (plusp (,movemask (,mask-or (,mask-or a b) (,mask-or c d))))
                                 ,@(loop for vector in '(a b c d)
                                         for distance from 0 by lanes
                                         collect `(let ((mask (,movemask ,vector)))
                                                    (when (plusp mask)
                                                      (return-from are-vector-probe-pair-body
                                                        (values (+ index ,distance (are-mask-ctz mask))
                                                                (+ index ,distance))))))))
                          do (incf index ,(* 4 lanes)))
                    (loop while (<= index (- end ,lanes))
                          for mask of-type (unsigned-byte 32) =
                                                              (,movemask ,(match-at 'index (prefix-at 'index)))
                          when (plusp mask)
                            return (values (+ index (are-mask-ctz mask)) index)
                          do (incf index ,lanes)
                          finally (return (values nil index)))))))
    (multiple-value-prog1
        (block are-vector-probe-pair-body
          (etypecase text
            (simple-base-string
             (let ((tbl *are-byte-broadcast-table*))
               (sb-sys:with-pinned-objects (text tbl)
                 (let ((data (sb-sys:vector-sap text))
                       (tsap (sb-sys:vector-sap tbl)))
                   (declare (ignorable data))
                   (if (or fold0 fold1)
                       (scan 32 sb-simd-avx2:s8.32-sap-ref
                             (are-s8-vec tsap c0) (are-s8-vec tsap c1)
                             (are-s8-vec tsap (if fold0 32 0)) (are-s8-vec tsap (if fold1 32 0))
                             sb-simd-avx2:s8.32= sb-simd-avx2:u8.32-and sb-simd-avx2:s8.32-or sb-simd-avx2:u8.32-or
                             sb-simd-avx2:u8.32-movemask t t)
                       (scan 32 sb-simd-avx2:s8.32-sap-ref
                             (are-s8-vec tsap c0) (are-s8-vec tsap c1) nil nil
                             sb-simd-avx2:s8.32= sb-simd-avx2:u8.32-and sb-simd-avx2:s8.32-or sb-simd-avx2:u8.32-or
                             sb-simd-avx2:u8.32-movemask nil t))))))
            ((simple-array character (*))
             (let ((buf (make-array 16 :element-type '(unsigned-byte 64))))
               (declare (dynamic-extent buf))
               (are-fill-s32-slot buf 0 c0)
               (are-fill-s32-slot buf 1 c1)
               (when (or fold0 fold1)
                 (are-fill-s32-slot buf 2 (if fold0 32 0))
                 (are-fill-s32-slot buf 3 (if fold1 32 0)))
               (sb-sys:with-pinned-objects (text buf)
                 (let ((data (sb-sys:vector-sap text))
                       (bsap (sb-sys:vector-sap buf)))
                   (declare (ignorable data))
                   (cond
                     ((or fold0 fold1)
                      (scan 8 sb-simd-avx2:s32.8-sap-ref
                            (sb-simd-avx2:s32.8-sap-ref bsap 0) (sb-simd-avx2:s32.8-sap-ref bsap 8)
                            (sb-simd-avx2:s32.8-sap-ref bsap 16) (sb-simd-avx2:s32.8-sap-ref bsap 24)
                            sb-simd-avx2:s32.8= sb-simd-avx2:u32.8-and sb-simd-avx2:s32.8-or sb-simd-avx2:u32.8-or
                            sb-simd-avx2:u32.8-movemask t))
                     ((>= c0 128)
                      ;; Non-ASCII codepoints are sparse per-block; skip the second set of loads on miss.
                      (scan 8 sb-simd-avx2:s32.8-sap-ref
                            (sb-simd-avx2:s32.8-sap-ref bsap 0) (sb-simd-avx2:s32.8-sap-ref bsap 8)
                            nil nil
                            sb-simd-avx2:s32.8= sb-simd-avx2:u32.8-and sb-simd-avx2:s32.8-or sb-simd-avx2:u32.8-or
                            sb-simd-avx2:u32.8-movemask nil t))
                     (t
                      (scan 8 sb-simd-avx2:s32.8-sap-ref
                            (sb-simd-avx2:s32.8-sap-ref bsap 0) (sb-simd-avx2:s32.8-sap-ref bsap 8)
                            nil nil
                            sb-simd-avx2:s32.8= sb-simd-avx2:u32.8-and sb-simd-avx2:s32.8-or sb-simd-avx2:u32.8-or
                            sb-simd-avx2:u32.8-movemask nil nil)))))))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-probe-short-pair (text start end packed width)
  "Search full 32-lane windows for a packed literal of two or three bytes.
START is inclusive and END is exclusive. The caller supplies at least 32
candidate starts and ensures each full literal fits within TEXT. Return NIL
on a miss."
  (declare (type simple-base-string text)
           (type fixnum start end)
           (type (unsigned-byte 64) packed)
           (type (integer 2 3) width)
           (optimize (speed 3) (safety 0)))
  (let ((table *are-byte-broadcast-table*))
    (multiple-value-prog1
        (sb-sys:with-pinned-objects (text table)
          (let* ((data (sb-sys:vector-sap text))
                 (broadcasts (sb-sys:vector-sap table))
                 (first (are-u8-vec broadcasts (ldb (byte 8 0) packed)))
                 (second (are-u8-vec broadcasts (ldb (byte 8 8) packed)))
                 (last (- end 32)))
            (declare (type fixnum last))
            ;; The earlier windows have ruled out the overlapping lanes.
            ;; Each lane can read the entire literal, including the last lane.
            (loop for index of-type fixnum = start then (min (+ index 32) last)
                  for a = (sb-simd-avx2:u8.32-sap-ref data index)
                  for b = (sb-simd-avx2:u8.32-sap-ref data (1+ index))
                  for hits of-type (unsigned-byte 32) =
                                                      (sb-simd-avx2:u8.32-movemask
                                                       (sb-simd-avx2:u8.32-and (sb-simd-avx2:u8.32= a first)
                                                                               (sb-simd-avx2:u8.32= b second)))
                  do (loop while (plusp hits)
                           for hit of-type fixnum = (+ index (are-mask-ctz hits))
                           when (or (= width 2)
                                    (= (sb-sys:sap-ref-8 data (+ hit 2)) (ldb (byte 8 16) packed)))
                             do (return-from are-vector-probe-short-pair
                                  (progn (sb-simd-avx:vzeroupper) hit))
                           do (setf hits (logand hits (1- hits))))
                  until (= index last))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-probe-short-literal (plan text start end)
  "Search a validated base-string slice [START, END) using a rare-pair SIMD plan.
Uses 32-byte AVX2 for spans >= 32 + MAX-POS, 16-byte AVX for spans >= 16 + MAX-POS,
and SWAR/scalar for shorter slices."
  (declare (type are-short-literal plan)
           (type simple-base-string text)
           (type fixnum start end)
           (optimize (speed 3) (safety 0)))
  (let* ((width (are-short-literal-width plan))
         (limit (- end width)))
    (declare (type fixnum limit))
    (when (< limit start)
      (return-from are-vector-probe-short-literal nil))
    (let* ((max-pos (are-short-literal-max-pos plan))
           (last-vec32 (- end 32 max-pos)))
      (declare (type fixnum last-vec32))
      (when (>= last-vec32 start)
        (let ((tbl (load-time-value *are-byte-broadcast-table* t)))
          (declare (type (simple-array (signed-byte 8) (*)) tbl))
          (return-from are-vector-probe-short-literal
            (prog1
                (block done32
                  (sb-sys:with-pinned-objects (text tbl)
                    (let* ((data (sb-sys:vector-sap text))
                           (tsap (sb-sys:vector-sap tbl))
                           (v0 (are-s8-vec tsap (are-short-literal-c0 plan)))
                           (v1 (are-s8-vec tsap (are-short-literal-c1 plan)))
                           (p0 (sb-sys:sap+ data (are-short-literal-pos0 plan)))
                           (p1 (sb-sys:sap+ data (are-short-literal-pos1 plan)))
                           (index start))
                      (declare (type fixnum index))
                      (flet ((verify (base m)
                               (declare (type fixnum base) (type (unsigned-byte 32) m))
                               (let ((packed (are-short-literal-packed plan))
                                     (mask (are-short-literal-mask plan))
                                     (last-word (- end 8)))
                                 (declare (type (unsigned-byte 64) packed mask) (type fixnum last-word))
                                 (loop while (plusp m)
                                       for lane of-type (integer 0 31) = (are-mask-ctz m)
                                       for pos of-type fixnum = (+ base lane)
                                       while (<= pos limit)
                                       for word of-type (unsigned-byte 64) =
                                         (if (<= pos last-word)
                                             (sb-sys:sap-ref-64 data pos)
                                             (ash (sb-sys:sap-ref-64 data last-word)
                                                  (* (the (integer -7 -1) (- last-word pos)) 8)))
                                       when (= packed (logand mask word))
                                         do (return-from done32 pos)
                                       do (setf m (logand m (1- m)))))))
                        (declare (notinline verify))
                        (loop while (<= index last-vec32)
                              for m of-type (unsigned-byte 32) =
                                (sb-simd-avx2:u8.32-movemask
                                 (sb-simd-avx2:u8.32-and
                                  (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref p0 index) v0)
                                  (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref p1 index) v1)))
                              when (plusp m)
                                do (verify index m)
                              do (incf index 32))
                        (when (<= index limit)
                          (let ((m (ash (sb-simd-avx2:u8.32-movemask
                                         (sb-simd-avx2:u8.32-and
                                          (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref p0 last-vec32) v0)
                                          (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref p1 last-vec32) v1)))
                                        (the (integer -31 -1) (- last-vec32 index)))))
                            (declare (type (unsigned-byte 32) m))
                            (when (plusp m)
                              (verify index m)))))))
                  nil)
                (sb-simd-avx:vzeroupper)))))
      (let ((last-vec16 (- end 16 max-pos)))
        (declare (type fixnum last-vec16))
        (when (>= last-vec16 start)
          (let ((tbl (load-time-value *are-byte-broadcast-table* t)))
            (declare (type (simple-array (signed-byte 8) (*)) tbl))
            (sb-sys:with-pinned-objects (text tbl)
              (let* ((data (sb-sys:vector-sap text))
                     (tsap (sb-sys:vector-sap tbl))
                     (v0 (sb-simd-avx:s8.16-sap-ref tsap (ash (are-short-literal-c0 plan) 5)))
                     (v1 (sb-simd-avx:s8.16-sap-ref tsap (ash (are-short-literal-c1 plan) 5)))
                     (p0 (sb-sys:sap+ data (are-short-literal-pos0 plan)))
                     (p1 (sb-sys:sap+ data (are-short-literal-pos1 plan)))
                     (index start))
                (declare (type fixnum index))
                (flet ((verify (base m)
                         (declare (type fixnum base) (type (unsigned-byte 32) m))
                         (let ((packed (are-short-literal-packed plan))
                               (mask (are-short-literal-mask plan))
                               (last-word (- end 8)))
                           (declare (type (unsigned-byte 64) packed mask) (type fixnum last-word))
                           (loop while (plusp m)
                                 for lane of-type (integer 0 15) = (are-mask-ctz m)
                                 for pos of-type fixnum = (+ base lane)
                                 while (<= pos limit)
                                 for word of-type (unsigned-byte 64) =
                                   (if (<= pos last-word)
                                       (sb-sys:sap-ref-64 data pos)
                                       (ash (sb-sys:sap-ref-64 data last-word)
                                            (* (the (integer -7 -1) (- last-word pos)) 8)))
                                 when (= packed (logand mask word))
                                   do (return-from are-vector-probe-short-literal pos)
                                 do (setf m (logand m (1- m)))))))
                  (declare (notinline verify))
                  (loop while (<= index last-vec16)
                        for m of-type (unsigned-byte 32) =
                          (sb-simd-avx:u8.16-movemask
                           (sb-simd-avx:u8.16-and
                            (sb-simd-avx:s8.16= (sb-simd-avx:s8.16-sap-ref p0 index) v0)
                            (sb-simd-avx:s8.16= (sb-simd-avx:s8.16-sap-ref p1 index) v1)))
                        when (plusp m)
                          do (verify index m)
                        do (incf index 16))
                  (when (<= index limit)
                    (let ((m (ash (sb-simd-avx:u8.16-movemask
                                   (sb-simd-avx:u8.16-and
                                    (sb-simd-avx:s8.16= (sb-simd-avx:s8.16-sap-ref p0 last-vec16) v0)
                                    (sb-simd-avx:s8.16= (sb-simd-avx:s8.16-sap-ref p1 last-vec16) v1)))
                                  (the (integer -15 -1) (- last-vec16 index)))))
                      (declare (type (unsigned-byte 32) m))
                      (when (plusp m)
                        (verify index m)))))))
            (return-from are-vector-probe-short-literal nil)))
        (are-short-literal-swar-search plan text start end)))))

(defun are-vector-probe-bytes8 (text start end b0 b1 b2 b3 b4 b5 b6 b7)
  "Return the first offset in [START, END) matching any of 8 bytes B0..B7 in a SIMPLE-BASE-STRING.
The caller checks 0 <= START <= END <= (LENGTH TEXT) and 0 <= B0..B7 < 256."
  (declare (type simple-base-string text) (type fixnum start end)
           (type (unsigned-byte 8) b0 b1 b2 b3 b4 b5 b6 b7))
  (let ((tbl *are-byte-broadcast-table*))
    (multiple-value-prog1
        (sb-sys:with-pinned-objects (text tbl)
          (let* ((data (sb-sys:vector-sap text))
                 (tsap (sb-sys:vector-sap tbl))
                 (v0 (are-s8-vec tsap b0))
                 (v1 (are-s8-vec tsap b1))
                 (v2 (are-s8-vec tsap b2))
                 (v3 (are-s8-vec tsap b3))
                 (v4 (are-s8-vec tsap b4))
                 (v5 (are-s8-vec tsap b5))
                 (v6 (are-s8-vec tsap b6))
                 (v7 (are-s8-vec tsap b7))
                 (index start)
                 (limit (- end 32)))
            (declare (type fixnum index limit) (optimize (speed 3) (safety 0)))
            (loop while (<= index limit)
                  for block = (sb-simd-avx2:s8.32-sap-ref data index)
                  for m01 = (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= block v0)
                                                   (sb-simd-avx2:s8.32= block v1))
                  for m23 = (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= block v2)
                                                   (sb-simd-avx2:s8.32= block v3))
                  for m45 = (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= block v4)
                                                   (sb-simd-avx2:s8.32= block v5))
                  for m67 = (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= block v6)
                                                   (sb-simd-avx2:s8.32= block v7))
                  for mask of-type (unsigned-byte 32) =
                                                      (sb-simd-avx2:u8.32-movemask
                                                       (sb-simd-avx2:u8.32-or (sb-simd-avx2:u8.32-or m01 m23)
                                                                              (sb-simd-avx2:u8.32-or m45 m67)))
                  when (plusp mask)
                    return (values (+ index (are-mask-ctz mask)) index)
                  do (incf index 32)
                  finally (return (values nil index)))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-probe-two-triples (text start end a0 a1 a2 da b0 b1 b2 db)
  "Return the first offset in [START, END) matching either (A0,A1,A2@+DA) or (B0,B1,B2@+DB).
The caller checks 0 <= START <= END <= (- (LENGTH TEXT) (MAX DA DB)) and DA, DB >= 2."
  (declare (type simple-base-string text) (type fixnum start end da db)
           (type (unsigned-byte 8) a0 a1 a2 b0 b1 b2))
  (let ((tbl *are-byte-broadcast-table*))
    (multiple-value-prog1
        (sb-sys:with-pinned-objects (text tbl)
          (let* ((data (sb-sys:vector-sap text))
                 (tsap (sb-sys:vector-sap tbl))
                 (va0 (are-s8-vec tsap a0))
                 (va1 (are-s8-vec tsap a1))
                 (va2 (are-s8-vec tsap a2))
                 (vb0 (are-s8-vec tsap b0))
                 (vb1 (are-s8-vec tsap b1))
                 (vb2 (are-s8-vec tsap b2))
                 (index start)
                 (limit (- end 32)))
            (declare (type fixnum index limit) (optimize (speed 3) (safety 0)))
            (loop while (<= index limit)
                  for s0 = (sb-simd-avx2:s8.32-sap-ref data index)
                  for s1 = (sb-simd-avx2:s8.32-sap-ref data (the fixnum (1+ index)))
                  for sa2 = (sb-simd-avx2:s8.32-sap-ref data (the fixnum (+ index da)))
                  for sb2 = (if (= da db) sa2 (sb-simd-avx2:s8.32-sap-ref data (the fixnum (+ index db))))
                  for ma = (sb-simd-avx2:u8.32-and
                            (sb-simd-avx2:u8.32-and (sb-simd-avx2:s8.32= s0 va0)
                                                    (sb-simd-avx2:s8.32= s1 va1))
                            (sb-simd-avx2:s8.32= sa2 va2))
                  for mb = (sb-simd-avx2:u8.32-and
                            (sb-simd-avx2:u8.32-and (sb-simd-avx2:s8.32= s0 vb0)
                                                    (sb-simd-avx2:s8.32= s1 vb1))
                            (sb-simd-avx2:s8.32= sb2 vb2))
                  for mask of-type (unsigned-byte 32) =
                                                      (sb-simd-avx2:u8.32-movemask (sb-simd-avx2:u8.32-or ma mb))
                  when (plusp mask)
                    return (values (+ index (are-mask-ctz mask)) index)
                  do (incf index 32)
                  finally (return (values nil index)))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-probe-teddy2 (text start end lo0 hi0 lo1 hi1)
  "Return the first offset in [START, END) matching a 2-byte Teddy nibble-LUT in SIMPLE-BASE-STRING.
The caller checks 0 <= START <= END <= (1- (LENGTH TEXT))."
  (declare (type simple-base-string text) (type fixnum start end)
           (type (simple-array (unsigned-byte 8) (32)) lo0 hi0 lo1 hi1))
  ;; 2-byte AVX2 Teddy: each 32-byte LUT holds two identical 16-byte tables
  ;; mapping a 4-bit nibble to an 8-bit bucket bitmask (one bit per branch
  ;; mod 8). For each position i, VPSHUFB looks up the low/high nibbles of
  ;; TEXT[i] and TEXT[i+1] and ANDs all four masks; a nonzero byte flags a
  ;; candidate bucket. High nibbles are extracted with 256-bit VPSRLVD
  ;; (u32.8-shiftr) rather than 128-bit XMM shifts to avoid AVX-SSE stalls.
  (let ((tbl *are-byte-broadcast-table*)
        (u32-4 *are-u32-4-table*))
    (multiple-value-prog1
        (block are-vector-probe-teddy2
          (sb-sys:with-pinned-objects (text lo0 hi0 lo1 hi1 tbl u32-4)
            (let* ((data (sb-sys:vector-sap text))
                   (tsap (sb-sys:vector-sap tbl))
                   (vlo0 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo0) 0))
                   (vhi0 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi0) 0))
                   (vlo1 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo1) 0))
                   (vhi1 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi1) 0))
                   (shift4 (sb-simd-avx2:u32.8-sap-ref (sb-sys:vector-sap u32-4) 0))
                   (nibble (are-u8-vec tsap #x0f))
                   (zero (are-u8-vec tsap 0))
                   (index start)
                   (limit2 (- end 64))
                   (limit1 (- end 32)))
              (declare (type fixnum index limit2 limit1) (optimize (speed 3) (safety 0)))
              (flet ((chunk-hit (pos)
                       (declare (type fixnum pos))
                       (let* ((b0 (sb-simd-avx2:u8.32-sap-ref data pos))
                              (b1 (sb-simd-avx2:u8.32-sap-ref data (the fixnum (1+ pos))))
                              (b0-lo (sb-simd-avx2:u8.32-and b0 nibble))
                              (b0-hi (sb-simd-avx2:u8.32-and
                                      (sb-simd-avx2:u8.32!
                                       (sb-simd-avx2:u32.8-shiftr (sb-simd-avx2:u32.8! b0) shift4))
                                      nibble))
                              (b1-lo (sb-simd-avx2:u8.32-and b1 nibble))
                              (b1-hi (sb-simd-avx2:u8.32-and
                                      (sb-simd-avx2:u8.32!
                                       (sb-simd-avx2:u32.8-shiftr (sb-simd-avx2:u32.8! b1) shift4))
                                      nibble))
                              (m0 (sb-simd-avx2:u8.32-and (sb-simd-avx2:u8.32-shuffle vlo0 b0-lo)
                                                          (sb-simd-avx2:u8.32-shuffle vhi0 b0-hi)))
                              (m1 (sb-simd-avx2:u8.32-and (sb-simd-avx2:u8.32-shuffle vlo1 b1-lo)
                                                          (sb-simd-avx2:u8.32-shuffle vhi1 b1-hi))))
                         (sb-simd-avx2:u8.32-and m0 m1))))
                (declare (inline chunk-hit))
                (loop while (<= index limit2)
                      for h0 = (chunk-hit index)
                      for h1 = (chunk-hit (the fixnum (+ index 32)))
                      for combined of-type (unsigned-byte 32) =
                                                              (sb-simd-avx2:u8.32-movemask
                                                               (sb-simd-avx2:u8.32= (sb-simd-avx2:u8.32-or h0 h1) zero))
                      when (/= combined #xffffffff)
                        do (let ((m0 (logxor #xffffffff
                                             (sb-simd-avx2:u8.32-movemask (sb-simd-avx2:u8.32= h0 zero)))))
                             (declare (type (unsigned-byte 32) m0))
                             (when (plusp m0)
                               (return-from are-vector-probe-teddy2
                                 (values (+ index (are-mask-ctz m0)) index))))
                           (let ((m1 (logxor #xffffffff
                                             (sb-simd-avx2:u8.32-movemask (sb-simd-avx2:u8.32= h1 zero)))))
                             (declare (type (unsigned-byte 32) m1))
                             (return-from are-vector-probe-teddy2
                               (values (+ index 32 (are-mask-ctz m1)) (+ index 32))))
                      do (incf index 64))
                (loop while (<= index limit1)
                      for h = (chunk-hit index)
                      for mask of-type (unsigned-byte 32) =
                                                          (logxor #xffffffff (sb-simd-avx2:u8.32-movemask (sb-simd-avx2:u8.32= h zero)))
                      when (plusp mask)
                        return (values (+ index (are-mask-ctz mask)) index)
                      do (incf index 32)
                      finally
                         (when (and (< index end) (>= end 32))
                           ;; Read an overlapping final block. Mask out positions
                           ;; before the current search start.
                           (let* ((base (- end 32))
                                  (skip (the (integer 0 31) (- index base)))
                                  (mask (logxor #xffffffff
                                                (sb-simd-avx2:u8.32-movemask
                                                 (sb-simd-avx2:u8.32= (chunk-hit base) zero))))
                                  (remaining (logand mask (logand #xffffffff (lognot (1- (ash 1 skip)))))))
                             (declare (type fixnum base) (type (unsigned-byte 32) mask remaining))
                             (return (if (plusp remaining)
                                         (values (the fixnum (+ base (are-mask-ctz remaining))) base)
                                         (values nil end)))))
                         (return (values nil index)))))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-probe-short-teddy2 (text end tables)
  "Search up to 31 candidate starts using two overlapping 16-lane blocks."
  ;; END counts candidate starts; each lane also reads its following byte.
  ;; The second block ends at END, so that byte is readable, and overlapping
  ;; lanes are harmless because the first block was searched in order.
  (declare (type simple-base-string text)
           (type (integer 16 31) end) (type simple-vector tables)
           (optimize (speed 3) (safety 0)))
  (let ((lo0 (svref tables 0)) (hi0 (svref tables 1))
                               (lo1 (svref tables 2)) (hi1 (svref tables 3)))
    (sb-sys:with-pinned-objects (text lo0 hi0 lo1 hi1)
      (let ((data (sb-sys:vector-sap text))
            (vlo0 (sb-simd-avx:u8.16-sap-ref (sb-sys:vector-sap lo0) 0))
            (vhi0 (sb-simd-avx:u8.16-sap-ref (sb-sys:vector-sap hi0) 0))
            (vlo1 (sb-simd-avx:u8.16-sap-ref (sb-sys:vector-sap lo1) 0))
            (vhi1 (sb-simd-avx:u8.16-sap-ref (sb-sys:vector-sap hi1) 0))
            (nibble (sb-simd-avx:u8.16-broadcast 15))
            (shift4 (sb-simd-avx:u32.4-broadcast 4))
            (zero (sb-simd-avx:u8.16-broadcast 0)))
        (flet ((lookup (code lo hi)
                 (sb-simd-avx:u8.16-and
                  (sb-simd-avx:u8.16-shuffle lo (sb-simd-avx:u8.16-and code nibble))
                  (sb-simd-avx:u8.16-shuffle
                   hi (sb-simd-avx:u8.16-and
                       (sb-simd-avx:u8.16!
                        (sb-simd-avx2:u32.4-shiftr (sb-simd-avx:u32.4! code) shift4))
                       nibble)))))
          (declare (inline lookup))
          (loop repeat (if (= end 16) 1 2)
                for index of-type fixnum = 0 then (- end 16)
                for a = (lookup (sb-simd-avx:u8.16-sap-ref data index) vlo0 vhi0)
                for b = (lookup (sb-simd-avx:u8.16-sap-ref data (1+ index)) vlo1 vhi1)
                for mask = (logxor #xffff
                                   (sb-simd-avx:u8.16-movemask
                                    (sb-simd-avx:u8.16= (sb-simd-avx:u8.16-and a b) zero)))
                when (plusp mask)
                  return (+ index (are-mask-ctz mask))))))))

(defun are-vector-probe-teddy3 (text start end lo0 hi0 lo1 hi1 lo2 hi2)
  "Return the first offset in [START, END) matching a 3-byte Teddy nibble-LUT in SIMPLE-BASE-STRING.
The caller checks 0 <= START <= END <= (- (LENGTH TEXT) 2)."
  (declare (type simple-base-string text) (type fixnum start end)
           (type (simple-array (unsigned-byte 8) (32)) lo0 hi0 lo1 hi1 lo2 hi2))
  (let ((tbl *are-byte-broadcast-table*)
        (u32-4 *are-u32-4-table*))
    (multiple-value-prog1
        (block are-vector-probe-teddy3
          (sb-sys:with-pinned-objects (text lo0 hi0 lo1 hi1 lo2 hi2 tbl u32-4)
            (let* ((data (sb-sys:vector-sap text))
                   (tsap (sb-sys:vector-sap tbl))
                   (vlo0 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo0) 0))
                   (vhi0 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi0) 0))
                   (vlo1 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo1) 0))
                   (vhi1 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi1) 0))
                   (vlo2 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo2) 0))
                   (vhi2 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi2) 0))
                   (shift4 (sb-simd-avx2:u32.8-sap-ref (sb-sys:vector-sap u32-4) 0))
                   (nibble (are-u8-vec tsap #x0f))
                   (zero (are-u8-vec tsap 0))
                   (index start)
                   (limit2 (- end 64))
                   (limit1 (- end 32)))
              (declare (type fixnum index limit2 limit1) (optimize (speed 3) (safety 0)))
              (flet ((lookup (b vlo vhi)
                       (sb-simd-avx2:u8.32-and
                        (sb-simd-avx2:u8.32-shuffle vlo (sb-simd-avx2:u8.32-and b nibble))
                        (sb-simd-avx2:u8.32-shuffle
                         vhi (sb-simd-avx2:u8.32-and
                              (sb-simd-avx2:u8.32!
                               (sb-simd-avx2:u32.8-shiftr (sb-simd-avx2:u32.8! b) shift4))
                              nibble)))))
                (declare (inline lookup))
                (flet ((chunk-hit (pos)
                         (declare (type fixnum pos))
                         (let* ((m0 (lookup (sb-simd-avx2:u8.32-sap-ref data pos) vlo0 vhi0))
                                (m1 (lookup (sb-simd-avx2:u8.32-sap-ref data (the fixnum (1+ pos))) vlo1 vhi1))
                                (m2 (lookup (sb-simd-avx2:u8.32-sap-ref data (the fixnum (+ pos 2))) vlo2 vhi2)))
                           (sb-simd-avx2:u8.32-and (sb-simd-avx2:u8.32-and m0 m1) m2))))
                  (declare (inline chunk-hit))
                  (loop while (<= index limit2)
                        for h0 = (chunk-hit index)
                        for h1 = (chunk-hit (the fixnum (+ index 32)))
                        for combined of-type (unsigned-byte 32) =
                                                                (sb-simd-avx2:u8.32-movemask
                                                                 (sb-simd-avx2:u8.32= (sb-simd-avx2:u8.32-or h0 h1) zero))
                        when (/= combined #xffffffff)
                          do (let ((m0 (logxor #xffffffff
                                               (sb-simd-avx2:u8.32-movemask (sb-simd-avx2:u8.32= h0 zero)))))
                               (declare (type (unsigned-byte 32) m0))
                               (when (plusp m0)
                                 (return-from are-vector-probe-teddy3
                                   (values (+ index (are-mask-ctz m0)) index))))
                             (let ((m1 (logxor #xffffffff
                                               (sb-simd-avx2:u8.32-movemask (sb-simd-avx2:u8.32= h1 zero)))))
                               (declare (type (unsigned-byte 32) m1))
                               (return-from are-vector-probe-teddy3
                                 (values (+ index 32 (are-mask-ctz m1)) (+ index 32))))
                        do (incf index 64))
                  (loop while (<= index limit1)
                        for h = (chunk-hit index)
                        for mask of-type (unsigned-byte 32) =
                                                            (logxor #xffffffff (sb-simd-avx2:u8.32-movemask (sb-simd-avx2:u8.32= h zero)))
                        when (plusp mask)
                          return (values (+ index (are-mask-ctz mask)) index)
                        do (incf index 32)
                        finally
                           (when (and (< index end) (>= end 32))
                             (let* ((base (- end 32))
                                    (skip (the (integer 0 31) (- index base)))
                                    (mask (logxor #xffffffff
                                                  (sb-simd-avx2:u8.32-movemask
                                                   (sb-simd-avx2:u8.32= (chunk-hit base) zero))))
                                    (remaining (logand mask (logand #xffffffff (lognot (1- (ash 1 skip)))))))
                               (declare (type fixnum base) (type (unsigned-byte 32) mask remaining))
                               (return (if (plusp remaining)
                                           (values (the fixnum (+ base (are-mask-ctz remaining))) base)
                                           (values nil end)))))
                           (return (values nil index))))))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-probe-short-teddy3 (text start end lo0 hi0 lo1 hi1 lo2 hi2)
  "Search 16..31 candidate starts in [START, END) using two overlapping 16-lane VEX AVX blocks.
The caller checks 0 <= START, 16 <= (- END START) <= 31, and END <= (- (LENGTH TEXT) 2)."
  (declare (type simple-base-string text)
           (type fixnum start end)
           (type (simple-array (unsigned-byte 8) (32)) lo0 hi0 lo1 hi1 lo2 hi2)
           (optimize (speed 3) (safety 0)))
  (sb-sys:with-pinned-objects (text lo0 hi0 lo1 hi1 lo2 hi2)
    (let ((data (sb-sys:vector-sap text))
          (vlo0 (sb-simd-avx:u8.16-sap-ref (sb-sys:vector-sap lo0) 0))
          (vhi0 (sb-simd-avx:u8.16-sap-ref (sb-sys:vector-sap hi0) 0))
          (vlo1 (sb-simd-avx:u8.16-sap-ref (sb-sys:vector-sap lo1) 0))
          (vhi1 (sb-simd-avx:u8.16-sap-ref (sb-sys:vector-sap hi1) 0))
          (vlo2 (sb-simd-avx:u8.16-sap-ref (sb-sys:vector-sap lo2) 0))
          (vhi2 (sb-simd-avx:u8.16-sap-ref (sb-sys:vector-sap hi2) 0))
          (nibble (sb-simd-avx:u8.16-broadcast 15))
          (shift4 (sb-simd-avx:u32.4-broadcast 4))
          (zero (sb-simd-avx:u8.16-broadcast 0)))
      (flet ((lookup (code lo hi)
               (sb-simd-avx:u8.16-and
                (sb-simd-avx:u8.16-shuffle lo (sb-simd-avx:u8.16-and code nibble))
                (sb-simd-avx:u8.16-shuffle
                 hi (sb-simd-avx:u8.16-and
                     (sb-simd-avx:u8.16!
                      (sb-simd-avx2:u32.4-shiftr (sb-simd-avx:u32.4! code) shift4))
                     nibble)))))
        (declare (inline lookup))
        (loop repeat (if (= (the fixnum (- end start)) 16) 1 2)
              for index of-type fixnum = start then (the fixnum (- end 16))
              for a = (lookup (sb-simd-avx:u8.16-sap-ref data index) vlo0 vhi0)
              for b = (lookup (sb-simd-avx:u8.16-sap-ref data (the fixnum (1+ index))) vlo1 vhi1)
              for c = (lookup (sb-simd-avx:u8.16-sap-ref data (the fixnum (+ index 2))) vlo2 vhi2)
              for mask of-type (unsigned-byte 16) =
                                                  (logxor #xffff
                                                          (sb-simd-avx:u8.16-movemask
                                                           (sb-simd-avx:u8.16=
                                                            (sb-simd-avx:u8.16-and (sb-simd-avx:u8.16-and a b) c)
                                                            zero)))
              when (plusp mask)
                return (values (the fixnum (+ index (are-mask-ctz mask))) end)
              finally (return (values nil end)))))))

(defun are-vector-probe-range-lit (text start end low high lit-code)
  "Return the first offset i in [START, END) where TEXT[i] in [LOW, HIGH] and TEXT[i+1] = LIT-CODE.
The caller checks 0 <= START <= END <= (1- (LENGTH TEXT)) and 0 <= LOW <= HIGH <= 127, 0 <= LIT-CODE <= 127."
  (declare (type simple-base-string text) (type fixnum start end)
           (type (integer 0 127) low high lit-code)
           (optimize (speed 3) (safety 0)))
  ;; Signed s8 comparisons work directly because 0 <= LOW <= HIGH <= 127:
  ;; any byte >= 128 is negative in s8, so (s8.32> vlow b0) marks it outside.
  ;; VPANDN (u8.32-andc1) combines (NOT outside) AND (b1 == lit-code) in one op.
  ;; Check the first delimiter directly. Dense false candidates are handled
  ;; together by the range-and-literal probe below.
  (when (>= (- end start) 128)
    (let ((hit (are-byte-position (code-char lit-code) text (1+ start) (1+ end))))
      (unless hit (return-from are-vector-probe-range-lit (values nil end)))
      (let ((previous (the fixnum (1- hit))))
        (when (<= low (char-code (char text previous)) high)
          (return-from are-vector-probe-range-lit (values previous previous))))
      (setf start hit)))
  (let ((tbl *are-byte-broadcast-table*))
    (multiple-value-prog1
        (block are-vector-probe-range-lit-body
          (sb-sys:with-pinned-objects (text tbl)
            (let* ((data (sb-sys:vector-sap text))
                   (tsap (sb-sys:vector-sap tbl))
                   (vlow (are-s8-vec tsap low))
                   (vhigh (are-s8-vec tsap high))
                   (vlit (are-s8-vec tsap lit-code))
                   (index start)
                   (limit2 (- end 64))
                   (limit1 (- end 32)))
              (declare (type fixnum index limit2 limit1))
              (flet ((chunk-hit (pos)
                       (declare (type fixnum pos))
                       (let* ((b0 (sb-simd-avx2:s8.32-sap-ref data pos))
                              (b1 (sb-simd-avx2:s8.32-sap-ref data (the fixnum (1+ pos))))
                              (outside (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32> vlow b0)
                                                              (sb-simd-avx2:s8.32> b0 vhigh)))
                              (lit-eq (sb-simd-avx2:s8.32= b1 vlit)))
                         (sb-simd-avx2:u8.32-andc1 outside lit-eq))))
                (declare (inline chunk-hit))
                (loop while (<= index limit2)
                      for h0 = (chunk-hit index)
                      for h1 = (chunk-hit (the fixnum (+ index 32)))
                      for combined of-type (unsigned-byte 32) =
                                                              (sb-simd-avx2:u8.32-movemask (sb-simd-avx2:u8.32-or h0 h1))
                      when (plusp combined)
                        do (let ((m0 (sb-simd-avx2:u8.32-movemask h0)))
                             (declare (type (unsigned-byte 32) m0))
                             (when (plusp m0)
                               (return-from are-vector-probe-range-lit-body
                                 (values (+ index (are-mask-ctz m0)) index))))
                           (let ((m1 (sb-simd-avx2:u8.32-movemask h1)))
                             (declare (type (unsigned-byte 32) m1))
                             (return-from are-vector-probe-range-lit-body
                               (values (+ index 32 (are-mask-ctz m1)) (+ index 32))))
                      do (incf index 64))
                (loop while (<= index limit1)
                      for mask of-type (unsigned-byte 32) = (sb-simd-avx2:u8.32-movemask (chunk-hit index))
                      when (plusp mask)
                        return (values (+ index (are-mask-ctz mask)) index)
                      do (incf index 32)
                      finally (return (values nil index)))))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-probe-req-pair-range (text from to code p0 p1 nlo nhi)
  "Return the first offset i in [FROM, TO) where TEXT[i] = CODE, TEXT[i-1] in {P0, P1},
and NLO <= TEXT[i+1] <= NHI, or NIL.
The caller guarantees 1 <= FROM <= TO <= (1- (LENGTH TEXT)) and 0 <= CODE,P0,P1,NLO,NHI <= 127."
  (declare (type simple-base-string text)
           (type fixnum from to)
           (type (unsigned-byte 8) code p0 p1 nlo nhi)
           (optimize (speed 3) (safety 0)))
  (let ((span (- to from)))
    (declare (type fixnum span))
    (cond
      ((>= span 32)
       (let ((tbl (load-time-value *are-byte-broadcast-table* t)))
         (declare (type (simple-array (signed-byte 8) (*)) tbl))
         (prog1
             (block done32
               (sb-sys:with-pinned-objects (text tbl)
                 (let* ((data (sb-sys:vector-sap text))
                        (tsap (sb-sys:vector-sap tbl))
                        (vc (are-s8-vec tsap code))
                        (vp0 (are-s8-vec tsap p0))
                        (vp1 (are-s8-vec tsap p1))
                        (vlo (are-s8-vec tsap nlo))
                        (vhi (are-s8-vec tsap nhi))
                        (limit (- to 32))
                        (index from))
                   (declare (type fixnum limit index))
                   (flet ((chunk (pos)
                            (declare (type fixnum pos))
                            (let* ((cur (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref data pos) vc))
                                   (prv (sb-simd-avx2:s8.32-sap-ref data (1- pos)))
                                   (pok (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= prv vp0)
                                                               (sb-simd-avx2:s8.32= prv vp1)))
                                   (nxt (sb-simd-avx2:s8.32-sap-ref data (1+ pos)))
                                   (nout (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32> vlo nxt)
                                                                (sb-simd-avx2:s8.32> nxt vhi))))
                              (sb-simd-avx2:u8.32-movemask
                               (sb-simd-avx2:u8.32-andc1 nout (sb-simd-avx2:u8.32-and cur pok))))))
                     (declare (inline chunk))
                     (loop while (<= index limit)
                           for m of-type (unsigned-byte 32) = (chunk index)
                           when (plusp m)
                             do (return-from done32 (the fixnum (+ index (are-mask-ctz m))))
                           do (incf index 32))
                     (when (< index to)
                       (let ((m (ash (chunk limit) (the (integer -31 -1) (- limit index)))))
                         (declare (type (unsigned-byte 32) m))
                         (when (plusp m)
                           (return-from done32 (the fixnum (+ index (are-mask-ctz m))))))))))
               nil)
           (sb-simd-avx:vzeroupper))))
      ((>= span 16)
       (let ((tbl (load-time-value *are-byte-broadcast-table* t)))
         (declare (type (simple-array (signed-byte 8) (*)) tbl))
         (sb-sys:with-pinned-objects (text tbl)
           (let* ((data (sb-sys:vector-sap text))
                  (tsap (sb-sys:vector-sap tbl))
                  (vc (sb-simd-avx:s8.16-sap-ref tsap (ash code 5)))
                  (vp0 (sb-simd-avx:s8.16-sap-ref tsap (ash p0 5)))
                  (vp1 (sb-simd-avx:s8.16-sap-ref tsap (ash p1 5)))
                  (vlo (sb-simd-avx:s8.16-sap-ref tsap (ash nlo 5)))
                  (vhi (sb-simd-avx:s8.16-sap-ref tsap (ash nhi 5)))
                  (limit (- to 16))
                  (index from))
             (declare (type fixnum limit index))
             (flet ((chunk (pos)
                      (declare (type fixnum pos))
                      (let* ((cur (sb-simd-avx:s8.16= (sb-simd-avx:s8.16-sap-ref data pos) vc))
                             (prv (sb-simd-avx:s8.16-sap-ref data (1- pos)))
                             (pok (sb-simd-avx:u8.16-or (sb-simd-avx:s8.16= prv vp0)
                                                        (sb-simd-avx:s8.16= prv vp1)))
                             (nxt (sb-simd-avx:s8.16-sap-ref data (1+ pos)))
                             (nout (sb-simd-avx:u8.16-or (sb-simd-avx:s8.16> vlo nxt)
                                                         (sb-simd-avx:s8.16> nxt vhi))))
                        (sb-simd-avx:u8.16-movemask
                         (sb-simd-avx:u8.16-andc1 nout (sb-simd-avx:u8.16-and cur pok))))))
               (declare (inline chunk))
               (loop while (<= index limit)
                     for m of-type (unsigned-byte 32) = (chunk index)
                     when (plusp m)
                       do (return-from are-vector-probe-req-pair-range
                            (the fixnum (+ index (are-mask-ctz m))))
                     do (incf index 16))
               (when (< index to)
                 (let ((m (ash (chunk limit) (the (integer -15 -1) (- limit index)))))
                   (declare (type (unsigned-byte 32) m))
                   (when (plusp m)
                     (return-from are-vector-probe-req-pair-range
                       (the fixnum (+ index (are-mask-ctz m))))))))))
         nil))
      (t nil))))

(defun are-vector-probe-fixed-ranges (text start end atoms width)
  "Check every packed range at each of 32 consecutive candidate starts.
END bounds candidate starts, and the caller has reserved WIDTH - 1 trailing
characters for the displaced loads. Return the first match or the scalar tail."
  (declare (type simple-base-string text)
           (type (simple-array (unsigned-byte 32) (*)) atoms)
           (type fixnum start end width)
           (optimize (speed 3) (safety 0)))
  (let ((lows (make-array 1024 :element-type '(unsigned-byte 8)))
        (highs (make-array 1024 :element-type '(unsigned-byte 8)))
        (tbl *are-byte-broadcast-table*))
    (declare (dynamic-extent lows highs))
    ;; Each lane represents one candidate start, rather than one pattern
    ;; position.  The caller limits WIDTH to 32 and chunks the candidate
    ;; interval at polling boundaries; only full blocks are read here.
    ;; SBCL's scalar broadcast uses a legacy XMM instruction before the
    ;; AVX2 broadcast. Prepare the bounds to leave those transitions out
    ;; of the search loop.
    (loop for offset of-type fixnum below width
          for atom = (aref atoms offset)
          for base of-type fixnum from 0 by 32
          do (fill lows (if (= atom +are-digit+) 48 (ldb (byte 7 0) atom))
                   :start base :end (+ base 32))
             (fill highs (if (= atom +are-digit+) 57 (ldb (byte 7 7) atom))
                   :start base :end (+ base 32)))
    (multiple-value-prog1
        (block are-vector-probe-fixed-ranges-body
          (sb-sys:with-pinned-objects (text lows highs tbl)
            (let ((data (sb-sys:vector-sap text))
                  (low-data (sb-sys:vector-sap lows))
                  (high-data (sb-sys:vector-sap highs))
                  (zero (are-u8-vec (sb-sys:vector-sap tbl) 0)))
              (loop for index of-type fixnum from start by 32
                    while (<= index (- end 32))
                    do (let ((rejected zero))
                         (declare (type sb-simd-avx2:u8.32 rejected))
                         ;; Check the suffix first. The scalar path already handles
                         ;; workloads where the first range alone rejects most starts.
                         (loop for offset of-type fixnum downfrom (1- width) to 0
                               for base of-type fixnum = (ash offset 5)
                               for low = (sb-simd-avx2:s8.32-sap-ref low-data base)
                               for high = (sb-simd-avx2:s8.32-sap-ref high-data base)
                               for codes = (sb-simd-avx2:s8.32-sap-ref data (+ index offset))
                               do (setf rejected
                                        (sb-simd-avx2:u8.32-or
                                         rejected
                                         (sb-simd-avx2:u8.32-or
                                          (sb-simd-avx2:s8.32> low codes)
                                          (sb-simd-avx2:s8.32> codes high))))
                                  (let ((mask (sb-simd-avx2:u8.32-movemask rejected)))
                                    (when (= mask #xffffffff) (return))
                                    (when (zerop offset)
                                      (return-from are-vector-probe-fixed-ranges-body
                                        (values (+ index (are-mask-ctz (logxor mask #xffffffff))) index))))))
                    finally (return (values nil index))))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-match-fixed-prefix (text ranges width)
  "Test the first WIDTH positions. The caller guarantees 32 readable bytes."
  (declare (type simple-base-string text)
           (type (simple-array (unsigned-byte 8) (64)) ranges)
           (type (integer 4 32) width)
           (optimize (speed 3) (safety 0)))
  (sb-sys:with-pinned-objects (text ranges)
    (let* ((data (sb-sys:vector-sap ranges))
           (codes (sb-simd-avx2:s8.32-sap-ref (sb-sys:vector-sap text) 0))
           (low (sb-simd-avx2:s8.32-sap-ref data 0))
           (high (sb-simd-avx2:s8.32-sap-ref data 32)))
      (prog1 (zerop (logand (1- (ash 1 width))
                            (sb-simd-avx2:u8.32-movemask
                             (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32> low codes)
                                                    (sb-simd-avx2:s8.32> codes high)))))
        (sb-simd-avx:vzeroupper)))))

(defun are-vector-probe-chars8 (text start end codes count fold-ascii-p)
  "Return the first offset in [START, END) matching any of COUNT (1..8) codepoints in CODES.
CODES is a (SIMPLE-ARRAY (UNSIGNED-BYTE 32) (8)) padded with valid entries.
Callers must ensure all CODES entries are < 256 when TEXT is a SIMPLE-BASE-STRING.
When FOLD-ASCII-P is true, all entries in CODES are lowercase ASCII letters [97, 122]
and input lanes are OR'd with 32 before comparing."
  (declare (type simple-string text) (type fixnum start end)
           (type (simple-array (unsigned-byte 32) (8)) codes)
           (type (integer 1 8) count)
           (optimize (speed 3) (safety 0)))
  (multiple-value-prog1
      (block are-vector-probe-chars8-body
        (etypecase text
          (simple-base-string
           (let ((tbl *are-byte-broadcast-table*))
             (sb-sys:with-pinned-objects (text tbl)
               (let* ((data (sb-sys:vector-sap text))
                      (tsap (sb-sys:vector-sap tbl))
                      (v0 (are-s8-vec tsap (aref codes 0)))
                      (v1 (are-s8-vec tsap (aref codes 1)))
                      (v2 (are-s8-vec tsap (aref codes 2)))
                      (v3 (are-s8-vec tsap (aref codes 3)))
                      (bit (are-s8-vec tsap (if fold-ascii-p 32 0)))
                      (index start)
                      (limit (- end 32)))
                 (declare (type fixnum index limit))
                 (if (<= count 4)
                     (loop while (<= index limit)
                           for raw = (sb-simd-avx2:s8.32-sap-ref data index)
                           for blk = (if fold-ascii-p (sb-simd-avx2:s8.32-or raw bit) raw)
                           for m of-type (unsigned-byte 32) =
                                                            (sb-simd-avx2:u8.32-movemask
                                                             (sb-simd-avx2:u8.32-or
                                                              (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= blk v0)
                                                                                     (sb-simd-avx2:s8.32= blk v1))
                                                              (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= blk v2)
                                                                                     (sb-simd-avx2:s8.32= blk v3))))
                           when (plusp m)
                             return (values (+ index (are-mask-ctz m)) index)
                           do (incf index 32)
                           finally (return (values nil index)))
                     (let ((v4 (are-s8-vec tsap (aref codes 4)))
                           (v5 (are-s8-vec tsap (aref codes 5)))
                           (v6 (are-s8-vec tsap (aref codes 6)))
                           (v7 (are-s8-vec tsap (aref codes 7))))
                       (loop while (<= index limit)
                             for raw = (sb-simd-avx2:s8.32-sap-ref data index)
                             for blk = (if fold-ascii-p (sb-simd-avx2:s8.32-or raw bit) raw)
                             for m01 = (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= blk v0)
                                                              (sb-simd-avx2:s8.32= blk v1))
                             for m23 = (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= blk v2)
                                                              (sb-simd-avx2:s8.32= blk v3))
                             for m45 = (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= blk v4)
                                                              (sb-simd-avx2:s8.32= blk v5))
                             for m67 = (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32= blk v6)
                                                              (sb-simd-avx2:s8.32= blk v7))
                             for m of-type (unsigned-byte 32) =
                                                              (sb-simd-avx2:u8.32-movemask
                                                               (sb-simd-avx2:u8.32-or (sb-simd-avx2:u8.32-or m01 m23)
                                                                                      (sb-simd-avx2:u8.32-or m45 m67)))
                             when (plusp m)
                               return (values (+ index (are-mask-ctz m)) index)
                             do (incf index 32)
                             finally (return (values nil index)))))))))
          ((simple-array character (*))
           (let ((buf (make-array 36 :element-type '(unsigned-byte 64))))
             (declare (dynamic-extent buf))
             (dotimes (i 8) (are-fill-s32-slot buf i (aref codes i)))
             (are-fill-s32-slot buf 8 (if fold-ascii-p 32 0))
             (sb-sys:with-pinned-objects (text buf)
               (let* ((data (sb-sys:vector-sap text))
                      (bsap (sb-sys:vector-sap buf))
                      (v0 (sb-simd-avx2:s32.8-sap-ref bsap 0))
                      (v1 (sb-simd-avx2:s32.8-sap-ref bsap 8))
                      (v2 (sb-simd-avx2:s32.8-sap-ref bsap 16))
                      (v3 (sb-simd-avx2:s32.8-sap-ref bsap 24))
                      (bit (sb-simd-avx2:s32.8-sap-ref bsap 64))
                      (index start)
                      (limit2 (- end 16))
                      (limit1 (- end 8)))
                 (declare (ignorable data v0 v1 v2 v3 bit)
                          (type fixnum index limit2 limit1))
                 (if (<= count 4)
                     (macrolet ((match4 (pos)
                                  `(let* ((raw (sb-simd-avx2:s32.8-sap-ref data ,pos))
                                          (blk (if fold-ascii-p (sb-simd-avx2:s32.8-or raw bit) raw)))
                                     (sb-simd-avx2:u32.8-or
                                      (sb-simd-avx2:u32.8-or (sb-simd-avx2:s32.8= blk v0)
                                                             (sb-simd-avx2:s32.8= blk v1))
                                      (sb-simd-avx2:u32.8-or (sb-simd-avx2:s32.8= blk v2)
                                                             (sb-simd-avx2:s32.8= blk v3))))))
                       (loop while (<= index limit2)
                             for h0 = (match4 index)
                             for h1 = (match4 (the fixnum (+ index 8)))
                             when (plusp (sb-simd-avx2:u32.8-movemask (sb-simd-avx2:u32.8-or h0 h1)))
                               do (let ((m0 (sb-simd-avx2:u32.8-movemask h0)))
                                    (when (plusp m0)
                                      (return-from are-vector-probe-chars8-body
                                        (values (+ index (are-mask-ctz m0)) index))))
                                  (let ((m1 (sb-simd-avx2:u32.8-movemask h1)))
                                    (return-from are-vector-probe-chars8-body
                                      (values (+ index 8 (are-mask-ctz m1)) (+ index 8))))
                             do (incf index 16))
                       (loop while (<= index limit1)
                             for m of-type (unsigned-byte 32) = (sb-simd-avx2:u32.8-movemask (match4 index))
                             when (plusp m)
                               return (values (+ index (are-mask-ctz m)) index)
                             do (incf index 8)
                             finally (return (values nil index))))
                     (let ((v4 (sb-simd-avx2:s32.8-sap-ref bsap 32))
                           (v5 (sb-simd-avx2:s32.8-sap-ref bsap 40))
                           (v6 (sb-simd-avx2:s32.8-sap-ref bsap 48))
                           (v7 (sb-simd-avx2:s32.8-sap-ref bsap 56)))
                       (declare (ignorable v4 v5 v6 v7))
                       (macrolet ((match8 (pos)
                                    `(let* ((raw (sb-simd-avx2:s32.8-sap-ref data ,pos))
                                            (blk (if fold-ascii-p (sb-simd-avx2:s32.8-or raw bit) raw))
                                            (m01 (sb-simd-avx2:u32.8-or (sb-simd-avx2:s32.8= blk v0)
                                                                        (sb-simd-avx2:s32.8= blk v1)))
                                            (m23 (sb-simd-avx2:u32.8-or (sb-simd-avx2:s32.8= blk v2)
                                                                        (sb-simd-avx2:s32.8= blk v3)))
                                            (m45 (sb-simd-avx2:u32.8-or (sb-simd-avx2:s32.8= blk v4)
                                                                        (sb-simd-avx2:s32.8= blk v5)))
                                            (m67 (sb-simd-avx2:u32.8-or (sb-simd-avx2:s32.8= blk v6)
                                                                        (sb-simd-avx2:s32.8= blk v7))))
                                       (sb-simd-avx2:u32.8-or (sb-simd-avx2:u32.8-or m01 m23)
                                                              (sb-simd-avx2:u32.8-or m45 m67)))))
                         (loop while (<= index limit2)
                               for h0 = (match8 index)
                               for h1 = (match8 (the fixnum (+ index 8)))
                               when (plusp (sb-simd-avx2:u32.8-movemask (sb-simd-avx2:u32.8-or h0 h1)))
                                 do (let ((m0 (sb-simd-avx2:u32.8-movemask h0)))
                                      (when (plusp m0)
                                        (return-from are-vector-probe-chars8-body
                                          (values (+ index (are-mask-ctz m0)) index))))
                                    (let ((m1 (sb-simd-avx2:u32.8-movemask h1)))
                                      (return-from are-vector-probe-chars8-body
                                        (values (+ index 8 (are-mask-ctz m1)) (+ index 8))))
                               do (incf index 16))
                         (loop while (<= index limit1)
                               for m of-type (unsigned-byte 32) = (sb-simd-avx2:u32.8-movemask (match8 index))
                               when (plusp m)
                                 return (values (+ index (are-mask-ctz m)) index)
                               do (incf index 8)
                               finally (return (values nil index))))))))))))
    (sb-simd-avx:vzeroupper)))

(defun are-vector-probe-run (text start end low high min-len fold-ascii-p)
  "Return the first offset in [START, END) beginning a contiguous run of >= MIN-LEN
characters in [LOW, HIGH] (with ASCII case folding if FOLD-ASCII-P is true, where
97 <= LOW <= HIGH <= 122; otherwise 0 <= LOW <= HIGH <= 127).
Returns (VALUES HIT-START NEXT-INDEX) on a hit, or (VALUES NIL NEXT-INDEX RUN) on miss
where RUN is the count of matching characters immediately preceding NEXT-INDEX."
  (declare (type simple-string text) (type fixnum start end min-len)
           (type (integer 0 127) low high)
           (optimize (speed 3) (safety 0)))
  (multiple-value-prog1
      (block are-vector-probe-run-body
        (etypecase text
          (simple-base-string
           (let ((tbl *are-byte-broadcast-table*))
             (sb-sys:with-pinned-objects (text tbl)
               (let* ((data (sb-sys:vector-sap text))
                      (tsap (sb-sys:vector-sap tbl))
                      (vlow (are-s8-vec tsap low))
                      (vhigh (are-s8-vec tsap high))
                      (bit (are-s8-vec tsap 32))
                      (index start)
                      (limit (- end 32))
                      (run 0))
                 (declare (type fixnum index limit run))
                 (loop while (<= index limit)
                       for raw = (sb-simd-avx2:s8.32-sap-ref data index)
                       for blk = (if fold-ascii-p (sb-simd-avx2:s8.32-or raw bit) raw)
                       for outside of-type (unsigned-byte 32) =
                                                              (sb-simd-avx2:u8.32-movemask
                                                               (sb-simd-avx2:u8.32-or (sb-simd-avx2:s8.32> vlow blk)
                                                                                      (sb-simd-avx2:s8.32> blk vhigh)))
                       do (cond
                            ((= outside #xffffffff)
                             (setf run 0))
                            ((zerop outside)
                             (let ((next-run (+ run 32)))
                               (declare (type fixnum next-run))
                               (when (>= next-run min-len)
                                 (return-from are-vector-probe-run-body
                                   (values (- index run) index)))
                               (setf run next-run)))
                            (t
                             (let ((lead (are-mask-ctz outside)))
                               (declare (type fixnum lead))
                               (when (>= (+ run lead) min-len)
                                 (return-from are-vector-probe-run-body
                                   (values (- index run) index))))
                             (let ((inside (logxor #xffffffff outside)))
                               (declare (type (unsigned-byte 32) inside))
                               (when (and (< min-len 32) (>= (logcount inside) min-len))
                                 (let ((m inside)
                                       (bit-pos 0))
                                   (declare (type (unsigned-byte 32) m) (type fixnum bit-pos))
                                   (loop while (plusp m)
                                         for tz of-type fixnum = (are-mask-ctz m)
                                         do (incf bit-pos tz)
                                            (setf m (ash m (- tz)))
                                            (let* ((inv (logand #xffffffff (lognot m)))
                                                   (ones (if (zerop inv) (- 32 bit-pos) (are-mask-ctz inv))))
                                              (declare (type fixnum ones))
                                              (when (>= ones min-len)
                                                (return-from are-vector-probe-run-body
                                                  (values (+ index bit-pos) index)))
                                              (incf bit-pos ones)
                                              (setf m (if (>= ones 32) 0 (ash m (- ones))))))))
                               (setf run (- 32 (integer-length outside))))))
                          (incf index 32)
                       finally (return (values nil index run)))))))
          ((simple-array character (*))
           (let ((buf (make-array 12 :element-type '(unsigned-byte 64))))
             (declare (dynamic-extent buf))
             (are-fill-s32-slot buf 0 low)
             (are-fill-s32-slot buf 1 high)
             (are-fill-s32-slot buf 2 32)
             (sb-sys:with-pinned-objects (text buf)
               (let* ((data (sb-sys:vector-sap text))
                      (bsap (sb-sys:vector-sap buf))
                      (vlow (sb-simd-avx2:s32.8-sap-ref bsap 0))
                      (vhigh (sb-simd-avx2:s32.8-sap-ref bsap 8))
                      (bit (sb-simd-avx2:s32.8-sap-ref bsap 16))
                      (index start)
                      (limit (- end 8))
                      (run 0))
                 (declare (type fixnum index limit run))
                 (loop while (<= index limit)
                       for raw = (sb-simd-avx2:s32.8-sap-ref data index)
                       for blk = (if fold-ascii-p (sb-simd-avx2:s32.8-or raw bit) raw)
                       for outside of-type (unsigned-byte 32) =
                                                              (sb-simd-avx2:u32.8-movemask
                                                               (sb-simd-avx2:u32.8-or (sb-simd-avx2:s32.8> vlow blk)
                                                                                      (sb-simd-avx2:s32.8> blk vhigh)))
                       do (cond
                            ((= outside #xff)
                             (setf run 0))
                            ((zerop outside)
                             (let ((next-run (+ run 8)))
                               (declare (type fixnum next-run))
                               (when (>= next-run min-len)
                                 (return-from are-vector-probe-run-body
                                   (values (- index run) index)))
                               (setf run next-run)))
                            (t
                             (let ((lead (are-mask-ctz outside)))
                               (declare (type fixnum lead))
                               (when (>= (+ run lead) min-len)
                                 (return-from are-vector-probe-run-body
                                   (values (- index run) index))))
                             (when (< min-len 8)
                               (let ((m (logxor #xff outside))
                                     (bit-pos 0))
                                 (declare (type (unsigned-byte 32) m) (type fixnum bit-pos))
                                 (loop while (plusp m)
                                       for tz of-type fixnum = (are-mask-ctz m)
                                       do (incf bit-pos tz)
                                          (setf m (ash m (- tz)))
                                          (let* ((inv (logand #xff (lognot m)))
                                                 (ones (if (zerop inv) (- 8 bit-pos) (are-mask-ctz inv))))
                                            (declare (type fixnum ones))
                                            (when (>= ones min-len)
                                              (return-from are-vector-probe-run-body
                                                (values (+ index bit-pos) index)))
                                            (incf bit-pos ones)
                                            (setf m (if (>= ones 8) 0 (ash m (- ones))))))))
                             (setf run (- 8 (integer-length outside)))))
                          (incf index 8)
                       finally (return (values nil index run)))))))))
    (sb-simd-avx:vzeroupper)))

(defmacro %avx2-wide-teddy-lookup (b vlo vhi nibble shift4)
  `(sb-simd-avx2:u8.32-and
    (sb-simd-avx2:u8.32-shuffle ,vlo (sb-simd-avx2:u8.32-and ,b ,nibble))
    (sb-simd-avx2:u8.32-shuffle ,vhi
                                (sb-simd-avx2:u8.32-and
                                 (sb-simd-avx2:u8.32! (sb-simd-avx2:u32.8-shiftr (sb-simd-avx2:u32.8! ,b) ,shift4))
                                 ,nibble))))

(defmacro %avx2-wide-teddy-loop (block-name index end zero chunk-hit)
  (let ((limit2 (gensym "LIMIT2-"))
        (limit1 (gensym "LIMIT1-")))
    `(let ((,limit2 (- ,end 16))
           (,limit1 (- ,end 8)))
       (declare (type fixnum ,limit2 ,limit1))
       (loop while (<= ,index ,limit2)
             for h0 = (,chunk-hit ,index)
             for h1 = (,chunk-hit (the fixnum (+ ,index 8)))
             for combined of-type (unsigned-byte 32) =
                                                     (sb-simd-avx2:u32.8-movemask
                                                      (sb-simd-avx2:u32.8= (sb-simd-avx2:u32.8-or h0 h1) ,zero))
             when (/= combined #xff)
               do (let ((m0 (logxor #xff (sb-simd-avx2:u32.8-movemask (sb-simd-avx2:u32.8= h0 ,zero)))))
                    (declare (type (unsigned-byte 32) m0))
                    (when (plusp m0)
                      (return-from ,block-name
                        (values (the fixnum (+ ,index (are-mask-ctz m0))) ,index))))
                  (let ((m1 (logxor #xff (sb-simd-avx2:u32.8-movemask (sb-simd-avx2:u32.8= h1 ,zero)))))
                    (declare (type (unsigned-byte 32) m1))
                    (return-from ,block-name
                      (values (the fixnum (+ (the fixnum (+ ,index 8)) (are-mask-ctz m1)))
                              (the fixnum (+ ,index 8)))))
             do (incf ,index 16))
       (loop while (<= ,index ,limit1)
             for h = (,chunk-hit ,index)
             for mask of-type (unsigned-byte 32) =
                                                 (logxor #xff (sb-simd-avx2:u32.8-movemask (sb-simd-avx2:u32.8= h ,zero)))
             when (plusp mask)
               return (values (the fixnum (+ ,index (are-mask-ctz mask))) ,index)
             do (incf ,index 8)
             finally (return (values nil ,index))))))

(defun are-vector-probe-wide-teddy2 (text start end lo0 hi0 lo1 hi1)
  "Return the first offset in [START, END) matching a 2-char Teddy nibble-LUT on low bytes
of (SIMPLE-ARRAY CHARACTER (*)). The caller checks 0 <= START <= END <= (1- (LENGTH TEXT))."
  (declare (type (simple-array character (*)) text) (type fixnum start end)
           (type (simple-array (unsigned-byte 8) (32)) lo0 hi0 lo1 hi1))
  (let ((tbl *are-byte-broadcast-table*)
        (u32-4 *are-u32-4-table*)
        (lowbyte *are-u32-lowbyte-table*))
    (multiple-value-prog1
        (block are-vector-probe-wide-teddy2-body
          (sb-sys:with-pinned-objects (text lo0 hi0 lo1 hi1 tbl u32-4 lowbyte)
            (let* ((data (sb-sys:vector-sap text))
                   (tsap (sb-sys:vector-sap tbl))
                   (vlo0 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo0) 0))
                   (vhi0 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi0) 0))
                   (vlo1 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo1) 0))
                   (vhi1 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi1) 0))
                   (shift4 (sb-simd-avx2:u32.8-sap-ref (sb-sys:vector-sap u32-4) 0))
                   (lmask (sb-simd-avx2:u32.8-sap-ref (sb-sys:vector-sap lowbyte) 0))
                   (nibble (are-u8-vec tsap #x0f))
                   (zero (sb-simd-avx2:u32.8! (are-u8-vec tsap 0)))
                   (index start))
              (declare (type fixnum index) (optimize (speed 3) (safety 0)))
              (flet ((chunk-hit (pos)
                       (declare (type fixnum pos))
                       (let* ((boff (the fixnum (ash pos 2)))
                              (b0 (sb-simd-avx2:u8.32-sap-ref data boff))
                              (b1 (sb-simd-avx2:u8.32-sap-ref data (the fixnum (+ boff 4))))
                              (m0 (%avx2-wide-teddy-lookup b0 vlo0 vhi0 nibble shift4))
                              (m1 (%avx2-wide-teddy-lookup b1 vlo1 vhi1 nibble shift4)))
                         (sb-simd-avx2:u32.8-and (sb-simd-avx2:u32.8! (sb-simd-avx2:u8.32-and m0 m1)) lmask))))
                (declare (inline chunk-hit) (ignorable #'chunk-hit))
                (%avx2-wide-teddy-loop are-vector-probe-wide-teddy2-body index end zero chunk-hit)))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-probe-char (text start end code)
  "Return the first offset in [START, END) where (CHAR-CODE (CHAR TEXT i)) = CODE, or NIL.
Use AVX2 for long spans and SWAR for short base strings. Base strings use an
overlapping final load where possible. Wide strings finish with a scalar tail."
  ;; The caller checks 0 <= START <= END <= (LENGTH TEXT) before the
  ;; unchecked vector and word loads below.
  (declare (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 32) code)
           (optimize (speed 3) (safety 0)))
  (etypecase text
    (simple-base-string
     (when (>= code 256) (return-from are-vector-probe-char nil))
     (let ((index start)
           (span (- end start)))
       (declare (type fixnum index span))
       (cond
         ((>= span 32)
          (let ((tbl (load-time-value *are-byte-broadcast-table* t)))
            (declare (type (simple-array (signed-byte 8) (*)) tbl))
            (let ((found
                    (prog1
                        (block probe-avx2
                          (sb-sys:with-pinned-objects (text tbl)
                            (let* ((data (sb-sys:vector-sap text))
                                   (v0 (are-s8-vec (sb-sys:vector-sap tbl) code)))
                              (if (>= span 128)
                                  (let* ((ptr (sb-sys:sap+ data start))
                                         (end-ptr (sb-sys:sap+ data end))
                                         (limit4 (sb-sys:sap+ end-ptr -128))
                                         (limit1 (sb-sys:sap+ end-ptr -32)))
                                    (let ((m (sb-simd-avx2:u8.32-movemask
                                              (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref ptr 0) v0))))
                                      (declare (type (unsigned-byte 32) m))
                                      (when (plusp m)
                                        (return-from probe-avx2 (the fixnum (+ start (are-mask-ctz m))))))
                                    (setf ptr (sb-sys:int-sap (logand (+ (sb-sys:sap-int ptr) 32) (lognot 31))))
                                    (loop while (sb-sys:sap<= ptr limit4)
                                          for c0 = (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref ptr 0) v0)
                                          for c1 = (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref ptr 32) v0)
                                          for c2 = (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref ptr 64) v0)
                                          for c3 = (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref ptr 96) v0)
                                          when (plusp (sb-simd-avx2:u8.32-movemask
                                                       (sb-simd-avx2:u8.32-or (sb-simd-avx2:u8.32-or c0 c1)
                                                                              (sb-simd-avx2:u8.32-or c2 c3))))
                                            do (let ((base (the fixnum (sb-sys:sap- ptr data))))
                                                 (let ((b0 (sb-simd-avx2:u8.32-movemask c0)))
                                                   (declare (type (unsigned-byte 32) b0))
                                                   (when (plusp b0) (return-from probe-avx2 (the fixnum (+ base (are-mask-ctz b0))))))
                                                 (let ((b1 (sb-simd-avx2:u8.32-movemask c1)))
                                                   (declare (type (unsigned-byte 32) b1))
                                                   (when (plusp b1) (return-from probe-avx2 (the fixnum (+ base 32 (are-mask-ctz b1))))))
                                                 (let ((b2 (sb-simd-avx2:u8.32-movemask c2)))
                                                   (declare (type (unsigned-byte 32) b2))
                                                   (when (plusp b2) (return-from probe-avx2 (the fixnum (+ base 64 (are-mask-ctz b2))))))
                                                 (let ((b3 (sb-simd-avx2:u8.32-movemask c3)))
                                                   (declare (type (unsigned-byte 32) b3))
                                                   (return-from probe-avx2 (the fixnum (+ base 96 (are-mask-ctz b3))))))
                                          do (setf ptr (sb-sys:sap+ ptr 128)))
                                    (loop while (sb-sys:sap<= ptr limit1)
                                          for m of-type (unsigned-byte 32) =
                                                                           (sb-simd-avx2:u8.32-movemask
                                                                            (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref ptr 0) v0))
                                          when (plusp m)
                                            do (return-from probe-avx2
                                                 (the fixnum (+ (the fixnum (sb-sys:sap- ptr data)) (are-mask-ctz m))))
                                          do (setf ptr (sb-sys:sap+ ptr 32)))
                                    (let ((tail (the fixnum (sb-sys:sap- ptr data))))
                                      (when (< tail end)
                                        (let ((m (ash (sb-simd-avx2:u8.32-movemask
                                                       (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref limit1 0) v0))
                                                      (the (integer -31 -1) (- (the fixnum (- end 32)) tail)))))
                                          (declare (type (unsigned-byte 32) m))
                                          (when (plusp m)
                                            (return-from probe-avx2 (the fixnum (+ tail (are-mask-ctz m)))))))))
                                  (let ((limit1 (- end 32)))
                                    (declare (type fixnum limit1))
                                    (loop while (<= index limit1)
                                          for m of-type (unsigned-byte 32) =
                                                                           (sb-simd-avx2:u8.32-movemask
                                                                            (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref data index) v0))
                                          when (plusp m)
                                            do (return-from probe-avx2 (the fixnum (+ index (are-mask-ctz m))))
                                          do (incf index 32))
                                    (when (< index end)
                                      (let ((m (ash (sb-simd-avx2:u8.32-movemask
                                                     (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref data limit1) v0))
                                                    (the (integer -31 -1) (- limit1 index)))))
                                        (declare (type (unsigned-byte 32) m))
                                        (when (plusp m)
                                          (return-from probe-avx2 (the fixnum (+ index (are-mask-ctz m)))))))))))
                          nil)
                      (sb-simd-avx:vzeroupper))))
              (return-from are-vector-probe-char found))))
         ((>= span 16)
          (let ((tbl (load-time-value *are-byte-broadcast-table* t)))
            (declare (type (simple-array (signed-byte 8) (*)) tbl))
            (sb-sys:with-pinned-objects (text tbl)
              (let* ((data (sb-sys:vector-sap text))
                     (v0 (sb-simd-avx:s8.16-sap-ref (sb-sys:vector-sap tbl) (ash code 5)))
                     (m0 (sb-simd-avx:u8.16-movemask
                          (sb-simd-avx:s8.16= (sb-simd-avx:s8.16-sap-ref data start) v0))))
                (declare (type (unsigned-byte 32) m0))
                (when (plusp m0)
                  (return-from are-vector-probe-char (the fixnum (+ start (are-mask-ctz m0)))))
                (when (> span 16)
                  (let* ((limit1 (- end 16))
                         (tail (+ start 16))
                         (m1 (ash (sb-simd-avx:u8.16-movemask
                                   (sb-simd-avx:s8.16= (sb-simd-avx:s8.16-sap-ref data limit1) v0))
                                  (the (integer -15 -1) (- limit1 tail)))))
                    (declare (type fixnum limit1 tail) (type (unsigned-byte 32) m1))
                    (when (plusp m1)
                      (return-from are-vector-probe-char (the fixnum (+ tail (are-mask-ctz m1))))))))))
          (return-from are-vector-probe-char nil))
         ((>= span 8)
          (do-swar-byte-masks (base mask text start end (swar-broadcast code))
            (return-from are-vector-probe-char
              (the fixnum (+ base (swar-first-lane mask)))))
          (return-from are-vector-probe-char nil)))
       (loop for p of-type fixnum from index below end
             when (= (char-code (char text p)) code)
               return p)))
    ((simple-array character (*))
     (let ((index start))
       (declare (type fixnum index))
       (when (<= index (- end 8))
         (let ((found
                 (prog1
                     (block probe-wide-avx2
                       (let ((buf (make-array 4 :element-type '(unsigned-byte 64))))
                         (declare (dynamic-extent buf))
                         (are-fill-s32-slot buf 0 code)
                         (sb-sys:with-pinned-objects (text buf)
                           (let* ((data (sb-sys:vector-sap text))
                                  (v0 (sb-simd-avx2:s32.8-sap-ref (sb-sys:vector-sap buf) 0))
                                  (ptr (sb-sys:sap+ data (the fixnum (ash start 2))))
                                  (end-ptr (sb-sys:sap+ data (the fixnum (ash end 2))))
                                  (limit1 (sb-sys:sap+ end-ptr -32)))
                             (let ((m (sb-simd-avx2:u32.8-movemask
                                       (sb-simd-avx2:s32.8= (sb-simd-avx2:s32.8-sap-ref ptr 0) v0))))
                               (declare (type (unsigned-byte 32) m))
                               (when (plusp m)
                                 (return-from probe-wide-avx2 (the fixnum (+ start (are-mask-ctz m))))))
                             (setf ptr (sb-sys:int-sap (logand (+ (sb-sys:sap-int ptr) 32) (lognot 31))))
                             (when (>= (the fixnum (- end start)) 32)
                               (let ((limit4 (sb-sys:sap+ end-ptr -128)))
                                 (loop while (sb-sys:sap<= ptr limit4)
                                       for m0 = (sb-simd-avx2:s32.8= (sb-simd-avx2:s32.8-sap-ref ptr 0) v0)
                                       for m1 = (sb-simd-avx2:s32.8= (sb-simd-avx2:s32.8-sap-ref ptr 8) v0)
                                       for m2 = (sb-simd-avx2:s32.8= (sb-simd-avx2:s32.8-sap-ref ptr 16) v0)
                                       for m3 = (sb-simd-avx2:s32.8= (sb-simd-avx2:s32.8-sap-ref ptr 24) v0)
                                       when (plusp (sb-simd-avx2:u32.8-movemask
                                                    (sb-simd-avx2:u32.8-or (sb-simd-avx2:u32.8-or m0 m1)
                                                                           (sb-simd-avx2:u32.8-or m2 m3))))
                                         do (let ((base (ash (the fixnum (sb-sys:sap- ptr data)) -2)))
                                              (let ((b0 (sb-simd-avx2:u32.8-movemask m0)))
                                                (when (plusp b0) (return-from probe-wide-avx2 (the fixnum (+ base (are-mask-ctz b0))))))
                                              (let ((b1 (sb-simd-avx2:u32.8-movemask m1)))
                                                (when (plusp b1) (return-from probe-wide-avx2 (the fixnum (+ base 8 (are-mask-ctz b1))))))
                                              (let ((b2 (sb-simd-avx2:u32.8-movemask m2)))
                                                (when (plusp b2) (return-from probe-wide-avx2 (the fixnum (+ base 16 (are-mask-ctz b2))))))
                                              (let ((b3 (sb-simd-avx2:u32.8-movemask m3)))
                                                (return-from probe-wide-avx2 (the fixnum (+ base 24 (are-mask-ctz b3))))))
                                       do (setf ptr (sb-sys:sap+ ptr 128)))))
                             (loop while (sb-sys:sap<= ptr limit1)
                                   for m of-type (unsigned-byte 32) =
                                                                    (sb-simd-avx2:u32.8-movemask
                                                                     (sb-simd-avx2:s32.8= (sb-simd-avx2:s32.8-sap-ref ptr 0) v0))
                                   when (plusp m)
                                     do (return-from probe-wide-avx2
                                          (the fixnum (+ (ash (the fixnum (sb-sys:sap- ptr data)) -2) (are-mask-ctz m))))
                                   do (setf ptr (sb-sys:sap+ ptr 32)))
                             (setf index (ash (the fixnum (sb-sys:sap- ptr data)) -2)))))
                       nil)
                   (sb-simd-avx:vzeroupper))))
           (when found (return-from are-vector-probe-char found))))
       (loop for p of-type fixnum from index below end
             when (= (char-code (char text p)) code)
               return p)))))

(defun are-vector-probe-wide-teddy3 (text start end lo0 hi0 lo1 hi1 lo2 hi2)
  "Return the first offset in [START, END) matching a 3-char Teddy nibble-LUT on low bytes
of (SIMPLE-ARRAY CHARACTER (*)). The caller checks 0 <= START <= END <= (- (LENGTH TEXT) 2)."
  (declare (type (simple-array character (*)) text) (type fixnum start end)
           (type (simple-array (unsigned-byte 8) (32)) lo0 hi0 lo1 hi1 lo2 hi2))
  (let ((tbl *are-byte-broadcast-table*)
        (u32-4 *are-u32-4-table*)
        (lowbyte *are-u32-lowbyte-table*))
    (multiple-value-prog1
        (block are-vector-probe-wide-teddy3-body
          (sb-sys:with-pinned-objects (text lo0 hi0 lo1 hi1 lo2 hi2 tbl u32-4 lowbyte)
            (let* ((data (sb-sys:vector-sap text))
                   (tsap (sb-sys:vector-sap tbl))
                   (vlo0 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo0) 0))
                   (vhi0 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi0) 0))
                   (vlo1 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo1) 0))
                   (vhi1 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi1) 0))
                   (vlo2 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo2) 0))
                   (vhi2 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi2) 0))
                   (shift4 (sb-simd-avx2:u32.8-sap-ref (sb-sys:vector-sap u32-4) 0))
                   (lmask (sb-simd-avx2:u32.8-sap-ref (sb-sys:vector-sap lowbyte) 0))
                   (nibble (are-u8-vec tsap #x0f))
                   (zero (sb-simd-avx2:u32.8! (are-u8-vec tsap 0)))
                   (index start))
              (declare (type fixnum index) (optimize (speed 3) (safety 0)))
              (flet ((chunk-hit (pos)
                       (declare (type fixnum pos))
                       (let* ((boff (the fixnum (ash pos 2)))
                              (b0 (sb-simd-avx2:u8.32-sap-ref data boff))
                              (b1 (sb-simd-avx2:u8.32-sap-ref data (the fixnum (+ boff 4))))
                              (b2 (sb-simd-avx2:u8.32-sap-ref data (the fixnum (+ boff 8))))
                              (m0 (%avx2-wide-teddy-lookup b0 vlo0 vhi0 nibble shift4))
                              (m1 (%avx2-wide-teddy-lookup b1 vlo1 vhi1 nibble shift4))
                              (m2 (%avx2-wide-teddy-lookup b2 vlo2 vhi2 nibble shift4)))
                         (sb-simd-avx2:u32.8-and
                          (sb-simd-avx2:u32.8! (sb-simd-avx2:u8.32-and (sb-simd-avx2:u8.32-and m0 m1) m2))
                          lmask))))
                (declare (inline chunk-hit) (ignorable #'chunk-hit))
                (%avx2-wide-teddy-loop are-vector-probe-wide-teddy3-body index end zero chunk-hit)))))
      (sb-simd-avx:vzeroupper))))

(defun are-vector-collect-char (text start end code offsets limit)
  ;; Store ordered offsets in [START, END), returning NIL if more than LIMIT
  ;; are found.  The caller supplies valid bounds and room for LIMIT offsets.
  ;; Uses AVX2 for >= 32 bytes and delegates shorter spans to 64-bit SWAR
  ;; without incurring vzeroupper.
  (declare (type simple-base-string text)
           (type (simple-array fixnum (*)) offsets)
           (type (unsigned-byte 8) code)
           (type fixnum start end limit)
           (optimize (speed 3) (safety 0)))
  (when (< (- end start) 32)
    (return-from are-vector-collect-char
      (are-swar-collect-char text start end code offsets limit)))
  (let ((table *are-byte-broadcast-table*)
        (index start)
        (count 0))
    (declare (type fixnum index count))
    (prog1
        (block collect-avx2
          (sb-sys:with-pinned-objects (text table)
            (let* ((data (sb-sys:vector-sap text))
                   (byte (are-s8-vec (sb-sys:vector-sap table) code))
                   (last (- end 32)))
              (declare (type fixnum last))
              (flet ((mask-at (base)
                       (declare (type fixnum base))
                       (sb-simd-avx2:u8.32-movemask
                        (sb-simd-avx2:s8.32= (sb-simd-avx2:s8.32-sap-ref data base) byte)))
                     (collect-mask (mask)
                       (declare (type (unsigned-byte 32) mask))
                       (let ((next (+ count (logcount mask))))
                         (declare (type fixnum next))
                         (when (> next limit) (return-from collect-avx2 nil))
                         (loop while (< count next)
                               do (setf (aref offsets count) (the fixnum (+ index (are-mask-ctz mask)))
                                        mask (logand mask (1- mask)))
                                  (incf count)))))
                (declare (inline mask-at collect-mask))
                (loop while (<= index last)
                      do (collect-mask (mask-at index))
                         (incf index 32))
                (when (< index end)
                  (collect-mask (ash (mask-at last) (the (integer -31 -1) (- last index))))))))
          count)
      (sb-simd-avx:vzeroupper))))

(defun are-avx2-supported-p ()
  ;; SBCL's runtime flag includes OS support for saving XMM/YMM state.
  (let ((address (sb-sys:find-foreign-symbol-address "avx2_supported")))
    (and address (plusp (sb-sys:sap-ref-32 (sb-sys:int-sap address) 0)))))

(defun are-install-vector-probe ()
  (let ((supported (are-avx2-supported-p)))
    (setf *are-vector-probe* (when supported #'are-vector-probe)
          *are-vector-probe-fixed-ranges* (when supported #'are-vector-probe-fixed-ranges)
          *are-vector-match-fixed-prefix* (when supported #'are-vector-match-fixed-prefix)
          *are-vector-probe-literals* (when supported #'are-vector-probe-literals)
          *are-vector-probe-pair* (when supported #'are-vector-probe-pair)
          *are-vector-probe-short-pair* (when supported #'are-vector-probe-short-pair)
          *are-vector-probe-short-literal* (when supported #'are-vector-probe-short-literal)
          *are-vector-probe-bytes8* (when supported #'are-vector-probe-bytes8)
          *are-vector-probe-two-triples* (when supported #'are-vector-probe-two-triples)
          *are-vector-probe-teddy2* (when supported #'are-vector-probe-teddy2)
          *are-vector-probe-short-teddy2* (when supported #'are-vector-probe-short-teddy2)
          *are-vector-probe-teddy3* (when supported #'are-vector-probe-teddy3)
          *are-vector-probe-short-teddy3* (when supported #'are-vector-probe-short-teddy3)
          *are-vector-probe-range-lit* (when supported #'are-vector-probe-range-lit)
          *are-vector-probe-req-pair-range* (when supported #'are-vector-probe-req-pair-range)
          *are-vector-probe-chars8* (when supported #'are-vector-probe-chars8)
          *are-vector-probe-run* (when supported #'are-vector-probe-run)
          *are-vector-probe-wide-teddy2* (when supported #'are-vector-probe-wide-teddy2)
          *are-vector-probe-wide-teddy3* (when supported #'are-vector-probe-wide-teddy3)
          *are-vector-probe-char* (when supported #'are-vector-probe-char)
          *are-vector-collect-char* (when supported #'are-vector-collect-char))))

(are-install-vector-probe)
;; Recheck the runtime flag if an image is started on another CPU.
(pushnew 'are-install-vector-probe sb-ext:*init-hooks*)
