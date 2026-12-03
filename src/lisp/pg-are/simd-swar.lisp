;;;; 64-bit SWAR (SIMD Within A Register) probes for pg-are on 64-bit
;;;; little-endian SBCL targets without AVX2 (e.g. ARM64, RISC-V 64, or
;;;; stock SBCL builds without sb-simd).
;;;;
;;;; Core SWAR primitives (+swar-ones+, swar-broadcast, swar-eq, swar-in-range,
;;;; swar-outside-range, swar-first-lane, are-swar-collect-char) live in
;;;; are.lisp so both the AVX2 and SWAR backends can share them.

(in-package #:pg-are)

(defmacro %swar-unroll-scan (block-name unroll index end hit-op &key (values-p t))
  "Unrolled (2x or 4x) 64-bit SWAR scan with 8-byte tail.
When VALUES-P is true, returns (VALUES HIT BASE) on hit and (VALUES NIL INDEX) on miss;
otherwise returns HIT on hit and falls through with INDEX advanced past full 8-byte blocks."
  (let* ((stride (* unroll 8))
         (limit-u (gensym "LIMIT-U-"))
         (limit1 (gensym "LIMIT1-"))
         (ms (loop for k below unroll collect (gensym (format nil "M~D-" k))))
         (m (gensym "M-"))
         (combined (if (= unroll 4)
                       `(logior (logior ,(first ms) ,(second ms))
                                (logior ,(third ms) ,(fourth ms)))
                       `(logior ,(first ms) ,(second ms)))))
    `(let ((,limit-u (- ,end ,stride))
           (,limit1 (- ,end 8)))
       (declare (type fixnum ,limit-u ,limit1))
       (loop while (<= ,index ,limit-u)
             ,@(loop for k below unroll
                     for sym in ms
                     for off = (if (zerop k) index `(the fixnum (+ ,index ,(* k 8))))
                     append `(for ,sym of-type (unsigned-byte 64) = (,hit-op ,off)))
             when (plusp ,combined)
               do ,@(loop for k below unroll
                          for sym in ms
                          for off = (if (zerop k) index `(the fixnum (+ ,index ,(* k 8))))
                          for ret = (if values-p
                                        `(values (the fixnum (+ ,off (swar-first-lane ,sym))) ,off)
                                        `(the fixnum (+ ,off (swar-first-lane ,sym))))
                          collect (if (= k (1- unroll))
                                      `(return-from ,block-name ,ret)
                                      `(when (plusp ,sym) (return-from ,block-name ,ret))))
             do (incf ,index ,stride))
       (loop while (<= ,index ,limit1)
             for ,m of-type (unsigned-byte 64) = (,hit-op ,index)
             when (plusp ,m)
               do (return-from ,block-name
                    ,(if values-p
                         `(values (the fixnum (+ ,index (swar-first-lane ,m))) ,index)
                         `(the fixnum (+ ,index (swar-first-lane ,m)))))
             do (incf ,index 8)
             ,@(when values-p
                 `(finally (return (values nil ,index))))))))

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
        (add-hi (swar-broadcast (the (unsigned-byte 8) (- 127 high))))
        (index start))
    (declare (type (unsigned-byte 64) add-lo add-hi) (type fixnum index)
             (ignorable add-lo add-hi index))
    (macrolet ((scan-loop (outside-lit fold-lit)
                 `(flet ((word-hit (off)
                           (declare (type fixnum off))
                           (let* ((raw (sb-sys:sap-ref-64 data off))
                                  (w ,(if fold-lit '(logior raw +swar-fold-bit+) 'raw)))
                             ,(if outside-lit
                                  '(swar-outside-range w add-lo add-hi)
                                  '(swar-in-range w add-lo add-hi)))))
                    (declare (inline word-hit))
                    (%swar-unroll-scan are-swar-probe 4 index end word-hit))))
      (sb-sys:with-pinned-objects (text)
        (let ((data (sb-sys:vector-sap text)))
          (declare (ignorable data))
          (if outside-p
              (if fold-ascii-p (scan-loop t t) (scan-loop t nil))
              (if fold-ascii-p (scan-loop nil t) (scan-loop nil nil))))))))

(defun are-swar-probe-char (text start end code)
  "Return the first offset in [START, END) where (CHAR-CODE (CHAR TEXT i)) = CODE, or NIL."
  (declare (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 32) code)
           (optimize (speed 3) (safety 0)))
  (etypecase text
    (simple-base-string
     (when (>= code 256) (return-from are-swar-probe-char nil))
     (let ((v0 (swar-broadcast (the (unsigned-byte 8) code)))
           (index start))
       (declare (type (unsigned-byte 64) v0) (type fixnum index))
       (when (<= index (- end 8))
         (sb-sys:with-pinned-objects (text)
           (let ((data (sb-sys:vector-sap text)))
             (flet ((word-hit (pos)
                      (declare (type fixnum pos))
                      (swar-eq (sb-sys:sap-ref-64 data pos) v0)))
               (declare (inline word-hit) (ignorable #'word-hit))
               (%swar-unroll-scan are-swar-probe-char 4 index end word-hit :values-p nil)))))
       (loop for p of-type fixnum from index below end
             when (= (char-code (char text p)) code)
               return p)))
    ((simple-array character (*))
     (loop for p of-type fixnum from start below end
           when (= (char-code (char text p)) code)
             return p))))

(defun are-swar-probe-literals (text start end c0 c1 c2 c3)
  "SWAR 64-bit 2- or 4-byte literal scanner for SIMPLE-BASE-STRING."
  (declare (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 32) c0 c1 c2 c3)
           (optimize (speed 3) (safety 0)))
  (unless (and (typep text 'simple-base-string)
               (< c0 256) (< c1 256) (< c2 256) (< c3 256))
    (return-from are-swar-probe-literals (values nil start)))
  ;; Collapse to 2 distinct bytes when possible (common for case-folded single literals).
  (let* ((second (cond ((/= c1 c0) c1)
                       ((/= c2 c0) c2)
                       (t c3)))
         (two-only (and (or (= c1 c0) (= c1 second))
                        (or (= c2 c0) (= c2 second))
                        (or (= c3 c0) (= c3 second))))
         (index start))
    (declare (type (unsigned-byte 32) second) (type fixnum index))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (cond
          ((and two-only (< c0 128) (< second 128) (>= (- end start) 128))
           (let ((first-char (code-char c0))
                 (second-char (code-char second)))
             ;; Keep the two searches of each span in the same cache.
             (loop for begin of-type fixnum from start by 16384
                   while (< begin end)
                   for limit of-type fixnum = (the fixnum (+ begin (min 16384 (- end begin))))
                   for first = (are-byte-position first-char text begin limit)
                   for other = (unless (= c0 second)
                                 (are-byte-position second-char text begin (or first limit)))
                   when (or other first) return (values (or other first) limit)
                     finally (return (values nil end)))))
          ((and two-only (= (logxor c0 second) 32))
           ;; Two bytes differing only in bit 5 (e.g. 'z'/'Z'): 1 compare, 4x unrolled.
           (let ((v0 (swar-broadcast (the (unsigned-byte 8) (logior c0 32)))))
             (declare (type (unsigned-byte 64) v0))
             (flet ((hit1 (pos)
                      (declare (type fixnum pos))
                      (swar-eq (logior (sb-sys:sap-ref-64 data pos) +swar-fold-bit+) v0)))
               (declare (inline hit1) (ignorable #'hit1))
               (%swar-unroll-scan are-swar-probe-literals 4 index end hit1))))
          (two-only
           (let ((v0 (swar-broadcast c0))
                 (v1 (swar-broadcast second)))
             (declare (type (unsigned-byte 64) v0 v1))
             (flet ((hit2 (pos)
                      (declare (type fixnum pos))
                      (let ((w (sb-sys:sap-ref-64 data pos)))
                        (logior (swar-eq w v0) (swar-eq w v1)))))
               (declare (inline hit2) (ignorable #'hit2))
               (%swar-unroll-scan are-swar-probe-literals 4 index end hit2))))
          (t
           (let ((v0 (swar-broadcast c0))
                 (v1 (swar-broadcast c1))
                 (v2 (swar-broadcast c2))
                 (v3 (swar-broadcast c3)))
             (declare (type (unsigned-byte 64) v0 v1 v2 v3))
             (flet ((word-hit (pos)
                      (declare (type fixnum pos))
                      (let ((w (sb-sys:sap-ref-64 data pos)))
                        (logior (logior (swar-eq w v0) (swar-eq w v1))
                                (logior (swar-eq w v2) (swar-eq w v3))))))
               (declare (inline word-hit) (ignorable #'word-hit))
               (%swar-unroll-scan are-swar-probe-literals 2 index end word-hit)))))))))

(defun are-swar-probe-pair (text start end c0 c1 delta fold0 fold1)
  "Seek a base-string pair at displacement DELTA, leaving a scalar tail."
  (declare (type simple-string text) (type fixnum start end delta)
           (type (unsigned-byte 32) c0 c1)
           (optimize (speed 3) (safety 0)))
  (unless (and (typep text 'simple-base-string) (< c0 128) (< c1 128))
    (return-from are-swar-probe-pair (values nil start)))
  ;; Native string search is efficient on sparse candidates. Switch to
  ;; SWAR words once nearby candidates fail the second-byte test.  The 64-byte
  ;; gap is a performance heuristic; either path checks the same candidates.
  (unless fold0
    (let ((first-char (code-char c0)))
      (loop for pos of-type fixnum = start then (the fixnum (1+ hit))
            for hit of-type (or null fixnum) = (position first-char text :start pos :end end)
            unless hit do (return-from are-swar-probe-pair (values nil end))
              do (let ((next (char-code (char text (the fixnum (+ hit delta))))))
                   (when (= (if fold1 (logior next 32) next) c1)
                     (return-from are-swar-probe-pair (values hit hit))))
                 (when (< (- hit pos) 64)
                   (setf start (the fixnum (1+ hit)))
                   (return)))))
  (let ((v0 (swar-broadcast c0))
        (v1 (swar-broadcast c1))
        (f0 (if fold0 +swar-fold-bit+ 0))
        (f1 (if fold1 +swar-fold-bit+ 0))
        (index start))
    (declare (type (unsigned-byte 64) v0 v1 f0 f1)
             (type fixnum index))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (flet ((word-hit (pos)
                 (declare (type fixnum pos))
                 (let ((first (swar-ascii-eq (logior (sb-sys:sap-ref-64 data pos) f0) v0)))
                   (if (zerop first)
                       0
                       (logand first
                               (swar-ascii-eq
                                (logior (sb-sys:sap-ref-64 data (the fixnum (+ pos delta))) f1)
                                v1))))))
          (declare (inline word-hit) (ignorable #'word-hit))
          (%swar-unroll-scan are-swar-probe-pair 4 index end word-hit))))))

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
                return (values (the fixnum (+ index (swar-first-lane m))) index)
              do (incf index 8)
              finally (return (values nil index)))))))

(defun are-swar-probe-chars8 (text start end codes count fold-ascii-p)
  "SWAR 64-bit 1..8-byte set scanner for SIMPLE-BASE-STRING, with scalar scan for wide strings."
  (declare (type simple-string text) (type fixnum start end)
           (type (simple-array (unsigned-byte 32) (8)) codes)
           (type (integer 1 8) count)
           (optimize (speed 3) (safety 0)))
  (etypecase text
    (simple-base-string
     (let ((v0 (swar-broadcast (the (unsigned-byte 8) (aref codes 0))))
           (v1 (swar-broadcast (the (unsigned-byte 8) (aref codes 1))))
           (v2 (swar-broadcast (the (unsigned-byte 8) (aref codes 2))))
           (v3 (swar-broadcast (the (unsigned-byte 8) (aref codes 3))))
           (index start)
           (limit (- end 8)))
       (declare (type (unsigned-byte 64) v0 v1 v2 v3)
                (type fixnum index limit)
                (ignorable index limit))
       (sb-sys:with-pinned-objects (text)
         (let ((data (sb-sys:vector-sap text)))
           (declare (ignorable data))
           (macrolet ((scan-words (match-expr)
                        `(loop while (<= index limit)
                               for raw = (sb-sys:sap-ref-64 data index)
                               for w = (if fold-ascii-p (logior raw +swar-fold-bit+) raw)
                               for m of-type (unsigned-byte 64) = ,match-expr
                               when (plusp m)
                                 return (values (the fixnum (+ index (swar-first-lane m))) index)
                               do (incf index 8)
                               finally (return (values nil index)))))
             (if (<= count 4)
                 (scan-words (logior (logior (swar-eq w v0) (swar-eq w v1))
                                     (logior (swar-eq w v2) (swar-eq w v3))))
                 (let ((v4 (swar-broadcast (the (unsigned-byte 8) (aref codes 4))))
                       (v5 (swar-broadcast (the (unsigned-byte 8) (aref codes 5))))
                       (v6 (swar-broadcast (the (unsigned-byte 8) (aref codes 6))))
                       (v7 (swar-broadcast (the (unsigned-byte 8) (aref codes 7)))))
                   (declare (type (unsigned-byte 64) v4 v5 v6 v7))
                   (scan-words (logior (logior (swar-eq w v0) (swar-eq w v1) (swar-eq w v2) (swar-eq w v3))
                                       (logior (swar-eq w v4) (swar-eq w v5) (swar-eq w v6) (swar-eq w v7)))))))))))
    ((simple-array character (*))
     (let ((c0 (aref codes 0)) (c1 (aref codes 1)) (c2 (aref codes 2)) (c3 (aref codes 3))
                               (c4 (aref codes 4)) (c5 (aref codes 5)) (c6 (aref codes 6)) (c7 (aref codes 7)))
       (declare (type (unsigned-byte 32) c0 c1 c2 c3 c4 c5 c6 c7))
       (loop for pos of-type fixnum from start below end
             for raw of-type (unsigned-byte 32) = (char-code (char text pos))
             for code of-type (unsigned-byte 32) = (if fold-ascii-p (logior raw 32) raw)
             when (if (<= count 4)
                      (or (= code c0) (= code c1) (= code c2) (= code c3))
                      (or (= code c0) (= code c1) (= code c2) (= code c3)
                          (= code c4) (= code c5) (= code c6) (= code c7)))
               return (values pos pos)
             finally (return (values nil end)))))))

(defun are-swar-probe-run (text start end low high min-len fold-ascii-p)
  "SWAR 64-bit contiguous ASCII range-run scanner for SIMPLE-BASE-STRING."
  (declare (type simple-string text) (type fixnum start end min-len)
           (type (integer 0 127) low high)
           (optimize (speed 3) (safety 0)))
  (unless (typep text 'simple-base-string)
    (return-from are-swar-probe-run (values nil start 0)))
  (let ((add-lo (swar-broadcast (the (unsigned-byte 8) (- 128 low))))
        (add-hi (swar-broadcast (the (unsigned-byte 8) (- 127 high))))
        (index start)
        (limit (- end 8))
        (run 0))
    (declare (type (unsigned-byte 64) add-lo add-hi)
             (type fixnum index limit run))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (loop while (<= index limit)
              for raw = (sb-sys:sap-ref-64 data index)
              for blk = (if fold-ascii-p (logior raw +swar-fold-bit+) raw)
              for outside of-type (unsigned-byte 64) = (swar-outside-range blk add-lo add-hi)
              do (cond
                   ((= outside +swar-highs+)
                    (setf run 0))
                   ((zerop outside)
                    (let ((next-run (+ run 8)))
                      (declare (type fixnum next-run))
                      (when (>= next-run min-len)
                        (return-from are-swar-probe-run
                          (values (the fixnum (- index run)) index)))
                      (setf run next-run)))
                   (t
                    (let ((lead (swar-first-lane outside)))
                      (declare (type (integer 0 7) lead))
                      (when (>= (+ run lead) min-len)
                        (return-from are-swar-probe-run
                          (values (the fixnum (- index run)) index)))
                      (if (< min-len 8)
                          (let ((cur 0))
                            (declare (type fixnum cur))
                            (loop for lane of-type (integer 0 8) from (1+ lead) below 8
                                  do (if (logbitp (the (integer 7 63) (+ (ash lane 3) 7)) outside)
                                         (setf cur 0)
                                         (when (>= (incf cur) min-len)
                                           (return-from are-swar-probe-run
                                             (values (the fixnum (+ index (- (1+ lane) cur))) index)))))
                            (setf run cur))
                          (setf run (- 7 (ash (1- (integer-length outside)) -3)))))))
                 (incf index 8)
              finally (return (values nil index run)))))))

(defun are-swar-probe-fixed-ranges (text start end atoms width)
  "Check every packed ASCII range at each of 8 consecutive candidate starts using 64-bit SWAR."
  (declare (type simple-base-string text)
           (type (simple-array (unsigned-byte 32) (*)) atoms)
           (type fixnum start end)
           (type (integer 1 32) width)
           (optimize (speed 3) (safety 0)))
  (let ((add-lo (make-array 32 :element-type '(unsigned-byte 64)))
        (add-hi (make-array 32 :element-type '(unsigned-byte 64))))
    (declare (dynamic-extent add-lo add-hi))
    (loop for offset of-type fixnum below width
          for atom = (aref atoms offset)
          for lo of-type (unsigned-byte 8) = (if (= atom +are-digit+) 48 (ldb (byte 7 0) atom))
          for hi of-type (unsigned-byte 8) = (if (= atom +are-digit+) 57 (ldb (byte 7 7) atom))
          do (setf (aref add-lo offset) (swar-broadcast (the (unsigned-byte 8) (- 128 lo)))
                   (aref add-hi offset) (swar-broadcast (the (unsigned-byte 8) (- 127 hi)))))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text))
            (limit (- end 8)))
        (declare (type fixnum limit))
        (loop for index of-type fixnum from start by 8
              while (<= index limit)
              do (let ((alive +swar-highs+))
                   (declare (type (unsigned-byte 64) alive))
                   ;; Check suffix first to reject quickly when leading ranges are dense.
                   (loop for offset of-type fixnum downfrom (1- width) to 0
                         for word = (sb-sys:sap-ref-64 data (the fixnum (+ index offset)))
                         do (setf alive (logand alive (swar-in-range word (aref add-lo offset) (aref add-hi offset))))
                            (when (zerop alive) (return)))
                   (when (plusp alive)
                     (return-from are-swar-probe-fixed-ranges
                       (values (the fixnum (+ index (swar-first-lane alive))) index))))
              finally (return (values nil index)))))))

(defun are-swar-match-fixed-prefix (text ranges width)
  "Test the first WIDTH ASCII range positions at offset 0 using 1..4 64-bit SWAR loads.
The caller guarantees 32 readable bytes in TEXT and all bounds in [0, 127]."
  (declare (type simple-base-string text)
           (type (simple-array (unsigned-byte 8) (64)) ranges)
           (type (integer 4 32) width)
           (optimize (speed 3) (safety 0)))
  (sb-sys:with-pinned-objects (text ranges)
    (let ((data (sb-sys:vector-sap text))
          (rdata (sb-sys:vector-sap ranges)))
      (loop for base of-type (integer 0 32) from 0 below width by 8
            for rem of-type fixnum = (- width base)
            for word = (sb-sys:sap-ref-64 data base)
            for lo-w = (sb-sys:sap-ref-64 rdata base)
            for hi-w = (sb-sys:sap-ref-64 rdata (the fixnum (+ base 32)))
            for add-lo = (logand #xffffffffffffffff (- +swar-highs+ lo-w))
            for add-hi = (logand #xffffffffffffffff (- +swar-lows+ hi-w))
            for out of-type (unsigned-byte 64) = (swar-outside-range word add-lo add-hi)
            do (when (< rem 8)
                 (setf out (logand out (1- (ash 1 (the (integer 8 56) (ash (the (integer 1 7) rem) 3)))))))
               (when (plusp out)
                 (return-from are-swar-match-fixed-prefix nil)))
      t)))

(defun are-swar-probe-two-triples (text start end a0 a1 a2 da b0 b1 b2 db)
  "Seek either of two ASCII signatures, leaving a scalar tail."
  (declare (type simple-base-string text) (type fixnum start end da db)
           (type (unsigned-byte 8) a0 a1 a2 b0 b1 b2)
           (optimize (speed 3) (safety 0)))
  (when (>= (logior a0 a1 a2 b0 b1 b2) 128)
    (return-from are-swar-probe-two-triples (values nil start)))
  (let ((va0 (swar-broadcast a0)) (va1 (swar-broadcast a1)) (va2 (swar-broadcast a2))
                                  (vb0 (swar-broadcast b0)) (vb1 (swar-broadcast b1)) (vb2 (swar-broadcast b2))
                                  (adjacent (when (= (logxor a0 a1) (logxor b0 b1)) (logxor a0 a1)))
                                  (trailing (when (and (= da db) (= (logxor a0 a2) (logxor b0 b2))) (logxor a0 a2)))
                                  (index start))
    (declare (type (unsigned-byte 64) va0 va1 va2 vb0 vb1 vb2)
             (type fixnum index))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (flet ((exact-mask (pos word0)
                 (declare (type fixnum pos) (type (unsigned-byte 64) word0))
                 (let* ((word1 (sb-sys:sap-ref-64 data (the fixnum (1+ pos))))
                        (word-a (sb-sys:sap-ref-64 data (the fixnum (+ pos da))))
                        (word-b (if (= da db) word-a
                                    (sb-sys:sap-ref-64 data (the fixnum (+ pos db))))))
                   (logior
                    (swar-ascii-eq (logior (logxor word0 va0) (logxor word1 va1)
                                           (logxor word-a va2))
                                   0)
                    (swar-ascii-eq (logior (logxor word0 vb0) (logxor word1 vb1)
                                           (logxor word-b vb2))
                                   0)))))
          (declare (inline exact-mask))
          (if (or adjacent trailing)
              ;; When both branches have the same XOR at two offsets, reject
              ;; any word lacking that relation before testing both triples.
              (let ((relation (swar-broadcast (or adjacent trailing)))
                    (relation-offset (if adjacent 1 da)))
                (declare (type (unsigned-byte 64) relation) (type fixnum relation-offset))
                (flet ((word-hit (pos)
                         (declare (type fixnum pos))
                         (let* ((word0 (sb-sys:sap-ref-64 data pos))
                                (other (sb-sys:sap-ref-64 data (the fixnum (+ pos relation-offset)))))
                           (if (zerop (swar-ascii-eq (logxor word0 other) relation))
                               0
                               (exact-mask pos word0)))))
                  (declare (inline word-hit) (ignorable #'word-hit))
                  (%swar-unroll-scan are-swar-probe-two-triples 2 index end word-hit)))
              (flet ((word-hit (pos)
                       (declare (type fixnum pos))
                       (exact-mask pos (sb-sys:sap-ref-64 data pos))))
                (declare (inline word-hit) (ignorable #'word-hit))
                (%swar-unroll-scan are-swar-probe-two-triples 2 index end word-hit))))))))

(defun are-swar-probe-range-lit (text start end low high lit-code)
  "SWAR 64-bit adjacent range+literal scanner for SIMPLE-BASE-STRING."
  (declare (type simple-base-string text) (type fixnum start end)
           (type (integer 0 127) low high lit-code)
           (optimize (speed 3) (safety 0)))
  (let ((hit (are-byte-position (code-char lit-code) text (1+ start) (1+ end))))
    (unless hit (return-from are-swar-probe-range-lit (values nil end)))
    (let ((previous (the fixnum (1- (the fixnum hit)))))
      (when (<= low (char-code (char text previous)) high)
        (return-from are-swar-probe-range-lit (values previous previous))))
    (setf start hit))
  (let ((add-lo (swar-broadcast (the (unsigned-byte 8) (- 128 low))))
        (add-hi (swar-broadcast (the (unsigned-byte 8) (- 127 high))))
        (vlit (swar-broadcast lit-code))
        (index start))
    (declare (type (unsigned-byte 64) add-lo add-hi vlit)
             (type fixnum index))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (flet ((word-hit (pos)
                 (declare (type fixnum pos))
                 (let ((hits (swar-ascii-eq
                              (sb-sys:sap-ref-64 data (the fixnum (1+ pos))) vlit)))
                   (if (zerop hits)
                       0
                       (logand hits (swar-in-range (sb-sys:sap-ref-64 data pos)
                                                   add-lo add-hi))))))
          (declare (inline word-hit) (ignorable #'word-hit))
          (%swar-unroll-scan are-swar-probe-range-lit 4 index end word-hit))))))

(defun are-swar-probe-teddy2 (text start end tables)
  "Seek the first two-byte fingerprint in [START, END). Each successor is in bounds."
  (declare (type simple-base-string text)
           (type fixnum start end)
           (type simple-vector tables)
           (optimize (speed 3) (safety 0)))
  (let* ((lo0 (svref tables 0)) (hi0 (svref tables 1))
                                (lo1 (svref tables 2)) (hi1 (svref tables 3))
                                (shared (svref tables 4))
                                (mask (swar-broadcast (car shared)))
                                (bits (swar-broadcast (cdr shared)))
                                (shared-next (svref tables 5))
                                (next-mask (swar-broadcast (car shared-next)))
                                (next-bits (swar-broadcast (cdr shared-next)))
                                (index start))
    (declare (type (simple-array (unsigned-byte 8) (32)) lo0 hi0 lo1 hi1)
             (type (unsigned-byte 64) mask bits next-mask next-bits)
             (type fixnum index))
    (flet ((match-at-p (pos)
             (declare (type fixnum pos))
             (let ((a (char-code (char text pos)))
                   (b (char-code (char text (the fixnum (1+ pos))))))
               (plusp (logand (aref lo0 (logand a 15)) (aref hi0 (ash a -4))
                              (aref lo1 (logand b 15)) (aref hi1 (ash b -4)))))))
      (declare (inline match-at-p))
      ;; The common bits only reject words. Confirm the full two-byte
      ;; fingerprint before restarting the DFA at a candidate.
      (when (plusp mask)
        (sb-sys:with-pinned-objects (text)
          (let ((data (sb-sys:vector-sap text))
                (limit (- end 8)))
            (declare (type fixnum limit))
            (loop while (<= index limit)
                  for hits of-type (unsigned-byte 64) =
                                                      (swar-ascii-eq (logand (sb-sys:sap-ref-64 data index) mask) bits)
                  do (when (plusp hits)
                       (setf hits (logand hits
                                          (swar-ascii-eq
                                           (logand (sb-sys:sap-ref-64 data (1+ index)) next-mask)
                                           next-bits))))
                     (do-swar-mask-hits (pos index hits)
                       (when (match-at-p pos)
                         (return-from are-swar-probe-teddy2 (values pos index))))
                     (incf index 8)))))
      (loop for pos of-type fixnum from index below end
            when (match-at-p pos) return (values pos pos)
              finally (return (values nil end))))))

(defun are-swar-scan-short-fields (text start end code count required single classes accept
                                   &optional (starts nil into-p) ends)
  "Validate a 32..63-byte field record using one bit per byte."
  ;; The caller validates slice bounds and the field plan.  Check separator
  ;; count and all field constraints before writing any capture output.
  (declare (type simple-base-string text)
           (type fixnum start end)
           (type (integer 6 32) count)
           (type (unsigned-byte 8) code)
           (type (unsigned-byte 32) required single classes)
           (type (simple-array (unsigned-byte 32) (256)) accept)
           (type (or null simple-vector) starts ends)
           (optimize (speed 3) (safety 0)))
  (let* ((mask (are-swar-short-field-mask text start end code))
         (stops (logior mask (ash 1 (the (integer 32 63) (- end start))))))
    (declare (type (unsigned-byte 64) mask stops))
    (unless (= count (logcount stops)) (return-from are-swar-scan-short-fields nil))
    (loop with pending of-type (unsigned-byte 32) = (logior required single classes)
          with from of-type fixnum = start
          for bit of-type (unsigned-byte 64) = 1 then (ash bit 1)
          while (plusp pending)
          for to of-type fixnum = (+ start (are-mask-ctz64 stops))
          do (when (logtest pending bit)
               (when (or (and (logtest required bit) (= from to))
                         (and (logtest single bit) (/= (1+ from) to))
                         (and (logtest classes bit)
                              (loop for index of-type fixnum from from below to
                                      thereis (not (logtest bit (aref accept (char-code (char text index))))))))
                 (return-from are-swar-scan-short-fields nil))
               (setf pending (logandc2 pending bit)))
             (setf stops (logand stops (1- stops)) from (1+ to)))
    (write-short-field-captures start end count mask starts ends into-p)))

(defun are-install-swar-probe ()
  ;; Keep the AVX2 table probes separate from the SWAR fingerprint scan.
  (setf *are-vector-probe* #'are-swar-probe
        *are-vector-probe-fixed-ranges* #'are-swar-probe-fixed-ranges
        *are-vector-match-fixed-prefix* #'are-swar-match-fixed-prefix
        *are-vector-probe-literals* #'are-swar-probe-literals
        *are-vector-probe-pair* nil
        *are-vector-probe-short-pair* nil
        *are-swar-probe-pair* #'are-swar-probe-pair
        *are-vector-probe-bytes8* #'are-swar-probe-bytes8
        *are-vector-probe-two-triples* #'are-swar-probe-two-triples
        *are-vector-probe-teddy2* nil
        *are-vector-probe-short-teddy2* nil
        *are-swar-probe-teddy2* #'are-swar-probe-teddy2
        *are-vector-probe-range-lit* #'are-swar-probe-range-lit
        *are-vector-probe-chars8* #'are-swar-probe-chars8
        *are-vector-probe-run* #'are-swar-probe-run
        *are-vector-probe-wide-teddy2* nil
        *are-vector-probe-wide-teddy3* nil
        *are-vector-probe-char* #'are-swar-probe-char
        *are-vector-collect-char* #'are-swar-collect-char
        *are-vector-scan-short-fields*
        (if (and (fboundp 'are-bmi2-scan-swar-fields)
                 (funcall (symbol-function 'are-bmi2-field-ops-p)))
            (symbol-function 'are-bmi2-scan-swar-fields)
            #'are-swar-scan-short-fields)))

(are-install-swar-probe)
(pushnew 'are-install-swar-probe sb-ext:*init-hooks*)
