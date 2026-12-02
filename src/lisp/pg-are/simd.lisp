(in-package #:pg-are)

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
                              do (let ((m0 ,(hit-mask 'o0)))
                                   (declare (type (unsigned-byte 32) m0))
                                   (when (plusp m0)
                                     (return-from are-vector-probe
                                       (values (+ index (1- (integer-length (logand m0 (- m0)))))
                                               index))))
                                 (let ((m1 ,(hit-mask 'o1)))
                                   (declare (type (unsigned-byte 32) m1))
                                   (when (plusp m1)
                                     (return-from are-vector-probe
                                       (values (+ index ,lanes (1- (integer-length (logand m1 (- m1)))))
                                               (+ index ,lanes)))))
                                 (let ((m2 ,(hit-mask 'o2)))
                                   (declare (type (unsigned-byte 32) m2))
                                   (when (plusp m2)
                                     (return-from are-vector-probe
                                       (values (+ index ,(* 2 lanes) (1- (integer-length (logand m2 (- m2)))))
                                               (+ index ,(* 2 lanes))))))
                                 (let ((m3 ,(hit-mask 'o3)))
                                   (declare (type (unsigned-byte 32) m3))
                                   (return-from are-vector-probe
                                     (values (+ index ,(* 3 lanes) (1- (integer-length (logand m3 (- m3)))))
                                             (+ index ,(* 3 lanes)))))
                            do (incf index ,stride))
                      (loop while (<= index limit1)
                            for block = ,(load-at 'index)
                            for outside of-type (unsigned-byte 32) =
                                                                   (,movemask (,or-mask (,greater-than lower block)
                                                                                        (,greater-than block upper)))
                            for mask of-type (unsigned-byte 32) =
                            ,(if outside-lit 'outside `(logxor ,full-mask outside))
                            when (plusp mask)
                              return (values (+ index (1- (integer-length (logand mask (- mask)))))
                                             index)
                            do (incf index ,lanes)
                            finally (return (values nil index)))))))
             (scan (lanes sap-ref lower-init upper-init greater-than or-mask and-mask movemask
                    &optional transform-op transform-arg)
               `(if outside-p
                    (scan-loop ,lanes ,sap-ref ,lower-init ,upper-init ,greater-than ,or-mask ,and-mask ,movemask
                               t ,transform-op ,transform-arg)
                    (scan-loop ,lanes ,sap-ref ,lower-init ,upper-init ,greater-than ,or-mask ,and-mask ,movemask
                               nil ,transform-op ,transform-arg))))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (declare (ignorable data))
        (etypecase text
          (simple-base-string
           (cond
             (fold-ascii-p
              (let ((bit (sb-simd-avx2:s8.32-broadcast 32)))
                (scan 32 sb-simd-avx2:s8.32-sap-ref
                      (sb-simd-avx2:s8.32-broadcast low) (sb-simd-avx2:s8.32-broadcast high)
                      sb-simd-avx2:s8.32> sb-simd-avx2:u8.32-or sb-simd-avx2:u8.32-and
                      sb-simd-avx2:u8.32-movemask
                      sb-simd-avx2:s8.32-or bit)))
             ((<= high 127)
              (scan 32 sb-simd-avx2:s8.32-sap-ref
                    (sb-simd-avx2:s8.32-broadcast low) (sb-simd-avx2:s8.32-broadcast high)
                    sb-simd-avx2:s8.32> sb-simd-avx2:u8.32-or sb-simd-avx2:u8.32-and
                    sb-simd-avx2:u8.32-movemask))
             (t
              (let ((bias (sb-simd-avx2:s8.32-broadcast -128)))
                (scan 32 sb-simd-avx2:s8.32-sap-ref
                      (sb-simd-avx2:s8.32-broadcast (- low 128))
                      (sb-simd-avx2:s8.32-broadcast (- high 128))
                      sb-simd-avx2:s8.32> sb-simd-avx2:u8.32-or sb-simd-avx2:u8.32-and
                      sb-simd-avx2:u8.32-movemask
                      sb-simd-avx2:s8.32-xor bias)))))
          ((simple-array character (*))
           (if fold-ascii-p
               (let ((bit (sb-simd-avx2:s32.8-broadcast 32)))
                 (scan 8 sb-simd-avx2:s32.8-sap-ref
                       (sb-simd-avx2:s32.8-broadcast low) (sb-simd-avx2:s32.8-broadcast high)
                       sb-simd-avx2:s32.8> sb-simd-avx2:u32.8-or sb-simd-avx2:u32.8-and
                       sb-simd-avx2:u32.8-movemask
                       sb-simd-avx2:s32.8-or bit))
               (scan 8 sb-simd-avx2:s32.8-sap-ref
                     (sb-simd-avx2:s32.8-broadcast low) (sb-simd-avx2:s32.8-broadcast high)
                     sb-simd-avx2:s32.8> sb-simd-avx2:u32.8-or sb-simd-avx2:u32.8-and
                     sb-simd-avx2:u32.8-movemask))))))))

(defun are-vector-probe-literals (text start end c0 c1 c2 c3)
  "Return the first offset matching any of C0..C3, or NIL and the first unscanned offset.
The caller checks 0 <= START <= END <= (LENGTH TEXT), C0..C3 < 256 for
SIMPLE-BASE-STRING, and C0..C3 <= #x7fffffff for (SIMPLE-ARRAY CHARACTER (*))."
  (declare (ignorable start end c0 c1 c2 c3)
           (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 32) c0 c1 c2 c3))
  (macrolet ((scan (lanes load broadcast eq-op or-op movemask convert)
               `(let ((v0 (,broadcast (,convert c0)))
                      (v1 (,broadcast (,convert c1)))
                      (v2 (,broadcast (,convert c2)))
                      (v3 (,broadcast (,convert c3))))
                  (declare (optimize (speed 3) (safety 0)))
                  (loop for index of-type fixnum from start by ,lanes
                        while (<= index (- end ,lanes))
                        for block = ,load
                        for mask of-type (unsigned-byte 32) =
                                                            (,movemask (,or-op (,or-op (,eq-op block v0) (,eq-op block v1))
                                                                               (,or-op (,eq-op block v2) (,eq-op block v3))))
                        when (plusp mask)
                          return (values (+ index (1- (integer-length (logand mask (- mask)))))
                                         index)
                        finally (return (values nil index))))))
    (flet ((to-s8 (c) (if (>= c 128) (- c 256) c))
           (to-s32 (c) c))
      (declare (inline to-s8 to-s32) (ignorable #'to-s8 #'to-s32))
      (sb-sys:with-pinned-objects (text)
        (let ((data (sb-sys:vector-sap text)))
          (etypecase text
            (simple-base-string
             (scan 32 (sb-simd-avx2:s8.32-sap-ref data index)
                   sb-simd-avx2:s8.32-broadcast sb-simd-avx2:s8.32=
                   sb-simd-avx2:u8.32-or sb-simd-avx2:u8.32-movemask to-s8))
            ((simple-array character (*))
             (scan 8 (sb-simd-avx2:s32.8-sap-ref data index)
                   sb-simd-avx2:s32.8-broadcast sb-simd-avx2:s32.8=
                   sb-simd-avx2:u32.8-or sb-simd-avx2:u32.8-movemask to-s32))))))))

(defun are-vector-probe-pair (text start end c0 c1 delta fold0 fold1)
  "Return the first offset in [START, END) where TEXT[i] matches C0 and TEXT[i+DELTA] matches C1,
or NIL and the first unscanned offset.
The caller checks 0 <= START <= END <= (- (LENGTH TEXT) DELTA), DELTA >= 1,
C0/C1 < 256 for SIMPLE-BASE-STRING, C0/C1 <= #x7fffffff for (SIMPLE-ARRAY CHARACTER (*)),
and 97 <= C <= 122 whenever FOLD0/FOLD1 is true."
  (declare (ignorable start end c0 c1 delta fold0 fold1)
           (type simple-string text) (type fixnum start end delta)
           (type (unsigned-byte 32) c0 c1))
  (macrolet ((scan (lanes sap-ref broadcast eq-op and-op or-op movemask convert folded-p)
               `(let ((v0 (,broadcast (,convert c0)))
                      (v1 (,broadcast (,convert c1)))
                      ,@(when folded-p
                          `((m0 (,broadcast (if fold0 32 0)))
                            (m1 (,broadcast (if fold1 32 0))))))
                  (declare (optimize (speed 3) (safety 0)))
                  (loop for index of-type fixnum from start by ,lanes
                        while (<= index (- end ,lanes))
                        for raw0 = (,sap-ref data index)
                        for raw1 = (,sap-ref data (the fixnum (+ index delta)))
                        for b0 = ,(if folded-p `(,or-op raw0 m0) 'raw0)
                        for b1 = ,(if folded-p `(,or-op raw1 m1) 'raw1)
                        for mask of-type (unsigned-byte 32) =
                                                            (,movemask (,and-op (,eq-op b0 v0) (,eq-op b1 v1)))
                        when (plusp mask)
                          return (values (+ index (1- (integer-length (logand mask (- mask)))))
                                         index)
                        finally (return (values nil index))))))
    (flet ((to-s8 (c) (if (>= c 128) (- c 256) c))
           (to-s32 (c) c))
      (declare (inline to-s8 to-s32) (ignorable #'to-s8 #'to-s32))
      (sb-sys:with-pinned-objects (text)
        (let ((data (sb-sys:vector-sap text)))
          (declare (ignorable data))
          (etypecase text
            (simple-base-string
             (if (or fold0 fold1)
                 (scan 32 sb-simd-avx2:s8.32-sap-ref
                       sb-simd-avx2:s8.32-broadcast sb-simd-avx2:s8.32=
                       sb-simd-avx2:u8.32-and sb-simd-avx2:s8.32-or
                       sb-simd-avx2:u8.32-movemask to-s8 t)
                 (scan 32 sb-simd-avx2:s8.32-sap-ref
                       sb-simd-avx2:s8.32-broadcast sb-simd-avx2:s8.32=
                       sb-simd-avx2:u8.32-and sb-simd-avx2:s8.32-or
                       sb-simd-avx2:u8.32-movemask to-s8 nil)))
            ((simple-array character (*))
             (if (or fold0 fold1)
                 (scan 8 sb-simd-avx2:s32.8-sap-ref
                       sb-simd-avx2:s32.8-broadcast sb-simd-avx2:s32.8=
                       sb-simd-avx2:u32.8-and sb-simd-avx2:s32.8-or
                       sb-simd-avx2:u32.8-movemask to-s32 t)
                 (scan 8 sb-simd-avx2:s32.8-sap-ref
                       sb-simd-avx2:s32.8-broadcast sb-simd-avx2:s32.8=
                       sb-simd-avx2:u32.8-and sb-simd-avx2:s32.8-or
                       sb-simd-avx2:u32.8-movemask to-s32 nil)))))))))

(defun are-vector-probe-bytes8 (text start end b0 b1 b2 b3 b4 b5 b6 b7)
  "Return the first offset in [START, END) matching any of 8 bytes B0..B7 in a SIMPLE-BASE-STRING.
The caller checks 0 <= START <= END <= (LENGTH TEXT) and 0 <= B0..B7 < 256."
  (declare (type simple-base-string text) (type fixnum start end)
           (type (unsigned-byte 8) b0 b1 b2 b3 b4 b5 b6 b7))
  (flet ((to-s8 (c) (if (>= c 128) (- c 256) c)))
    (declare (inline to-s8))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text))
            (v0 (sb-simd-avx2:s8.32-broadcast (to-s8 b0)))
            (v1 (sb-simd-avx2:s8.32-broadcast (to-s8 b1)))
            (v2 (sb-simd-avx2:s8.32-broadcast (to-s8 b2)))
            (v3 (sb-simd-avx2:s8.32-broadcast (to-s8 b3)))
            (v4 (sb-simd-avx2:s8.32-broadcast (to-s8 b4)))
            (v5 (sb-simd-avx2:s8.32-broadcast (to-s8 b5)))
            (v6 (sb-simd-avx2:s8.32-broadcast (to-s8 b6)))
            (v7 (sb-simd-avx2:s8.32-broadcast (to-s8 b7)))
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
                return (values (+ index (1- (integer-length (logand mask (- mask)))))
                               index)
              do (incf index 32)
              finally (return (values nil index)))))))

(defun are-vector-probe-two-triples (text start end a0 a1 a2 da b0 b1 b2 db)
  "Return the first offset in [START, END) matching either (A0,A1,A2@+DA) or (B0,B1,B2@+DB).
The caller checks 0 <= START <= END <= (- (LENGTH TEXT) (MAX DA DB)) and DA, DB >= 2."
  (declare (type simple-base-string text) (type fixnum start end da db)
           (type (unsigned-byte 8) a0 a1 a2 b0 b1 b2))
  (flet ((to-s8 (c) (if (>= c 128) (- c 256) c)))
    (declare (inline to-s8))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text))
            (va0 (sb-simd-avx2:s8.32-broadcast (to-s8 a0)))
            (va1 (sb-simd-avx2:s8.32-broadcast (to-s8 a1)))
            (va2 (sb-simd-avx2:s8.32-broadcast (to-s8 a2)))
            (vb0 (sb-simd-avx2:s8.32-broadcast (to-s8 b0)))
            (vb1 (sb-simd-avx2:s8.32-broadcast (to-s8 b1)))
            (vb2 (sb-simd-avx2:s8.32-broadcast (to-s8 b2)))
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
                return (values (+ index (1- (integer-length (logand mask (- mask)))))
                               index)
              do (incf index 32)
              finally (return (values nil index)))))))

(defun are-vector-probe-teddy2 (text start end lo0 hi0 lo1 hi1)
  "Return the first offset in [START, END) matching a 2-byte Teddy nibble-LUT in SIMPLE-BASE-STRING.
The caller checks 0 <= START <= END <= (1- (LENGTH TEXT))."
  (declare (type simple-base-string text) (type fixnum start end)
           (type (simple-array (unsigned-byte 8) (32)) lo0 hi0 lo1 hi1))
  (sb-sys:with-pinned-objects (text lo0 hi0 lo1 hi1)
    (let ((data (sb-sys:vector-sap text))
          (vlo0 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo0) 0))
          (vhi0 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi0) 0))
          (vlo1 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap lo1) 0))
          (vhi1 (sb-simd-avx2:u8.32-sap-ref (sb-sys:vector-sap hi1) 0))
          (shift4 (sb-simd-avx2:u32.8-broadcast 4))
          (nibble (sb-simd-avx2:u8.32-broadcast #x0f))
          (zero (sb-simd-avx2:u8.32-broadcast 0))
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
                         (values (+ index (1- (integer-length (logand m0 (- m0))))) index))))
                   (let ((m1 (logxor #xffffffff
                                     (sb-simd-avx2:u8.32-movemask (sb-simd-avx2:u8.32= h1 zero)))))
                     (declare (type (unsigned-byte 32) m1))
                     (return-from are-vector-probe-teddy2
                       (values (+ index 32 (1- (integer-length (logand m1 (- m1)))))
                               (+ index 32))))
              do (incf index 64))
        (loop while (<= index limit1)
              for h = (chunk-hit index)
              for mask of-type (unsigned-byte 32) =
                                                  (logxor #xffffffff (sb-simd-avx2:u8.32-movemask (sb-simd-avx2:u8.32= h zero)))
              when (plusp mask)
                return (values (+ index (1- (integer-length (logand mask (- mask))))) index)
              do (incf index 32)
              finally (return (values nil index)))))))

(defun are-vector-probe-range-lit (text start end low high lit-code)
  "Return the first offset i in [START, END) where TEXT[i] in [LOW, HIGH] and TEXT[i+1] = LIT-CODE.
The caller checks 0 <= START <= END <= (1- (LENGTH TEXT)) and 0 <= LOW <= HIGH <= 127, 0 <= LIT-CODE <= 127."
  (declare (type simple-base-string text) (type fixnum start end)
           (type (integer 0 127) low high lit-code)
           (optimize (speed 3) (safety 0)))
  (sb-sys:with-pinned-objects (text)
    (let ((data (sb-sys:vector-sap text))
          (vlow (sb-simd-avx2:s8.32-broadcast low))
          (vhigh (sb-simd-avx2:s8.32-broadcast high))
          (vlit (sb-simd-avx2:s8.32-broadcast lit-code))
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
                       (return-from are-vector-probe-range-lit
                         (values (+ index (1- (integer-length (logand m0 (- m0))))) index))))
                   (let ((m1 (sb-simd-avx2:u8.32-movemask h1)))
                     (declare (type (unsigned-byte 32) m1))
                     (return-from are-vector-probe-range-lit
                       (values (+ index 32 (1- (integer-length (logand m1 (- m1)))))
                               (+ index 32))))
              do (incf index 64))
        (loop while (<= index limit1)
              for mask of-type (unsigned-byte 32) = (sb-simd-avx2:u8.32-movemask (chunk-hit index))
              when (plusp mask)
                return (values (+ index (1- (integer-length (logand mask (- mask))))) index)
              do (incf index 32)
              finally (return (values nil index)))))))

(defun are-install-vector-probe ()
  ;; SBCL's runtime flag includes OS support for saving XMM/YMM state.
  (let* ((address (sb-sys:find-foreign-symbol-address "avx2_supported"))
         (supported (and address (plusp (sb-sys:sap-ref-32 (sb-sys:int-sap address) 0)))))
    (setf *are-vector-probe* (when supported #'are-vector-probe)
          *are-vector-probe-literals* (when supported #'are-vector-probe-literals)
          *are-vector-probe-pair* (when supported #'are-vector-probe-pair)
          *are-vector-probe-bytes8* (when supported #'are-vector-probe-bytes8)
          *are-vector-probe-two-triples* (when supported #'are-vector-probe-two-triples)
          *are-vector-probe-teddy2* (when supported #'are-vector-probe-teddy2)
          *are-vector-probe-range-lit* (when supported #'are-vector-probe-range-lit))))

(are-install-vector-probe)
;; Recheck the runtime flag if an image is started on another CPU.
(pushnew 'are-install-vector-probe sb-ext:*init-hooks*)
