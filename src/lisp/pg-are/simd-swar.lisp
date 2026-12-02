;;;; 64-bit SWAR (SIMD Within A Register) probes for pg-are on 64-bit
;;;; little-endian SBCL targets without AVX2 (e.g. ARM64, RISC-V 64, or
;;;; stock SBCL builds without sb-simd).
;;;;
;;;; In SBCL with :sb-unicode, SIMPLE-BASE-STRING stores ASCII bytes in [0, 127]
;;;; (bit 7 is always 0). That invariant lets us test 8 bytes per 64-bit
;;;; SAP-REF-64 load with zero inter-lane carries:
;;;;   - Equality: ((x - 0x0101...) & ~x & 0x8080...) sets bit 7 iff byte == 0.
;;;;   - Range [low, high] subset of [0, 127]:
;;;;       ge-lo = word + (128 - low) * 0x0101...  (bit 7 = 1 iff b >= low)
;;;;       gt-hi = word + (127 - high) * 0x0101... (bit 7 = 1 iff b > high)
;;;;     Max byte sum is 127 + 128 = 255, so neither addition ever carries
;;;;     into the adjacent byte lane.
;;;;   - First matching lane on little-endian: bit 7 of lane k sits at bit
;;;;     (8*k + 7), so (ash (1- (integer-length (logand m (- m)))) -3) yields k.

;;;; 64-bit SWAR (SIMD Within A Register) probes for pg-are on 64-bit
;;;; little-endian SBCL targets without AVX2 (e.g. ARM64, RISC-V 64, or
;;;; stock SBCL builds without sb-simd).
;;;;
;;;; In SBCL with :sb-unicode, SIMPLE-BASE-STRING stores ASCII bytes in [0, 127]
;;;; (bit 7 is always 0). That invariant lets us test 8 bytes per 64-bit
;;;; SAP-REF-64 load with zero inter-lane carries:
;;;;   - Carry-free zero byte test: ~(((x & 0x7f7f...) + 0x7f7f...) | x) & 0x8080...
;;;;     sets bit 7 iff byte == 0 (safe for any byte in [0, 255], never borrows).
;;;;   - Range [low, high] subset of [0, 127]:
;;;;       ge-lo = word + (128 - low) * 0x0101...  (bit 7 = 1 iff b >= low)
;;;;       gt-hi = word + (127 - high) * 0x0101... (bit 7 = 1 iff b > high)
;;;;     Max byte sum is 127 + 128 = 255, so neither addition ever carries
;;;;     into the adjacent byte lane.
;;;;   - First matching lane on little-endian: bit 7 of lane k sits at bit
;;;;     (8*k + 7), so (ash (1- (integer-length (logand m (- m)))) -3) yields k.

(in-package #:pg-are)

(defconstant +swar-ones+ #x0101010101010101)
(defconstant +swar-highs+ #x8080808080808080)
(defconstant +swar-fold-bit+ #x2020202020202020)

(declaim (inline swar-broadcast swar-has-zero swar-eq swar-in-range swar-outside-range
                 swar-first-lane))

(defun swar-broadcast (byte)
  "Replicate BYTE across all 8 lanes of a 64-bit word."
  (declare (type (unsigned-byte 8) byte) (optimize (speed 3) (safety 0)))
  (logand #xffffffffffffffff (* byte +swar-ones+)))

(defun swar-has-zero (x)
  "Return a 64-bit mask with bit 7 set in each lane where X has a zero byte (carry-free)."
  (declare (type (unsigned-byte 64) x) (optimize (speed 3) (safety 0)))
  (let ((low-nonzero (logand #xffffffffffffffff
                             (+ (logandc2 x +swar-highs+) #x7f7f7f7f7f7f7f7f))))
    (logandc1 (logior x low-nonzero) +swar-highs+)))

(defun swar-eq (word broadcast-byte)
  "Return a 64-bit mask with bit 7 set in each lane matching BROADCAST-BYTE."
  (declare (type (unsigned-byte 64) word broadcast-byte) (optimize (speed 3) (safety 0)))
  (swar-has-zero (logxor word broadcast-byte)))

(defun swar-in-range (word add-lo add-hi)
  "Return a 64-bit mask with bit 7 set in each ASCII lane inside [LOW, HIGH]."
  (declare (type (unsigned-byte 64) word add-lo add-hi) (optimize (speed 3) (safety 0)))
  (let ((ge-lo (logand #xffffffffffffffff (+ word add-lo)))
        (gt-hi (logand #xffffffffffffffff (+ word add-hi))))
    (logand (logandc2 ge-lo gt-hi) +swar-highs+)))

(defun swar-outside-range (word add-lo add-hi)
  "Return a 64-bit mask with bit 7 set in each ASCII lane outside [LOW, HIGH]."
  (declare (type (unsigned-byte 64) word add-lo add-hi) (optimize (speed 3) (safety 0)))
  (let ((ge-lo (logand #xffffffffffffffff (+ word add-lo)))
        (gt-hi (logand #xffffffffffffffff (+ word add-hi))))
    (logand (logior gt-hi (lognot ge-lo)) +swar-highs+)))

(defun swar-first-lane (mask)
  "Return the lowest matching byte lane (0..7) from a nonzero 64-bit high-bit MASK."
  (declare (type (unsigned-byte 64) mask) (optimize (speed 3) (safety 0)))
  (ash (1- (integer-length (logand mask (logand #xffffffffffffffff (- mask))))) -3))

(defun are-swar-probe (text start end low high outside-p &optional fold-ascii-p)
  "SWAR 64-bit range scanner for SIMPLE-BASE-STRING (32 bytes/iter unrolled).
Falls back immediately to the caller's scalar loop for CHARACTER strings or
non-ASCII bounds."
  (declare (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 32) low high)
           (ignorable end)
           (optimize (speed 3) (safety 0)))
  (unless (and (typep text 'simple-base-string) (<= low high 127))
    (return-from are-swar-probe (values nil start)))
  (let ((add-lo (swar-broadcast (the (unsigned-byte 8) (- 128 low))))
        (add-hi (swar-broadcast (the (unsigned-byte 8) (- 127 high)))))
    (declare (type (unsigned-byte 64) add-lo add-hi) (ignorable add-lo add-hi))
    (macrolet ((scan-loop (outside-lit fold-lit)
                 (flet ((load-at (offset)
                          (let ((raw `(sb-sys:sap-ref-64 data ,offset)))
                            (if fold-lit `(logior ,raw +swar-fold-bit+) raw)))
                        (test-word (w)
                          (if outside-lit
                              `(swar-outside-range ,w add-lo add-hi)
                              `(swar-in-range ,w add-lo add-hi))))
                   `(let ((index start)
                          (limit4 (- end 32))
                          (limit1 (- end 8)))
                      (declare (type fixnum index limit4 limit1))
                      (loop while (<= index limit4)
                            for m0 of-type (unsigned-byte 64) = ,(test-word (load-at 'index))
                            for m1 of-type (unsigned-byte 64) = ,(test-word (load-at '(the fixnum (+ index 8))))
                            for m2 of-type (unsigned-byte 64) = ,(test-word (load-at '(the fixnum (+ index 16))))
                            for m3 of-type (unsigned-byte 64) = ,(test-word (load-at '(the fixnum (+ index 24))))
                            when (plusp (logior m0 m1 m2 m3))
                              do ,@(loop for k below 4
                                         for sym in '(m0 m1 m2 m3)
                                         for off = (if (zerop k) 'index `(the fixnum (+ index ,(* k 8))))
                                         collect `(when (plusp ,sym)
                                                    (return-from are-swar-probe
                                                      (values (+ ,off (swar-first-lane ,sym)) ,off))))
                            do (incf index 32))
                      (loop while (<= index limit1)
                            for m of-type (unsigned-byte 64) = ,(test-word (load-at 'index))
                            when (plusp m)
                              return (values (+ index (swar-first-lane m)) index)
                            do (incf index 8)
                            finally (return (values nil index)))))))
      (sb-sys:with-pinned-objects (text)
        (let ((data (sb-sys:vector-sap text)))
          (declare (ignorable data))
          (if outside-p
              (if fold-ascii-p (scan-loop t t) (scan-loop t nil))
              (if fold-ascii-p (scan-loop nil t) (scan-loop nil nil))))))))

(defun are-swar-probe-literals (text start end c0 c1 c2 c3)
  "SWAR 64-bit 4-byte literal scanner for SIMPLE-BASE-STRING."
  (declare (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 32) c0 c1 c2 c3)
           (optimize (speed 3) (safety 0)))
  (unless (and (typep text 'simple-base-string)
               (< c0 128) (< c1 128) (< c2 128) (< c3 128))
    (return-from are-swar-probe-literals (values nil start)))
  (let ((v0 (swar-broadcast c0))
        (v1 (swar-broadcast c1))
        (v2 (swar-broadcast c2))
        (v3 (swar-broadcast c3))
        (index start)
        (limit2 (- end 16))
        (limit1 (- end 8)))
    (declare (type (unsigned-byte 64) v0 v1 v2 v3)
             (type fixnum index limit2 limit1))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (flet ((word-hit (pos)
                 (declare (type fixnum pos))
                 (let ((w (sb-sys:sap-ref-64 data pos)))
                   (logior (swar-eq w v0) (swar-eq w v1) (swar-eq w v2) (swar-eq w v3)))))
          (declare (inline word-hit))
          (loop while (<= index limit2)
                for m0 of-type (unsigned-byte 64) = (word-hit index)
                for m1 of-type (unsigned-byte 64) = (word-hit (the fixnum (+ index 8)))
                when (plusp (logior m0 m1))
                  do (when (plusp m0)
                       (return-from are-swar-probe-literals
                         (values (+ index (swar-first-lane m0)) index)))
                     (return-from are-swar-probe-literals
                       (values (+ index 8 (swar-first-lane m1)) (+ index 8)))
                do (incf index 16))
          (loop while (<= index limit1)
                for m of-type (unsigned-byte 64) = (word-hit index)
                when (plusp m)
                  return (values (+ index (swar-first-lane m)) index)
                do (incf index 8)
                finally (return (values nil index))))))))

(defun are-swar-probe-bytes8 (text start end b0 b1 b2 b3 b4 b5 b6 b7)
  "SWAR 64-bit 8-byte set scanner for SIMPLE-BASE-STRING."
  (declare (type simple-base-string text) (type fixnum start end)
           (type (unsigned-byte 8) b0 b1 b2 b3 b4 b5 b6 b7)
           (optimize (speed 3) (safety 0)))
  (let ((v0 (swar-broadcast b0)) (v1 (swar-broadcast b1))
                                 (v2 (swar-broadcast b2)) (v3 (swar-broadcast b3))
                                 (v4 (swar-broadcast b4)) (v5 (swar-broadcast b5))
                                 (v6 (swar-broadcast b6)) (v7 (swar-broadcast b7))
                                 (index start)
                                 (limit (- end 8)))
    (declare (type (unsigned-byte 64) v0 v1 v2 v3 v4 v5 v6 v7)
             (type fixnum index limit))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (loop while (<= index limit)
              for w = (sb-sys:sap-ref-64 data index)
              for m of-type (unsigned-byte 64) =
                                               (logior (logior (swar-eq w v0) (swar-eq w v1) (swar-eq w v2) (swar-eq w v3))
                                                       (logior (swar-eq w v4) (swar-eq w v5) (swar-eq w v6) (swar-eq w v7)))
              when (plusp m)
                return (values (+ index (swar-first-lane m)) index)
              do (incf index 8)
              finally (return (values nil index)))))))

(defun are-swar-probe-two-triples (text start end a0 a1 a2 da b0 b1 b2 db)
  "SWAR 64-bit 2-branch triple scanner for SIMPLE-BASE-STRING."
  (declare (type simple-base-string text) (type fixnum start end da db)
           (type (unsigned-byte 8) a0 a1 a2 b0 b1 b2)
           (optimize (speed 3) (safety 0)))
  (let ((va0 (swar-broadcast a0)) (va1 (swar-broadcast a1)) (va2 (swar-broadcast a2))
                                  (vb0 (swar-broadcast b0)) (vb1 (swar-broadcast b1)) (vb2 (swar-broadcast b2))
                                  (index start)
                                  (limit (- end 8)))
    (declare (type (unsigned-byte 64) va0 va1 va2 vb0 vb1 vb2)
             (type fixnum index limit))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (loop while (<= index limit)
              for s0 = (sb-sys:sap-ref-64 data index)
              for s1 = (sb-sys:sap-ref-64 data (the fixnum (1+ index)))
              for sa2 = (sb-sys:sap-ref-64 data (the fixnum (+ index da)))
              for sb2 = (if (= da db) sa2 (sb-sys:sap-ref-64 data (the fixnum (+ index db))))
              for ma = (logand (swar-eq s0 va0) (swar-eq s1 va1) (swar-eq sa2 va2))
              for mb = (logand (swar-eq s0 vb0) (swar-eq s1 vb1) (swar-eq sb2 vb2))
              for m of-type (unsigned-byte 64) = (logior ma mb)
              when (plusp m)
                return (values (+ index (swar-first-lane m)) index)
              do (incf index 8)
              finally (return (values nil index)))))))

(defun are-swar-probe-range-lit (text start end low high lit-code)
  "SWAR 64-bit adjacent range+literal scanner for SIMPLE-BASE-STRING."
  (declare (type simple-base-string text) (type fixnum start end)
           (type (integer 0 127) low high lit-code)
           (optimize (speed 3) (safety 0)))
  (let ((add-lo (swar-broadcast (the (unsigned-byte 8) (- 128 low))))
        (add-hi (swar-broadcast (the (unsigned-byte 8) (- 127 high))))
        (vlit (swar-broadcast lit-code))
        (index start)
        (limit2 (- end 16))
        (limit1 (- end 8)))
    (declare (type (unsigned-byte 64) add-lo add-hi vlit)
             (type fixnum index limit2 limit1))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (flet ((word-hit (pos)
                 (declare (type fixnum pos))
                 (let ((b0 (sb-sys:sap-ref-64 data pos))
                       (b1 (sb-sys:sap-ref-64 data (the fixnum (1+ pos)))))
                   (logand (swar-in-range b0 add-lo add-hi) (swar-eq b1 vlit)))))
          (declare (inline word-hit))
          (loop while (<= index limit2)
                for m0 of-type (unsigned-byte 64) = (word-hit index)
                for m1 of-type (unsigned-byte 64) = (word-hit (the fixnum (+ index 8)))
                when (plusp (logior m0 m1))
                  do (when (plusp m0)
                       (return-from are-swar-probe-range-lit
                         (values (+ index (swar-first-lane m0)) index)))
                     (return-from are-swar-probe-range-lit
                       (values (+ index 8 (swar-first-lane m1)) (+ index 8)))
                do (incf index 16))
          (loop while (<= index limit1)
                for m of-type (unsigned-byte 64) = (word-hit index)
                when (plusp m)
                  return (values (+ index (swar-first-lane m)) index)
                do (incf index 8)
                finally (return (values nil index))))))))

(defun are-install-swar-probe ()
  ;; Leave *are-vector-probe-pair* NIL so single-literal seeks use SBCL's
  ;; built-in POSITION (which is faster than 2-load SWAR on ARM64), and
  ;; *are-vector-probe-teddy2* NIL so multi-branch alternations fall through
  ;; to SWAR *are-vector-probe-bytes8*.
  (setf *are-vector-probe* #'are-swar-probe
        *are-vector-probe-literals* #'are-swar-probe-literals
        *are-vector-probe-pair* nil
        *are-vector-probe-bytes8* #'are-swar-probe-bytes8
        *are-vector-probe-two-triples* #'are-swar-probe-two-triples
        *are-vector-probe-teddy2* nil
        *are-vector-probe-range-lit* #'are-swar-probe-range-lit))

(are-install-swar-probe)
(pushnew 'are-install-swar-probe sb-ext:*init-hooks*)
