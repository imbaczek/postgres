;;;; PostgreSQL advanced regular expressions under the C collation.
;;;; Pattern prefixes and consuming escapes are ported from regc_lex.c.
;;;;
;;;; Copyright (c) 1998, 1999 Henry Spencer.  All rights reserved.
;;;;
;;;; Development of this software was funded, in part, by Cray Research Inc.,
;;;; UUNET Communications Services Inc., Sun Microsystems Inc., and Scriptics
;;;; Corporation, none of whom are responsible for the results.  The author
;;;; thanks all of them.
;;;;
;;;; Redistribution and use in source and binary forms -- with or without
;;;; modification -- are permitted for any purpose, provided that
;;;; redistributions in source form retain this entire copyright notice and
;;;; indicate the origin and nature of any modifications.
;;;;
;;;; I'd appreciate being given credit for this package in the documentation
;;;; of software which uses it, but that is not a requirement.
;;;;
;;;; THIS SOFTWARE IS PROVIDED ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES,
;;;; INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY
;;;; AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL
;;;; HENRY SPENCER BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
;;;; EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
;;;; PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS;
;;;; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY,
;;;; WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR
;;;; OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF
;;;; ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

(in-package #:pg-are)

;; Prefix handling follows prefixes() in src/backend/regex/regc_lex.c.
(defun are-prefix (pattern ignore-case &optional newline-stop newline-anchor expanded)
  "Return the body offset, syntax, case folding, newline flags and expanded flag.
Return a PostgreSQL diagnostic in place of the offset for an invalid prefix."
  (let ((position 0)
        (syntax :advanced)
        (length (length pattern)))
    (when (and (>= length 4) (string= "***" pattern :end2 3))
      (case (char pattern 3)
        (#\? (return-from are-prefix "invalid regexp (reg version 0.8)"))
        (#\= (return-from are-prefix (values 4 :quote ignore-case nil nil nil)))
        (#\: (setf position 4))
        (otherwise
         (return-from are-prefix "quantifier operand invalid"))))
    (when (and (<= (+ position 3) length)
               (string= "(?" pattern :start2 position :end2 (+ position 2))
               (let ((code (char-code (char pattern (+ position 2)))))
                 (or (<= 65 code 90) (<= 97 code 122))))
      (incf position 2)
      (loop
        (when (= position length)
          (return-from are-prefix "invalid embedded option"))
        (case (char pattern position)
          (#\) (incf position) (return))
          (#\b (setf syntax :basic))
          (#\c (setf ignore-case nil))
          (#\e (setf syntax :extended))
          (#\i (setf ignore-case t))
          ((#\m #\n) (setf newline-stop t newline-anchor t))
          (#\p (setf newline-stop t newline-anchor nil))
          (#\q (setf syntax :quote))
          (#\s (setf newline-stop nil newline-anchor nil))
          (#\t (setf expanded nil))
          (#\w (setf newline-stop nil newline-anchor t))
          (#\x (setf expanded t))
          (otherwise (return-from are-prefix "invalid embedded option")))
        (incf position)))
    (when (eq syntax :quote)
      (setf newline-stop nil newline-anchor nil expanded nil))
    (values position syntax ignore-case newline-stop newline-anchor expanded)))

(declaim (inline are-fold-c))
(defun are-fold-c (character)
  (declare (type character character))
  (let ((code (char-code character)))
    (if (<= 65 code 90) (code-char (+ code 32)) character)))

(declaim (inline are-leading-literal-miss-p are-leading-uppercase))

(defun are-leading-literal-miss-p (character literal alternate &optional uppercase other-uppercase)
  (declare (type character character literal) (type (or null character) alternate uppercase other-uppercase))
  (and (char/= literal character)
       (not (eql alternate character))
       (not (eql uppercase character))
       (not (eql other-uppercase character))))

(defun are-leading-uppercase (literal fold)
  (when (and literal fold)
    (let ((code (char-code literal)))
      (when (<= 97 code 122)
        (code-char (- code 32))))))

(declaim (inline are-poll-chunk-end))
(defun are-poll-chunk-end (position end)
  (declare (type fixnum position end))
  (+ position (min (- 4096 (logand position 4095)) (- end position))))

(defvar *are-vector-probe-literals* nil
  "The optional multi-literal vector scanner, installed only on a CPU that supports it.")

(defvar *are-vector-probe-short-literal* nil
  "Optional SIMD rare-pair probe for a packed 2..8-byte literal in a short base-string slice.")
(declaim (type (or null function) *are-vector-probe-short-literal*))

(defvar *are-vector-probe-pair* nil
  "The optional dual-offset vector scanner, installed only on a CPU that supports it.")

(defvar *are-swar-probe-pair* nil
  "Optional dual-offset probe for base strings.")

(defvar *are-vector-probe-bytes8* nil
  "The optional 8-byte set vector scanner, installed only on a CPU that supports it.")

(declaim (type (or null function) *are-vector-probe-bytes8*))

(defvar *are-vector-probe-two-triples* nil
  "The optional 2-branch triple vector scanner, installed only on a CPU that supports it.")

(defvar *are-vector-probe-teddy2* nil
  "The optional 2-byte AVX2 Teddy nibble-LUT scanner, installed only on a CPU that supports it.")

(defvar *are-vector-probe-short-teddy2* nil
  "Optional 16-lane Teddy scan for base strings shorter than an AVX2 block.")

(defvar *are-vector-probe-range-lit* nil
  "The optional AVX2 range+literal pair scanner, installed only on a CPU that supports it.")

(defvar *are-vector-probe-req-pair-range* nil
  "Optional SIMD probe for CODE at i with TEXT[i-1] in {P0, P1} and TEXT[i+1] in [NLO, NHI].")
(declaim (type (or null function) *are-vector-probe-req-pair-range*))

(defvar *are-vector-probe-chars8* nil
  "Optional AVX2 probe for up to 8 codepoints (base and wide strings, optional ASCII fold).")

(defvar *are-vector-probe-run* nil
  "Optional AVX2 probe for a contiguous run of >= MIN-LEN chars in [LOW, HIGH].")

(defvar *are-vector-probe-wide-teddy2* nil
  "Optional 2-char AVX2 Teddy nibble-LUT scanner for (SIMPLE-ARRAY CHARACTER (*)).")

(defvar *are-vector-probe-wide-teddy3* nil
  "Optional 3-char AVX2 Teddy nibble-LUT scanner for (SIMPLE-ARRAY CHARACTER (*)).")

(defvar *are-vector-probe-teddy3* nil
  "Optional 3-byte AVX2 Teddy nibble-LUT scanner for SIMPLE-BASE-STRING.")

(defvar *are-vector-probe-short-teddy3* nil
  "Optional 16-byte AVX 3-byte Teddy scanner for 16..31 candidate starts in SIMPLE-BASE-STRING.")

(declaim (type (or null function) *are-vector-probe-teddy3* *are-vector-probe-short-teddy3*))

(defvar *are-vector-collect-char* nil)

(defvar *are-vector-scan-short-fields* nil
  "Optional scanner for captured fields in a short byte string.")

(defvar *are-vector-probe-char* nil
  "Optional AVX2 single-char finder for short-to-long base and wide strings.")

(declaim (type (or null function) *are-vector-probe-range-lit*
               *are-vector-probe-chars8* *are-vector-probe-run*
               *are-vector-probe-wide-teddy2* *are-vector-probe-wide-teddy3*
               *are-vector-probe-char* *are-vector-collect-char* *are-vector-scan-short-fields*))

(declaim (type (or null function) *are-vector-probe-teddy2* *are-vector-probe-short-teddy2*))

(declaim (type (or null function) *are-vector-probe-two-triples*))

(declaim (type (or null function) *are-vector-probe-pair* *are-swar-probe-pair*))

(declaim (type (or null function) *are-vector-probe-literals*))

(deftype span-word ()
  ;; Non-x86 SBCL only stack-allocates T and FIXNUM vectors (precise control stack).
  #+(and sbcl (or x86 x86-64)) '(unsigned-byte #.sb-vm:n-word-bits)
  #-(and sbcl (or x86 x86-64)) 'fixnum)

(defmacro %string-layout-case (text base wide)
  ;; Some implementations have only one string representation.
  (if (subtypep 'character 'base-char)
      `(progn ,@(cdr wide))
      `(etypecase ,text ,base ,wide)))

(defmacro %with-string-layout (text &body body)
  `(%string-layout-case ,text
                        (simple-base-string ,@body)
                        ((simple-array character (*)) ,@body)))

(defun %make-lock (&optional name)
  (declare (ignorable name))
  #+sbcl (sb-thread:make-mutex :name name)
  #+ccl (ccl:make-lock name)
  #+abcl (list nil)
  #+(and ecl threads) (mp:make-lock :name name)
  #-(or sbcl ccl abcl (and ecl threads)) nil)

(defmacro %with-lock ((lock) &body body)
  #+sbcl `(sb-thread:with-mutex (,lock) ,@body)
  #+abcl `(threads:synchronized-on ,lock ,@body)
  #+ccl `(ccl:with-lock-grabbed (,lock) ,@body)
  #+(and ecl threads) `(mp:with-lock (,lock) ,@body)
  #-(or sbcl ccl abcl (and ecl threads)) `(progn ,lock ,@body))

(defmacro %ensure-cached (place lock &body build)
  ;; SBCL can read a published value without taking the lock. Elsewhere
  ;; synchronize both reads and writes, or build privately without a lock.
  (let ((value (gensym "VALUE")))
    `(if ,lock
         (or #+sbcl (let ((,value ,place))
                      (sb-thread:barrier (:read))
                      ,value)
             (%with-lock (,lock)
               (or ,place
                   (let ((,value (progn ,@build)))
                     #+sbcl (sb-thread:barrier (:write))
                     (setf ,place ,value)))))
         (or ,place (progn ,@build)))))

(defmacro %memory-barrier (kind)
  #+sbcl `(sb-thread:barrier (,kind))
  #-sbcl (declare (ignore kind))
  #-sbcl nil)

;; Keep SAP arguments and results unboxed across the alien call.
;; An out-of-line wrapper can allocate for them on SBCL.
#+(and sbcl linux)
(declaim (inline are-memchr))

#+(and sbcl linux)
(sb-alien:define-alien-routine ("memchr" are-memchr) sb-alien:system-area-pointer
  (bytes sb-alien:system-area-pointer) (code sb-alien:int) (length sb-alien:size-t))

(declaim (inline are-byte-position))

(defun are-byte-position (byte text start end)
  "Seek BYTE in a validated base-string slice."
  ;; The caller bounds the slice; pin TEXT for the foreign read and convert
  ;; the returned pointer back to an offset before unpinning it.
  (declare (type base-char byte) (type simple-base-string text)
           (type fixnum start end)
           (optimize (speed 3) (safety 0)))
  #+(and sbcl linux)
  (when (>= (- end start) 256)
    (return-from are-byte-position
      (sb-sys:with-pinned-objects (text)
        (let* ((data (sb-sys:vector-sap text))
               (hit (are-memchr (sb-sys:sap+ data start) (char-code byte) (- end start))))
          (unless (zerop (sb-sys:sap-int hit))
            (the fixnum (sb-sys:sap- hit data)))))))
  (position byte text :start start :end end))

(declaim (inline are-character-position))

(defun are-character-position (char text start end)
  (declare (type character char) (type simple-string text) (type fixnum start end)
           (optimize (speed 3)))
  (if (and (typep char 'base-char) (typep text 'simple-base-string))
      (are-byte-position char text start end)
      (position char text :start start :end end)))

(defun are-seek-literal (literal text start end poll &optional alternate uppercase other-uppercase)
  "Seek in bounded chunks so a long literal miss remains interruptible."
  (declare (type character literal) (type simple-string text) (type fixnum start end)
           (type (or null character) alternate uppercase other-uppercase)
           (type (or null function) poll) (optimize (speed 3)))
  (when (and poll (< 0 start end) (zerop (logand start 4095)))
    (funcall poll))
  (let* ((probe (when (or alternate uppercase other-uppercase) *are-vector-probe-literals*))
         (c0 (char-code literal))
         (c1 (if alternate (char-code alternate) c0))
         (c2 (if uppercase (char-code uppercase) c0))
         (c3 (if other-uppercase (char-code other-uppercase) c0))
         (use-probe (and probe
                         (or (not (typep text 'simple-base-string))
                             (and (< c0 256) (< c1 256) (< c2 256) (< c3 256))))))
    (loop for position of-type fixnum = start then limit
          for nil = (unless (< position end) (loop-finish))
          for limit of-type fixnum = (if poll
                                         (are-poll-chunk-end position end)
                                         end)
          for tail of-type fixnum = position
          do (when (and use-probe (>= (- limit position) 32))
               (multiple-value-bind (hit rest) (funcall (the function probe) text position limit c0 c1 c2 c3)
                 (when hit (return (the fixnum hit)))
                 (setf tail (the fixnum rest))))
             (let* ((found (are-character-position literal text tail limit))
                    (other (when alternate
                             (are-character-position alternate text tail (or found limit))))
                    (upper (when uppercase
                             (are-character-position uppercase text tail (or other found limit))))
                    (other-upper (when other-uppercase
                                   (are-character-position other-uppercase text tail (or upper other found limit)))))
               (when (or other-upper upper other found)
                 (return (or other-upper upper other found))))
             (when (and poll (< limit end)) (funcall poll)))))

(defmacro are-seek-chunks ((text start end poll
                            &key (position-var (gensym "POS"))
                              (limit-var (gensym "LIMIT"))
                              (tail-var (gensym "TAIL"))
                              probe-cond probe-call
                              (poll-end end)
                              skip-initial-poll
                              (specialize t))
                           &body scalar-tail-form)
  "Scan [START, END) in 4096-character pollable chunks.
When PROBE-CALL is supplied, invoke it on chunks of at least 32 characters
whenever PROBE-COND holds; otherwise (and for the remaining scalar tail)
evaluate SCALAR-TAIL-FORM (specialized for SIMPLE-BASE-STRING and
(SIMPLE-ARRAY CHARACTER (*)) when SPECIALIZE is true). SCALAR-TAIL-FORM
should return a match offset or NIL."
  (let ((hit (gensym "HIT"))
        (rest (gensym "REST")))
    `(progn
       ,@(unless skip-initial-poll
           `((when (and ,poll (< 0 ,start ,poll-end) (zerop (logand ,start 4095)))
               (funcall ,poll))))
       (loop for ,position-var of-type fixnum = ,start then ,limit-var
             for nil = (unless (< ,position-var ,end) (loop-finish))
             for ,limit-var of-type fixnum = (if ,poll (are-poll-chunk-end ,position-var ,end) ,end)
             for ,tail-var of-type fixnum = ,position-var
             do ,@(when probe-call
                    `((when (and ,probe-cond (>= (- ,limit-var ,position-var) 32))
                        (multiple-value-bind (,hit ,rest) ,probe-call
                          (when ,hit (return (the fixnum ,hit)))
                          (setf ,tail-var (the fixnum ,rest))))))
                (let ((,hit ,(if specialize
                                 `(%with-string-layout ,text ,@scalar-tail-form)
                                 `(progn ,@scalar-tail-form))))
                  (when ,hit (return ,hit)))
                (when (and ,poll (< ,limit-var ,poll-end)
                           ,@(unless (eq poll-end end)
                               `((zerop (logand ,limit-var 4095)))))
                  (funcall ,poll))))))

(defun are-seek-literal-pair (text start end c0 c1 delta fold0 fold1 poll)
  "Seek the first offset in [START, END) matching both C0 at i and C1 at i+DELTA."
  (declare (type simple-string text) (type fixnum start end delta)
           (type (unsigned-byte 32) c0 c1) (type (or null function) poll)
           (optimize (speed 3)))
  (let* ((probe (or *are-vector-probe-pair*
                    (and (typep text 'simple-base-string) *are-swar-probe-pair*)))
         (use-probe (and probe
                         (or (not (typep text 'simple-base-string))
                             (and (< c0 256) (< c1 256))))))
    (are-seek-chunks (text start end poll
                           :position-var position :limit-var limit :tail-var tail
                           :probe-cond use-probe
                           :probe-call (funcall (the function probe) text position limit c0 c1 delta fold0 fold1))
      (loop for idx of-type fixnum from tail below limit
            for a = (char-code (char text idx))
            for b = (char-code (char text (the fixnum (+ idx delta))))
            when (and (if fold0 (= (logior a 32) c0) (= a c0))
                      (if fold1 (= (logior b 32) c1) (= b c1)))
              return idx))))

(defun are-seek-bytes8 (text start end bytes poll)
  "Seek the first offset in [START, END) matching any of the 8 ASCII bytes in BYTES."
  (declare (type simple-string text) (type fixnum start end)
           (type (simple-array (unsigned-byte 8) (8)) bytes)
           (type (or null function) poll) (optimize (speed 3)))
  (let ((probe *are-vector-probe-bytes8*)
        (b0 (aref bytes 0)) (b1 (aref bytes 1)) (b2 (aref bytes 2)) (b3 (aref bytes 3))
        (b4 (aref bytes 4)) (b5 (aref bytes 5)) (b6 (aref bytes 6)) (b7 (aref bytes 7)))
    (declare (type (unsigned-byte 8) b0 b1 b2 b3 b4 b5 b6 b7))
    (are-seek-chunks (text start end poll
                           :position-var position :limit-var limit :tail-var tail
                           :probe-cond (and probe (typep text 'simple-base-string))
                           :probe-call (funcall (the function probe) text position limit b0 b1 b2 b3 b4 b5 b6 b7))
      (loop for idx of-type fixnum from tail below limit
            for code = (char-code (char text idx))
            when (or (= code b0) (= code b1) (= code b2) (= code b3)
                     (= code b4) (= code b5) (= code b6) (= code b7))
              return idx))))

(defun are-seek-two-triples (text start end a0 a1 a2 da b0 b1 b2 db poll)
  "Seek the first offset in [START, END) matching either (A0,A1,A2@+DA) or (B0,B1,B2@+DB)."
  (declare (type simple-string text) (type fixnum start end da db)
           (type (unsigned-byte 8) a0 a1 a2 b0 b1 b2)
           (type (or null function) poll) (optimize (speed 3)))
  (let* ((probe *are-vector-probe-two-triples*)
         (len (length text))
         (max-d (max da db))
         (min-d (min da db))
         (simd-end (min end (the fixnum (- len max-d))))
         (tail-end (min end (the fixnum (- len min-d)))))
    (declare (type fixnum len max-d min-d simd-end tail-end))
    (when (<= tail-end start) (return-from are-seek-two-triples nil))
    (or (are-seek-chunks (text start simd-end poll
                               :position-var position :limit-var limit :tail-var tail
                               :poll-end tail-end
                               :probe-cond (and probe (typep text 'simple-base-string))
                               :probe-call (funcall (the function probe) text position limit
                                                    a0 a1 a2 da b0 b1 b2 db))
          (loop for idx of-type fixnum from tail below limit
                for c0 = (char-code (char text idx))
                for c1 = (char-code (char text (the fixnum (1+ idx))))
                when (or (and (= c0 a0) (= c1 a1)
                              (= (char-code (char text (the fixnum (+ idx da)))) a2))
                         (and (= c0 b0) (= c1 b1)
                              (= (char-code (char text (the fixnum (+ idx db)))) b2)))
                  return idx))
        ;; When DA /= DB, check the remaining [MAX(START, SIMD-END), TAIL-END) positions
        ;; where only the shorter branch can still fit inside TEXT.
        (when (/= da db)
          (let ((rem-start (max start simd-end)))
            (declare (type fixnum rem-start))
            (are-seek-chunks (text rem-start tail-end poll
                                   :position-var position :limit-var limit :tail-var tail
                                   :skip-initial-poll t)
              (loop for idx of-type fixnum from tail below limit
                    for c0 = (char-code (char text idx))
                    for c1 = (char-code (char text (the fixnum (1+ idx))))
                    when (or (and (< (the fixnum (+ idx da)) len)
                                  (= c0 a0) (= c1 a1)
                                  (= (char-code (char text (the fixnum (+ idx da)))) a2))
                             (and (< (the fixnum (+ idx db)) len)
                                  (= c0 b0) (= c1 b1)
                                  (= (char-code (char text (the fixnum (+ idx db)))) b2)))
                      return idx)))))))

(defvar *are-swar-probe-teddy2* nil
  "Optional SWAR two-byte fingerprint scanner using the complete prefix plan.")

(declaim (type (or null function) *are-swar-probe-teddy2*))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defconstant +are-base-char-ascii-p+
    (and (not (subtypep 'character 'base-char))
         (or (<= char-code-limit 128)
             (not (typep (code-char 128) 'base-char)))))
  (defconstant +are-base-char-byte-p+
    (and (not (subtypep 'character 'base-char))
         (or (<= char-code-limit 256)
             (not (typep (code-char 256) 'base-char))))))

(defun are-seek-teddy2 (text start end tables poll)
  "Seek the first offset in [START, END) matching a 2-byte (or 3-byte ASCII) Teddy fingerprint."
  (declare (type simple-string text) (type fixnum start end)
           (type simple-vector tables)
           (type (or null function) poll) (optimize (speed 3)))
  (let* ((probe *are-vector-probe-teddy2*)
         (swar *are-swar-probe-teddy2*)
         (lo0 (svref tables 0)) (hi0 (svref tables 1))
         (lo1 (svref tables 2)) (hi1 (svref tables 3))
         (has-masks (>= (length tables) 9))
         (m0 (when has-masks (svref tables 6)))
         (m1 (when has-masks (svref tables 7)))
         (m2 (when has-masks (svref tables 8)))
         (effective-end (min end (length text)))
         (use-simd-swar (and (or probe (and swar (>= (length tables) 6)
                                            (consp (svref tables 4)) (consp (svref tables 5))))
                             (typep text 'simple-base-string)))
         (use-m2 (and (not use-simd-swar) m0 m1 m2))
         (scan-end (if use-m2
                       (the fixnum (- effective-end 2))
                       (the fixnum (1- effective-end)))))
    (declare (type fixnum effective-end scan-end)
             (type (simple-array (unsigned-byte 8) (32)) lo0 hi0 lo1 hi1)
             (type (or null (simple-array (unsigned-byte 8) (128))) m0 m1 m2)
             (ignorable swar))
    (when (<= scan-end start) (return-from are-seek-teddy2 nil))
    (cond
      (use-simd-swar
       (locally (declare (type simple-base-string text))
         (are-seek-chunks (text start scan-end poll
                                :position-var position :limit-var limit :tail-var tail
                                :probe-cond t
                                :specialize nil
                                :probe-call (if probe
                                                (funcall probe text position limit lo0 hi0 lo1 hi1)
                                                (funcall (the function swar) text position limit tables)))
           (loop for idx of-type fixnum from tail below limit
                 for a of-type fixnum = (char-code (schar text idx))
                 for b of-type fixnum = (char-code (schar text (the fixnum (1+ idx))))
                 when (and #.(if +are-base-char-byte-p+ t '(and (< a 256) (< b 256)))
                           (plusp (logand (aref lo0 (logand a 15))
                                          (aref hi0 (ash a -4))
                                          (aref lo1 (logand b 15))
                                          (aref hi1 (ash b -4)))))
                   return idx))))
      ((and m0 m1)
       (are-seek-chunks (text start scan-end poll
                              :position-var position :limit-var limit :tail-var tail
                              :specialize nil)
         (macrolet ((scan-loop (base-p)
                      (let ((check-128 (and base-p +are-base-char-ascii-p+)))
                        `(let ((prev (char-code ,(if base-p '(schar text tail) '(char text tail)))))
                           (declare (type fixnum prev))
                           (loop for idx of-type fixnum from tail below limit
                                 for next-code of-type fixnum
                                   = (char-code ,(if base-p
                                                     '(schar text (the fixnum (1+ idx)))
                                                     '(char text (the fixnum (1+ idx)))))
                                 when (and ,(if check-128 t '(< prev 128))
                                           ,(if check-128 t '(< next-code 128))
                                           (let ((h (logand (aref m0 prev) (aref m1 next-code))))
                                             (declare (type (unsigned-byte 8) h))
                                             (and (plusp h)
                                                  (or (not m2)
                                                      (let ((c2 (char-code ,(if base-p
                                                                                '(schar text (the fixnum (+ idx 2)))
                                                                                '(char text (the fixnum (+ idx 2)))))))
                                                        (declare (type fixnum c2))
                                                        (and ,(if check-128 t '(< c2 128))
                                                             (plusp (logand h (aref m2 c2)))))))))
                                   return idx
                                 do (setf prev next-code))))))
           (%string-layout-case text
                                (simple-base-string (scan-loop t))
                                ((simple-array character (*)) (scan-loop nil))))))
      (t
       (are-seek-chunks (text start scan-end poll
                              :position-var position :limit-var limit :tail-var tail)
         (loop for idx of-type fixnum from tail below limit
               for a of-type fixnum = (char-code (char text idx))
               for b of-type fixnum = (char-code (char text (the fixnum (1+ idx))))
               when (and (< a 256) (< b 256)
                         (plusp (logand (aref lo0 (logand a 15))
                                        (aref hi0 (ash a -4))
                                        (aref lo1 (logand b 15))
                                        (aref hi1 (ash b -4)))))
                 return idx))))))

(defun are-seek-range-lit (text start end low high lit-code poll)
  "Seek the first offset i in [START, END) with TEXT[i] in [LOW, HIGH] and TEXT[i+1] = LIT-CODE."
  (declare (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 8) low high lit-code)
           (type (or null function) poll) (optimize (speed 3)))
  (let* ((probe *are-vector-probe-range-lit*)
         (use-probe (and probe (typep text 'simple-base-string)
                         (<= low high 127) (< lit-code 128)))
         (scan-end (min (1- end) (the fixnum (1- (length text))))))
    (declare (type fixnum scan-end))
    (when (<= scan-end start) (return-from are-seek-range-lit nil))
    (are-seek-chunks (text start scan-end poll
                           :position-var position :limit-var limit :tail-var tail
                           :probe-cond use-probe
                           :probe-call (funcall (the function probe) text position limit low high lit-code))
      (loop for idx of-type fixnum from tail below limit
            for a = (char-code (char text idx))
            for b = (char-code (char text (the fixnum (1+ idx))))
            when (and (<= low a high) (= b lit-code))
              return idx))))

#+(and little-endian 64-bit)
(declaim (inline are-short-literal-find)
         (ftype (function (simple-base-string fixnum fixnum (unsigned-byte 64) (integer 1 8))
                          (values (or null fixnum) &optional))
                are-short-literal-find))

(declaim (inline are-mask-ctz are-mask-ctz64))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defmacro %are-ctz (mask type)
    "Return the trailing zero bit count of nonzero MASK, using a hardware VOP when available."
    (let* (#+sbcl (ctz (find-symbol "COUNT-TRAILING-ZEROS" "SB-KERNEL"))
           #+sbcl (info (and ctz (ignore-errors (sb-int:info :function :info ctz))))
           #+sbcl (has-vop (and info (sb-c::fun-info-templates info)))
           #-sbcl (ctz nil)
           #-sbcl (has-vop nil)
           (m (gensym "MASK-")))
      (if has-vop
          `(,ctz (the ,type ,mask))
          `(let ((,m (the ,type ,mask)))
             (1- (integer-length (logand ,m (logand #xffffffffffffffff (- ,m))))))))))

(defun are-mask-ctz (mask)
  "Return the zero-based bit index of the lowest set bit in nonzero 32-bit MASK."
  (declare (type (unsigned-byte 32) mask) (optimize (speed 3) (safety 0)))
  (%are-ctz mask (integer 1 #xffffffff)))

(defun are-mask-ctz64 (mask)
  "Return the zero-based bit index of the lowest set bit in nonzero 64-bit MASK."
  (declare (type (unsigned-byte 64) mask) (optimize (speed 3) (safety 0)))
  (%are-ctz mask (integer 1 #xffffffffffffffff)))

#+(and sbcl little-endian 64-bit)
(progn
  (defconstant +swar-ones+ #x0101010101010101)
  (defconstant +swar-highs+ #x8080808080808080)
  (defconstant +swar-lows+ #x7f7f7f7f7f7f7f7f)
  (defconstant +swar-fold-bit+ #x2020202020202020)

  (declaim (inline swar-broadcast swar-has-zero swar-eq swar-ascii-eq swar-in-range
                   swar-outside-range swar-first-lane))

  (defun swar-broadcast (byte)
    "Replicate BYTE across all 8 lanes of a 64-bit word."
    (declare (type (unsigned-byte 8) byte) (optimize (speed 3) (safety 0)))
    (logand #xffffffffffffffff (* byte +swar-ones+)))

  (defun swar-has-zero (x)
    "Return a 64-bit mask with bit 7 set in each lane where X has a zero byte (carry-free)."
    (declare (type (unsigned-byte 64) x) (optimize (speed 3) (safety 0)))
    (let ((low-nonzero (logand #xffffffffffffffff
                               (+ (logand x +swar-lows+) +swar-lows+))))
      (logandc1 (logior x low-nonzero) +swar-highs+)))

  (defun swar-eq (word broadcast-byte)
    "Return a 64-bit mask with bit 7 set in each lane matching BROADCAST-BYTE."
    (declare (type (unsigned-byte 64) word broadcast-byte) (optimize (speed 3) (safety 0)))
    (swar-has-zero (logxor word broadcast-byte)))

  (defun swar-ascii-eq (word broadcast-ascii-byte)
    "Return a 64-bit mask with bit 7 set in each ASCII lane matching BROADCAST-ASCII-BYTE.
Caller guarantees bit 7 is 0 in every lane of both WORD and BROADCAST-ASCII-BYTE."
    (declare (type (unsigned-byte 64) word broadcast-ascii-byte) (optimize (speed 3) (safety 0)))
    (let ((x (logxor word broadcast-ascii-byte)))
      (logandc1 (logand #xffffffffffffffff (+ x +swar-lows+)) +swar-highs+)))

  (declaim (inline swar-tail-mask))
  (defun swar-tail-mask (skip)
    (declare (type (integer 0 7) skip) (optimize (speed 3) (safety 0)))
    (logand #xffffffffffffffff (ash +swar-highs+ (the (integer 0 56) (ash skip 3)))))

  (defmacro do-swar-byte-masks ((base mask text start end broadcast &key ascii) &body body)
    "Visit each nonempty byte equality mask of the base-string slice [START, END).
The caller supplies valid bounds and at least eight characters. With ASCII,
all bytes in the slice and the broadcast byte must be below 128.
The final load stays in bounds and masks lanes already visited."
    (let ((cursor (gensym "CURSOR"))
          (stop (gensym "END"))
          (last (gensym "LAST"))
          (last-pair (gensym "LAST-PAIR"))
          (bytes (gensym "BROADCAST"))
          (data (gensym "DATA"))
          (visit (gensym "VISIT"))
          (at (gensym "MASK-AT"))
          (low (gensym "LOW"))
          (high (gensym "HIGH")))
      `(let* ((,cursor ,start)
              (,stop ,end)
              (,last (- ,stop 8))
              ,@(when ascii `((,last-pair (- ,stop 16))))
              (,bytes ,broadcast))
         (declare (type fixnum ,cursor ,stop ,last ,@(when ascii (list last-pair)))
                  (type (unsigned-byte 64) ,bytes))
         (sb-sys:with-pinned-objects (,text)
           (let ((,data (sb-sys:vector-sap ,text)))
             (flet ((,visit (,base ,mask)
                      (declare (type fixnum ,base) (type (unsigned-byte 64) ,mask))
                      (when (plusp ,mask) ,@body))
                    (,at (,base)
                      (declare (type fixnum ,base))
                      (,(if ascii 'swar-ascii-eq 'swar-eq)
                       (sb-sys:sap-ref-64 ,data ,base) ,bytes)))
               (declare (inline ,visit ,at))
               ,@(when ascii
                   `((loop for nil = (unless (<= ,cursor ,last-pair) (loop-finish))
                           for ,low of-type (unsigned-byte 64) = (,at ,cursor)
                           for ,high of-type (unsigned-byte 64) =
                                                                (,at (the fixnum (+ ,cursor 8)))
                           when (plusp (logior ,low ,high))
                             do (,visit ,cursor ,low)
                                (,visit (the fixnum (+ ,cursor 8)) ,high)
                           do (incf ,cursor 16))))
               (loop while (<= ,cursor ,last)
                     do (,visit ,cursor (,at ,cursor))
                        (incf ,cursor 8))
               (when (< ,cursor ,stop)
                 (,visit ,last
                         (logand (,at ,last)
                                 (swar-tail-mask (the (integer 1 7) (- ,cursor ,last))))))))))))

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
    (ash (are-mask-ctz64 mask) -3))

  (defmacro do-swar-mask-hits ((hit base mask) &body body)
    "Visit the matching offsets in MASK from low lane to high lane."
    (let ((remaining (gensym "REMAINING")))
      `(loop with ,remaining of-type (unsigned-byte 64) = ,mask
             for nil = (unless (plusp ,remaining) (loop-finish))
             for ,hit of-type fixnum = (the fixnum (+ ,base (swar-first-lane ,remaining)))
             do ,@body
                (setf ,remaining (logand ,remaining (1- ,remaining))))))

  (defun are-swar-collect-char (text start end code offsets limit)
    "Store ordered offsets of CODE in [START, END), returning NIL if more than LIMIT are found."
    ;; The caller supplies valid bounds and room for LIMIT offsets.  On NIL,
    ;; OFFSETS may contain a partial result and must not be used as a match.
    (declare (type simple-base-string text)
             (type (simple-array fixnum (*)) offsets)
             (type (unsigned-byte 8) code)
             (type fixnum start end limit)
             (optimize (speed 3) (safety 0)))
    (let ((count 0))
      (declare (type fixnum count))
      (flet ((collect-hit (hit)
               (declare (type fixnum hit))
               (when (= count limit) (return-from are-swar-collect-char nil))
               (setf (aref offsets count) hit)
               (incf count)))
        (declare (inline collect-hit))
        (if (>= (- end start) 8)
            (do-swar-byte-masks (base mask text start end (swar-broadcast code))
              (do-swar-mask-hits (hit base mask)
                (collect-hit hit)))
            (loop for pos of-type fixnum from start below end
                  when (= (char-code (char text pos)) code)
                    do (collect-hit pos))))
      count)))

#+(and little-endian 64-bit)
(declaim (inline write-short-field-captures))

#+(and little-endian 64-bit sb-unicode)
(declaim (inline are-swar-short-field-mask))

#+(and little-endian 64-bit sb-unicode)
(defun are-swar-short-field-mask (text start end code)
  "Collect the separator positions in two overlapping 32-byte blocks."
  ;; The caller supplies a valid 32..63-byte slice.  Both loads stay inside
  ;; it, and OR merges the overlapping separator bits at the same offsets.
  (declare (type simple-base-string text)
           (type fixnum start end)
           (type (unsigned-byte 8) code)
           (optimize (speed 3) (safety 0)))
  (let ((size (the (integer 32 63) (- end start)))
        (separator (swar-broadcast code)))
    (declare (type (unsigned-byte 64) separator))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (flet ((lanes (index)
                 (declare (type fixnum index))
                 (let ((bits (swar-ascii-eq (sb-sys:sap-ref-64 data index) separator)))
                   (ldb (byte 8 56) (the (unsigned-byte 64)
                                         (logand #xffffffffffffffff
                                                 (* (ash bits -7) #x0102040810204080)))))))
          (declare (inline lanes))
          (flet ((mask32 (index)
                   (declare (type fixnum index))
                   (logior (lanes index)
                           (ash (lanes (+ index 8)) 8)
                           (ash (lanes (+ index 16)) 16)
                           (ash (lanes (+ index 24)) 24))))
            (declare (inline mask32))
            (logior (mask32 start)
                    (ash (mask32 (- end 32)) (- size 32)))))))))

#+(and little-endian 64-bit)
(defun write-short-field-captures (start end count mask starts ends into-p)
  "Write validated field endpoints from the separator mask."
  (declare (type fixnum start end)
           (type (integer 6 32) count)
           (type (unsigned-byte 64) mask)
           (type (or null simple-vector) starts ends)
           (optimize (speed 3) (safety 0)))
  (let ((starts (or starts (make-array count)))
        (ends (or ends (make-array count)))
        (slot 0)
        (last (1- count)))
    (declare (type fixnum slot last))
    (setf (svref starts 0) start (svref ends last) end)
    (macrolet ((field (remaining delta)
                 `(let ((position (the fixnum (+ start (are-mask-ctz64 ,remaining)))))
                    (setf (svref ends (+ slot ,delta)) position
                          (svref starts (+ slot ,delta 1)) (the fixnum (1+ position))
                          ,remaining (logand ,remaining (1- ,remaining))))))
      (loop while (<= (+ slot 4) last)
            do (field mask 0) (field mask 1) (field mask 2) (field mask 3) (incf slot 4))
      (loop while (< slot last) do (field mask 0) (incf slot)))
    (if into-p
        (values start end count)
        (values start end starts ends))))

#+(and sbcl little-endian 64-bit)
(defun are-short-literal-find (text start end packed width)
  "Search a short base-string slice for a packed literal of up to eight bytes."
  (declare (type simple-base-string text)
           (type (unsigned-byte 64) packed)
           (type fixnum start end)
           (type (integer 1 8) width)
           (optimize (speed 3) (safety 0)))
  (let* ((delta (if (= width 1) 0 1))
         (first (swar-broadcast (ldb (byte 8 0) packed)))
         (second (swar-broadcast (ldb (byte 8 (* delta 8)) packed)))
         (mask (ldb (byte (* width 8) 0) #xffffffffffffffff))
         (limit (- end width))
         (last-word (- end 8))
         (last-pair (- last-word delta)))
    (declare (type (unsigned-byte 64) first second mask)
             (type fixnum limit last-word last-pair))
    (when (minusp last-pair)
      (return-from are-short-literal-find
        (loop for index of-type fixnum from start to limit
              when (loop for byte of-type fixnum below width
                         always (= (ldb (byte 8 (* byte 8)) packed)
                                   (char-code (char text (+ index byte)))))
                return index)))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (flet ((check-block (base skip)
                 (declare (type fixnum base) (type (integer 0 7) skip))
                 (let ((candidates (logand (swar-tail-mask skip)
                                           (swar-eq (sb-sys:sap-ref-64 data base) first))))
                   (declare (type (unsigned-byte 64) candidates))
                   (when (and (plusp candidates) (plusp delta))
                     (setf candidates (logand candidates
                                              (swar-eq (sb-sys:sap-ref-64 data (+ base delta)) second))))
                   (loop for nil = (unless (plusp candidates) (loop-finish))
                         for lane of-type (integer 0 7) = (swar-first-lane candidates)
                         for index of-type fixnum = (+ base lane)
                         while (<= index limit)
                         for word of-type (unsigned-byte 64) =
                                                             (if (<= index last-word)
                                                                 (sb-sys:sap-ref-64 data index)
                                                                 (ash (sb-sys:sap-ref-64 data last-word)
                                                                      (* (the (integer -7 -1) (- last-word index)) 8)))
                         when (= packed (logand mask word))
                           do (return-from are-short-literal-find index)
                         do (setf candidates (logand candidates (1- candidates)))))))
          (declare (inline check-block))
          (loop with full-limit of-type fixnum = (min limit last-pair)
                for index of-type fixnum from start by 8
                while (<= index full-limit)
                do (check-block index 0)
                finally (when (<= index limit)
                          (check-block last-pair (the (integer 0 7) (- index last-pair)))))))))
  nil)

;;; Approximate English/ASCII character frequency ranks (lower = rarer), modeled
;;; on memchr::memmem's byte frequency table. Non-ASCII characters are ranked
;;; rarest (0) since they are sparse in mixed text and uniform in single-script text.
(declaim (type (simple-array (unsigned-byte 8) (128)) *are-ascii-freq-rank*))
(defvar *are-ascii-freq-rank*
  (let ((table (make-array 128 :element-type '(unsigned-byte 8) :initial-element 20)))
    ;; Space and common punctuation
    (setf (aref table 32) 255  ; space
          (aref table 10) 240  ; newline
          (aref table 13) 180
          (aref table 9)  170
          (aref table 46) 150  ; .
          (aref table 44) 150  ; ,
          (aref table 45) 140  ; -
          (aref table 39) 130  ; '
          (aref table 34) 120) ; "
    ;; Digits
    (loop for c from 48 to 57 do (setf (aref table c) 110))
    ;; Lowercase letters (approximate English frequency; rare lowercase letters
    ;; like z/q/x/j/k are rarer than common sentence-initial uppercase letters).
    (loop for (ch . rank) in '((#\e . 250) (#\t . 245) (#\a . 240) (#\o . 235)
                               (#\i . 230) (#\n . 225) (#\s . 220) (#\h . 215)
                               (#\r . 210) (#\d . 200) (#\l . 195) (#\c . 185)
                               (#\u . 180) (#\m . 175) (#\w . 170) (#\f . 165)
                               (#\g . 160) (#\y . 155) (#\p . 150) (#\b . 145)
                               (#\v . 105) (#\k . 65)  (#\j . 55)  (#\x . 50)
                               (#\q . 45)  (#\z . 40))
          do (setf (aref table (char-code ch)) rank))
    ;; Uppercase letters are much rarer than lowercase in prose
    (loop for (ch . rank) in '((#\T . 85) (#\A . 82) (#\S . 80) (#\I . 78)
                               (#\O . 75) (#\H . 72) (#\W . 70) (#\C . 68)
                               (#\M . 66) (#\P . 64) (#\B . 62) (#\E . 60)
                               (#\N . 58) (#\R . 56) (#\D . 54) (#\F . 52)
                               (#\L . 50) (#\G . 48) (#\U . 46) (#\Y . 44)
                               (#\K . 42) (#\V . 40) (#\J . 38) (#\Q . 36)
                               (#\X . 34) (#\Z . 32))
          do (setf (aref table (char-code ch)) rank))
    table))

(declaim (inline are-char-freq-rank))
(defun are-char-freq-rank (char fold)
  (declare (type character char) (optimize (speed 3) (safety 0)))
  (let* ((c (if fold (are-fold-c char) char))
         (code (char-code c)))
    (if (< code 128)
        (aref *are-ascii-freq-rank* code)
        10)))

(defun are-literal-rare-pair (pattern first last fold)
  "Pick two distinct offsets POS0 (rarest) and POS1 (second rarest) in [0, LAST-FIRST)."
  (declare (type simple-string pattern) (type fixnum first last)
           (optimize (speed 3)))
  (let* ((width (- last first))
         (pos0 0)
         (rank0 (are-char-freq-rank (char pattern first) fold))
         (pos1 (1- width))
         (rank1 (are-char-freq-rank (char pattern (1- last)) fold)))
    (declare (type fixnum width pos0 pos1) (type (unsigned-byte 8) rank0 rank1))
    (when (< rank1 rank0)
      (rotatef pos0 pos1)
      (rotatef rank0 rank1))
    (loop for offset of-type fixnum from 1 below (1- width)
          for rank of-type (unsigned-byte 8) = (are-char-freq-rank (char pattern (+ first offset)) fold)
          do (cond ((< rank rank0)
                    (setf pos1 pos0 rank1 rank0
                          pos0 offset rank0 rank))
                   ((< rank rank1)
                    (setf pos1 offset rank1 rank))))
    (values pos0 pos1)))

#+(and sbcl little-endian 64-bit)
(defstruct (are-short-literal (:constructor %make-are-short-literal))
  "Precomputed rare-pair plan for an unanchored ASCII literal of 2..8 bytes."
  (packed 0 :type (unsigned-byte 64) :read-only t)
  (mask 0 :type (unsigned-byte 64) :read-only t)
  (bcast0 0 :type (unsigned-byte 64) :read-only t)
  (bcast1 0 :type (unsigned-byte 64) :read-only t)
  (width 2 :type (integer 2 8) :read-only t)
  (pos0 0 :type (integer 0 7) :read-only t)
  (pos1 1 :type (integer 0 7) :read-only t)
  (max-pos 1 :type (integer 0 7) :read-only t)
  (c0 0 :type (unsigned-byte 8) :read-only t)
  (c1 0 :type (unsigned-byte 8) :read-only t))

#+(and sbcl little-endian 64-bit)
(defun make-are-short-literal (pattern first last)
  "Build a rare-pair short literal plan for ASCII PATTERN[FIRST..LAST) of width 2..8."
  (declare (type simple-string pattern) (type fixnum first last))
  (let* ((width (- last first))
         (packed (loop for index from first below last
                       for shift from 0 by 8
                       sum (ash (char-code (char pattern index)) shift)))
         (mask (ldb (byte (* width 8) 0) #xffffffffffffffff)))
    (multiple-value-bind (pos0 pos1) (are-literal-rare-pair pattern first last nil)
      (let ((c0 (char-code (char pattern (+ first pos0))))
            (c1 (char-code (char pattern (+ first pos1)))))
        (%make-are-short-literal
         :packed packed :mask mask
         :bcast0 (swar-broadcast c0) :bcast1 (swar-broadcast c1)
         :width width :pos0 pos0 :pos1 pos1 :max-pos (max pos0 pos1)
         :c0 c0 :c1 c1)))))

#+(and sbcl little-endian 64-bit)
(defmacro are-sap-ref-short-literal-word (data pos last-word)
  "Load a 64-bit word starting at POS, shifting down from LAST-WORD if POS > LAST-WORD."
  (let ((gdata (gensym "DATA"))
        (gpos (gensym "POS"))
        (glast (gensym "LAST-WORD")))
    `(let ((,gdata ,data)
           (,gpos ,pos)
           (,glast ,last-word))
       (if (<= ,gpos ,glast)
           (sb-sys:sap-ref-64 ,gdata ,gpos)
           (ash (sb-sys:sap-ref-64 ,gdata ,glast)
                (* (the (integer -7 -1) (- ,glast ,gpos)) 8))))))

#+(and sbcl little-endian 64-bit)
(defun are-short-literal-swar-search (plan text start end)
  "Search a validated base-string slice [START, END) using a rare-pair SWAR plan."
  (declare (type are-short-literal plan)
           (type simple-base-string text)
           (type fixnum start end)
           (optimize (speed 3) (safety 0)))
  (let* ((width (are-short-literal-width plan))
         (limit (- end width)))
    (declare (type fixnum limit))
    (when (< limit start)
      (return-from are-short-literal-swar-search nil))
    (let* ((pos0 (are-short-literal-pos0 plan))
           (pos1 (are-short-literal-pos1 plan))
           (max-pos (are-short-literal-max-pos plan))
           (last-word (- end 8))
           (last-pair (- last-word max-pos)))
      (declare (type fixnum last-word last-pair))
      (when (< last-pair start)
        (let ((c0 (are-short-literal-c0 plan))
              (c1 (are-short-literal-c1 plan))
              (packed (are-short-literal-packed plan)))
          (return-from are-short-literal-swar-search
            (loop for index of-type fixnum from start to limit
                  when (and (= (char-code (char text (+ index pos0))) c0)
                            (= (char-code (char text (+ index pos1))) c1)
                            (loop for byte of-type fixnum below width
                                  always (= (ldb (byte 8 (* byte 8)) packed)
                                            (char-code (char text (+ index byte))))))
                    return index))))
      (let ((bcast0 (are-short-literal-bcast0 plan))
            (bcast1 (are-short-literal-bcast1 plan))
            (packed (are-short-literal-packed plan))
            (mask (are-short-literal-mask plan)))
        (sb-sys:with-pinned-objects (text)
          (let ((data (sb-sys:vector-sap text)))
            (flet ((check8 (base skip)
                     (declare (type fixnum base) (type (integer 0 7) skip))
                     (let ((candidates (logand (swar-tail-mask skip)
                                               (swar-eq (sb-sys:sap-ref-64 data (+ base pos0)) bcast0))))
                       (declare (type (unsigned-byte 64) candidates))
                       (when (plusp candidates)
                         (setf candidates (logand candidates
                                                  (swar-eq (sb-sys:sap-ref-64 data (+ base pos1)) bcast1)))
                         (loop while (plusp candidates)
                               for lane of-type (integer 0 7) = (swar-first-lane candidates)
                               for pos of-type fixnum = (+ base lane)
                               while (<= pos limit)
                               for word of-type (unsigned-byte 64) = (are-sap-ref-short-literal-word data pos last-word)
                               when (= packed (logand mask word))
                                 do (return-from are-short-literal-swar-search pos)
                               do (setf candidates (logand candidates (1- candidates))))))))
              (declare (inline check8))
              (loop with full-limit of-type fixnum = (min limit last-pair)
                    for index of-type fixnum from start by 8
                    while (<= index full-limit)
                    do (check8 index 0)
                    finally (when (<= index limit)
                              (check8 last-pair (the (integer 0 7) (- index last-pair))))))))
        nil))))

#+(and sbcl little-endian 64-bit)
(declaim (inline are-short-literal-search))
#+(and sbcl little-endian 64-bit)
(defun are-short-literal-search (plan text start end)
  "Search a validated simple-base-string slice [START, END) with PLAN via SIMD or SWAR."
  (let ((probe *are-vector-probe-short-literal*))
    (if probe
        (funcall (the function probe) plan text start end)
        (are-short-literal-swar-search plan text start end))))

#+(and linux sb-unicode)
(sb-alien:define-alien-routine ("wmemchr" are-wmemchr) sb-alien:system-area-pointer
  (chars sb-alien:system-area-pointer) (code sb-alien:int) (length sb-alien:size-t))

#+(and linux sb-unicode)
(defun are-wide-position (char text start end)
  "Seek a 32-bit character in a validated wide-string slice."
  ;; WMEMCHR counts characters, while SAP offsets count bytes.  TEXT stays
  ;; pinned until the returned pointer has been converted to a character index.
  (declare (type character char) (type (simple-array character (*)) text)
           (type fixnum start end)
           (optimize (speed 3) (safety 0)))
  (sb-sys:with-pinned-objects (text)
    (let* ((data (sb-sys:vector-sap text))
           (hit (are-wmemchr (sb-sys:sap+ data (* 4 start)) (char-code char) (- end start))))
      (unless (zerop (sb-sys:sap-int hit))
        (ash (the fixnum (sb-sys:sap- hit data)) -2)))))

(defun are-bmh-find (text pattern first last start limit fold poll)
  "Portable Boyer-Moore-Horspool search for ASCII-pattern literals on SIMPLE-BASE-STRING.
Returns the first match start in [START, LIMIT], or NIL."
  (declare (type simple-base-string text) (type simple-string pattern)
           (type fixnum first last start limit)
           (type (or null function) poll)
           (optimize (speed 3)))
  (macrolet ((fold-ascii (code)
               (let ((g (gensym "CODE")))
                 `(let ((,g ,code))
                    (declare (type fixnum ,g))
                    (if (<= 65 ,g 90) (the fixnum (+ ,g 32)) ,g)))))
    (let* ((width (the fixnum (- last first)))
           (last-idx (the fixnum (1- width)))
           (skip-table (make-array 128 :element-type '(unsigned-byte 16)
                                       :initial-element (the (unsigned-byte 16) (min width 65535))))
           (pat-last (char-code (char pattern (the fixnum (+ first last-idx)))))
           (pat-last-fold (if fold (fold-ascii pat-last) pat-last))
           (offset start)
           (next-poll (if poll (the fixnum (+ (logand start (lognot 4095)) 4096)) 0))
           (until-poll 4096))
      (declare (dynamic-extent skip-table)
               (type (simple-array (unsigned-byte 16) (128)) skip-table)
               (type fixnum width last-idx pat-last pat-last-fold offset next-poll until-poll))
      (when (and poll (<= start limit) (zerop (logand start 4095)))
        (funcall poll))
      (loop for i of-type fixnum from 0 below last-idx
            for code of-type fixnum = (char-code (char pattern (the fixnum (+ first i))))
            for skip of-type (unsigned-byte 16) = (the (unsigned-byte 16) (min (- last-idx i) 65535))
            do (when (and poll (zerop (decf until-poll)))
                 (funcall poll)
                 (setf until-poll 4096))
               (setf (aref skip-table code) skip)
               (when fold
                 (cond ((<= 65 code 90) (setf (aref skip-table (the fixnum (+ code 32))) skip))
                       ((<= 97 code 122) (setf (aref skip-table (the fixnum (- code 32))) skip)))))
      (macrolet ((verify (polling)
                   `(loop for j of-type fixnum from 0 below last-idx
                          for tc of-type fixnum = (char-code (schar text (the fixnum (+ offset j))))
                          for pc of-type fixnum = (char-code (char pattern (the fixnum (+ first j))))
                          ,@(when polling
                              '(do (when (zerop (decf until-poll))
                                     (funcall poll)
                                     (setf until-poll 4096))))
                          always (if fold
                                     (= (fold-ascii tc) (fold-ascii pc))
                                     (= tc pc)))))
        (loop while (<= offset limit)
              do (when (and poll (>= offset next-poll))
                   (funcall poll)
                   (setf next-poll (the fixnum (+ (logand offset (lognot 4095)) 4096))))
                 (let ((c (char-code (schar text (the fixnum (+ offset last-idx))))))
                   (when (if fold
                             (= (fold-ascii c) pat-last-fold)
                             (= c pat-last))
                     (when (if poll (verify t) (verify nil))
                       (return-from are-bmh-find offset)))
                   (incf offset
                         #.(if +are-base-char-ascii-p+
                               '(the fixnum (aref skip-table c))
                               '(if (< c 128) (the fixnum (aref skip-table c)) width))))))
      nil)))

(defun are-literal-find (text pattern first last ignore-case anchored-start anchored-end poll
                         &optional (subject-start 0) (subject-end (length text)))
  "Return the half-open character offsets of a literal match, or NIL."
  ;; The local scan macro references these bindings after expansion.
  (declare (ignorable pattern poll ignore-case)
           (type simple-string text pattern)
           (type fixnum first last subject-start subject-end)
           (type (or null function) poll)
           (optimize (speed 3)))
  (let* ((width (- last first))
         (last-start (- subject-end width))
         (start (if (and anchored-end (not anchored-start)) last-start subject-start))
         (limit (if (or anchored-start anchored-end) start last-start))
         (seek-p (>= (- limit start) 64))
         (until-poll 4096))
    (declare (type fixnum width last-start start limit until-poll)
             (ignorable seek-p until-poll))
    (when (or (< last-start subject-start)
              (and anchored-start anchored-end (> last-start subject-start)))
      (return-from are-literal-find nil))
    (when (zerop width) (return-from are-literal-find (values start start)))
    #+(and linux sb-unicode)
    (when (and (not (or ignore-case poll)) (>= (- limit start) 16384)
               (<= 2 width 32) (typep text '(simple-array character (*))))
      ;; Use a single character absent from a short sample. On a false
      ;; candidate the ordinary search resumes with its paired filter.
      (let* ((sample-end (+ start 128))
             (offset (loop for index of-type fixnum below width
                           for char = (char pattern (+ first index))
                           unless (position char text :start start :end sample-end)
                             return index)))
        (when offset
          (let ((hit (are-wide-position (char pattern (+ first offset)) text
                                        (+ start offset) (+ limit offset 1))))
            (unless hit (return-from are-literal-find nil))
            (let* ((candidate (- (the fixnum hit) (the fixnum offset)))
                   (end (+ candidate width)))
              (when (string= pattern text :start1 first :end1 last :start2 candidate :end2 end)
                (return-from are-literal-find (values candidate end)))
              (setf start (1+ candidate)))))))
    (macrolet ((matches (fold polling skip-first)
                 `(loop for index of-type fixnum from ,(if skip-first '(1+ first) 'first) below last
                        for target of-type fixnum from ,(if skip-first '(1+ offset) 'offset)
                        ,@(when polling
                            '(do (when (zerop (decf until-poll))
                                   (funcall poll)
                                   (setf until-poll 4096))))
                        always ,(if fold
                                    '(char= (are-fold-c (char pattern index))
                                      (are-fold-c (char text target)))
                                    '(char= (char pattern index) (char text target)))))
               (scan (fold)
                 `(let* ((first-char (char pattern first))
                         (leading (if ,fold (are-fold-c first-char) first-char))
                         (uppercase (are-leading-uppercase leading ,fold))
                         ;; Use paired SWAR probes for short base-string
                         ;; literals that can have dense single-byte candidates.
                         (pair-p (and seek-p (>= width 2)
                                      (or *are-vector-probe-pair*
                                          (and (<= width 4) (typep text 'simple-base-string)
                                               *are-swar-probe-pair*))))
                         (bmh-p (and seek-p
                                     (not *are-vector-probe-pair*)
                                     (not *are-swar-probe-pair*)
                                     (>= width 2)
                                     (<= width (- limit start))
                                     (typep text 'simple-base-string)
                                     (or (and #.+are-base-char-ascii-p+
                                              (typep pattern 'simple-base-string))
                                         (loop for i of-type fixnum from first below last
                                               do (when (and poll (zerop (decf until-poll)))
                                                    (funcall poll)
                                                    (setf until-poll 4096))
                                               always (< (char-code (char pattern i)) 128))))))
                    (cond
                      (bmh-p
                       (let ((hit (are-bmh-find text pattern first last start limit ,fold poll)))
                         (when hit
                           (values (the fixnum hit) (the fixnum (+ (the fixnum hit) width))))))
                      (pair-p
                       (multiple-value-bind (pos0 pos1) (are-literal-rare-pair pattern first last ,fold)
                         (declare (type fixnum pos0 pos1))
                         (let* ((ch0 (char pattern (+ first pos0)))
                                (ch1 (char pattern (+ first pos1)))
                                (c0 (char-code (if ,fold (are-fold-c ch0) ch0)))
                                (c1 (char-code (if ,fold (are-fold-c ch1) ch1)))
                                (fold0 (and ,fold (<= 97 c0 122)))
                                (fold1 (and ,fold (<= 97 c1 122)))
                                (delta (- pos1 pos0)))
                           (declare (type (unsigned-byte 32) c0 c1) (type fixnum delta))
                           (loop for offset of-type fixnum from start to limit
                                 do (when (and poll (zerop (logand offset 4095))) (funcall poll))
                                 when (and (let ((a (char-code (char text (the fixnum (+ offset pos0)))))
                                                 (b (char-code (char text (the fixnum (+ offset pos1))))))
                                             (or (and (if fold0 (= (logior a 32) c0) (= a c0))
                                                      (if fold1 (= (logior b 32) c1) (= b c1)))
                                                 (let ((hit (are-seek-literal-pair
                                                             text
                                                             (the fixnum (+ (the fixnum (1+ offset)) pos0))
                                                             (the fixnum (+ (the fixnum (1+ limit)) pos0))
                                                             c0 c1 delta fold0 fold1 poll)))
                                                   (unless hit (return))
                                                   (setf offset (the fixnum (- (the fixnum hit) pos0))))))
                                           (if poll (matches ,fold t nil) (matches ,fold nil nil)))
                                   return (values offset (the fixnum (+ offset width)))))))
                      (t
                       (loop for offset of-type fixnum from start to limit
                             do (when (and poll (zerop (logand offset 4095))) (funcall poll))
                             when (and (or (not (are-leading-literal-miss-p (char text offset)
                                                                            leading nil uppercase))
                                           (and seek-p
                                                (setf offset
                                                      (or (are-seek-literal leading text (1+ offset)
                                                                            (1+ limit) poll nil uppercase)
                                                          (return)))))
                                       (if poll (matches ,fold t t) (matches ,fold nil t)))
                               return (values offset (the fixnum (+ offset width))))))))
               (dispatch ()
                 '(if ignore-case (scan t) (scan nil))))
      (%with-string-layout text
        (dispatch)))))

(declaim (inline are-literal-pattern))
(defun are-literal-pattern (pattern ignore-case &optional newline-stop newline-anchor expanded)
  "Return literal bounds, fold and anchor flags, or a diagnostic or NIL.
The bounds index PATTERN; callers retaining them must retain the pattern too."
  (multiple-value-bind (first syntax fold newline-stop newline-anchor expanded)
      (are-prefix pattern ignore-case newline-stop newline-anchor expanded)
    (declare (ignore newline-stop))
    (when (stringp first)
      (return-from are-literal-pattern first))
    (unless (or (eq syntax :quote)
                (and (member syntax '(:advanced :extended))
                     (not expanded) (not newline-anchor)))
      (return-from are-literal-pattern nil))
    (let* ((last (length pattern))
           (anchored-start (and (not (eq syntax :quote)) (< first last)
                                (char= (char pattern first) #\^)))
           (anchored-end (and (not (eq syntax :quote))
                              (< (if anchored-start (1+ first) first) last)
                              (char= (char pattern (1- last)) #\$))))
      (when anchored-start (incf first))
      (when anchored-end (decf last))
      (unless (or (eq syntax :quote)
                  (loop for index from first below last
                        never (find (char pattern index) "*+?{|()[.^$\\")))
        (return-from are-literal-pattern nil))
      (values first last fold anchored-start anchored-end))))

(declaim (inline are-execute-literal))
(defun are-execute-literal (text pattern first last fold anchored-start anchored-end span poll)
  (when poll (funcall poll))
  (multiple-value-bind (start end)
      (are-literal-find text pattern first last fold anchored-start anchored-end poll)
    (when (and span start)
      (setf (aref span 0) start (aref span 1) end))
    (values (not (null start)) t)))

(defun are-literal-exec (text pattern span ignore-case poll)
  "Try the literal matcher. Return match status and whether it handled PATTERN.
SPAN, when supplied, receives the two character offsets on a successful match.
The third value is a diagnostic if the prefix is invalid."
  (unless (and (typep text 'simple-string) (typep pattern 'simple-string)
               (<= (length pattern) 256))
    (return-from are-literal-exec (values nil nil)))
  (multiple-value-bind (first last fold anchored-start anchored-end)
      (are-literal-pattern pattern ignore-case)
    (cond ((null first) (values nil nil))
          ((stringp first)
           (when poll (funcall poll))
           (values nil t first))
          (t (are-execute-literal text pattern first last fold anchored-start anchored-end span poll)))))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defconstant +are-dot+ #x80000000)
  (defconstant +are-non-newline+ #x80000001)
  (defconstant +are-digit+ #x80000002)
  (defconstant +are-non-digit+ #x80000003)
  (defconstant +are-space+ #x80000004)
  (defconstant +are-non-space+ #x80000005)
  (defconstant +are-word+ #x80000006)
  (defconstant +are-non-word+ #x80000007)
  (defconstant +are-never+ #x80000008))

(declaim (inline are-escape-atom))
(defun are-escape-atom (code)
  "Convert a decoded character escape CODE to an atom value.
Literal codes at or above CHAR-CODE-LIMIT cannot match a character and
may collide with packed atom tag bits (bits 28-30). Map them to the
consuming non-matching atom +ARE-NEVER+."
  (declare (type (unsigned-byte 32) code))
  (if (and (>= code char-code-limit) (< code +are-dot+))
      +are-never+
      code))

(defun are-hex-escape (pattern start minimum maximum)
  "Read the hexadecimal form of an ARE character escape."
  (declare (type simple-string pattern) (type fixnum start minimum maximum))
  (let ((value 0)
        (end start)
        (limit (min (length pattern) (+ start maximum))))
    (loop for code = (if (< end limit) (char-code (char pattern end)) (loop-finish))
          for digit = (cond ((<= 48 code 57) (- code 48))
                            ((<= 65 code 70) (- code 55))
                            ((<= 97 code 102) (- code 87)))
          while digit
          do (setf value (ldb (byte 32 0) (+ (* value 16) digit)))
             (incf end))
    (when (and (>= (- end start) minimum) (<= value #x7ffffffe))
      (values value end))))

(defun are-numeric-escape (pattern position capture-count)
  "Return the code or reference, next offset, and whether it is a reference."
  (let ((length (length pattern)))
    (unless (char= (char pattern position) #\0)
      ;; Like lexdigits(), accumulate in the unsigned C character width.
      (let ((value 0)
            (end position))
        (loop for nil = (unless (< end (min length (+ position 255))) (loop-finish))
              for digit = (- (char-code (char pattern end)) 48)
              while (<= 0 digit 9)
              do (setf value (ldb (byte 32 0) (+ (* value 10) digit)))
                 (incf end))
        (when (or (= end (1+ position)) (<= 1 value capture-count))
          (return-from are-numeric-escape (values value end t)))))
    (let ((value 0)
          (end position))
      (loop for nil = (unless (< end (min length (+ position 3))) (loop-finish))
            for digit = (- (char-code (char pattern end)) 48)
            for candidate = (if (<= 0 digit 7) (+ (* value 8) digit) (loop-finish))
            while (<= candidate 255)
            do (setf value candidate)
               (incf end))
      (unless (= end position)
        (values value end nil)))))

(defun are-character-escape (pattern position syntax &optional (capture-count 0))
  "Decode a consuming escape. Return NIL for assertions, backrefs or errors."
  (when (= position (length pattern)) (return-from are-character-escape nil))
  (let* ((character (char pattern position))
         (code (char-code character))
         (next (1+ position)))
    (when (or (eq syntax :extended)
              (not (or (<= 65 code 90) (<= 97 code 122) (<= 48 code 57))))
      (return-from are-character-escape (values code next)))
    (case character
      ((#\0 #\1 #\2 #\3 #\4 #\5 #\6 #\7 #\8 #\9)
       (multiple-value-bind (value end reference) (are-numeric-escape pattern position capture-count)
         (unless reference (values value end))))
      (#\c (when (< next (length pattern))
             (values (logand (char-code (char pattern next)) 31) (1+ next))))
      (#\u (are-hex-escape pattern next 4 4))
      (#\U (are-hex-escape pattern next 8 8))
      (#\x (are-hex-escape pattern next 1 255))
      (otherwise
       (values (case character
                 (#\a 7) (#\b 8) (#\B 92) (#\e 27) (#\f 12)
                 (#\n 10) (#\r 13) (#\t 9) (#\v 11)
                 (#\d +are-digit+) (#\D +are-non-digit+)
                 (#\s +are-space+) (#\S +are-non-space+)
                 (#\w +are-word+) (#\W +are-non-word+))
               next)))))

(defconstant +are-compile-work-limit+ 4096)

(defun are-skip-expanded-space (pattern start)
  "Skip ARE expanded-mode whitespace and line comments outside character classes."
  (declare (type simple-string pattern) (type fixnum start))
  (let ((end (length pattern)))
    (loop
      (loop while (and (< start end)
                       (let ((code (char-code (char pattern start))))
                         (or (<= 9 code 13) (= code 32))))
            do (incf start))
      (unless (and (< start end) (char= (char pattern start) #\#))
        (return start))
      (setf start (or (position #\Newline pattern :start start) end)))))

(defun are-skip-regex-comments (pattern start syntax expanded)
  "Skip whitespace and comments between regex tokens."
  (declare (type simple-string pattern) (type fixnum start))
  (let ((end (length pattern)))
    (loop
      (when expanded (setf start (are-skip-expanded-space pattern start)))
      (unless (and (eq syntax :advanced) (<= (+ start 3) end)
                   (char= (char pattern start) #\()
                   (string= "(?#" pattern :start2 start :end2 (+ start 3)))
        (return start))
      ;; PostgreSQL lets an inline comment end at EOF.
      (let ((close (position #\) pattern :start (+ start 3))))
        (setf start (if close (1+ close) end))))))

(defun are-fixed-repeat-count (pattern open syntax &optional expanded)
  "Read an exact bound after a fixed-width atom or group."
  (declare (type simple-string pattern) (type fixnum open))
  (let ((index (1+ open))
        (limit (length pattern)))
    (flet ((decimal ()
             (when expanded (setf index (are-skip-expanded-space pattern index)))
             (let ((first index)
                   (count 0))
               (loop for digit = (if (< index limit) (- (char-code (char pattern index)) 48) (loop-finish))
                     while (<= 0 digit 9)
                     do (setf count (+ (* 10 count) digit))
                        (when (> count 255) (return-from are-fixed-repeat-count nil))
                        (incf index)
                        (when expanded (setf index (are-skip-expanded-space pattern index))))
               (when (> index first) count))))
      (let ((count (decimal)))
        (when (and count (< index limit) (char= (char pattern index) #\,))
          (incf index)
          (unless (eql count (decimal)) (return-from are-fixed-repeat-count nil)))
        (when (and count
                   (if (eq syntax :basic)
                       (and (< (1+ index) limit) (char= (char pattern index) #\\)
                            (char= (char pattern (1+ index)) #\}))
                       (and (< index limit) (char= (char pattern index) #\}))))
          (incf index (if (eq syntax :basic) 2 1))
          (when (and (eq syntax :advanced) (< index limit)
                     (char= (char pattern index) #\?))
            (incf index))
          (values count index))))))

;; Inclusive code point ranges under the C collation. The control class
;; includes C1 controls, as in regc_locale.c's locale-independent definition.
(defparameter +are-class-ranges+
  '(("alnum" (48 . 57) (65 . 90) (97 . 122))
    ("alpha" (65 . 90) (97 . 122))
    ("ascii" (0 . 127))
    ("blank" (9 . 9) (32 . 32))
    ("cntrl" (0 . 31) (127 . 159))
    ("digit" (48 . 57))
    ("graph" (33 . 126))
    ("lower" (97 . 122))
    ("print" (32 . 126))
    ("punct" (33 . 47) (58 . 64) (91 . 96) (123 . 126))
    ("space" (9 . 13) (32 . 32))
    ("upper" (65 . 90))
    ("word" (48 . 57) (65 . 90) (95 . 95) (97 . 122))
    ("xdigit" (48 . 57) (65 . 70) (97 . 102))))

(defconstant +are-bracket-union-words+ 5)

(declaim (type (simple-array (unsigned-byte 32) (* 5)) +are-class-membership+))
(defparameter +are-class-membership+
  (let ((table (make-array (list (length +are-class-ranges+) +are-bracket-union-words+)
                           :element-type '(unsigned-byte 32) :initial-element 0)))
    (loop for (nil . ranges) in +are-class-ranges+
          for class from 0
          do (dolist (range ranges)
               (loop for code from (car range) to (cdr range)
                     for word = (ash code -5)
                     do (setf (aref table class word)
                              (logior (aref table class word) (ash 1 (logand code 31)))))))
    table))

(defconstant +are-packed-posix-class+ #x20000000)

(defun are-fixed-posix-class (pattern start)
  "Read one POSIX class token."
  (let* ((name-start (+ start 2))
         (name-end (search ":]" pattern :start2 name-start)))
    (when name-end
      (loop for (name . nil) in +are-class-ranges+
            for index from 0
            when (string= name pattern :start2 name-start :end2 name-end)
              return (values index (+ name-end 2))))))

(defconstant +are-packed-bracket+ #x40000000)

(defun are-pack-bracket (low high pair flags)
  (logior +are-packed-bracket+ low (ash high 7) (if pair (ash 1 14) 0) flags))

(defun are-fixed-bracket (pattern start fold newline-stop)
  "Pack one POSIX class, an ASCII range, or up to two ASCII literals."
  (declare (type simple-string pattern) (type fixnum start))
  (let* ((end (length pattern))
         (negated (and (< start end) (char= (char pattern start) #\^)))
         (index (if negated (1+ start) start)))
    (let ((flags (logior (if negated (ash 1 15) 0)
                         (if (and negated newline-stop) (ash 1 16) 0)
                         (if fold (ash 1 17) 0))))
      (when (and (< (1+ index) end) (char= (char pattern index) #\[)
                 (char= (char pattern (1+ index)) #\:))
        (multiple-value-bind (class next) (are-fixed-posix-class pattern index)
          (return-from are-fixed-bracket
            (when (and class (< next end) (char= (char pattern next) #\]))
              (values (logior +are-packed-posix-class+ flags class) (1+ next))))))
      (flet ((endpoint (position)
               (when (< position end)
                 (let ((character (char pattern position)))
                   (unless (find character "[]-\\")
                     (let ((code (char-code character)))
                       (when (< code 128) code)))))))
        (let ((low (endpoint index))
              (high nil)
              (pair nil))
          (unless low (return-from are-fixed-bracket nil))
          (incf index)
          (when (>= index end) (return-from are-fixed-bracket nil))
          (cond ((char= (char pattern index) #\]) (setf high low))
                ((char= (char pattern index) #\-)
                 (setf high (endpoint (1+ index)))
                 (unless (and high (<= low high)) (return-from are-fixed-bracket nil))
                 (incf index 2))
                (t
                 (setf high (endpoint index) pair t)
                 (unless high (return-from are-fixed-bracket nil))
                 (incf index)))
          (when (and (< index end) (char= (char pattern index) #\]))
            (values (are-pack-bracket low high pair flags)
                    (1+ index))))))))

(declaim (inline are-fixed-bracket-p are-fixed-bracket-result-p are-fixed-posix-class-p))
(defun are-fixed-bracket-result-p (atom code inside)
  (if (logbitp 15 atom)
      (and (not inside) (or (not (logbitp 16 atom)) (/= code 10)))
      inside))

(defun are-fixed-bracket-p (atom code)
  (declare (type (unsigned-byte 32) atom code))
  (let* ((low (ldb (byte 7 0) atom))
         (high (ldb (byte 7 7) atom))
         (upper (if (and (logbitp 17 atom) (<= 97 code 122)) (- code 32) code))
         (inside (if (logbitp 14 atom)
                     (or (= code low) (= code high) (= upper low) (= upper high))
                     (or (<= low code high) (<= low upper high)))))
    (are-fixed-bracket-result-p atom code inside)))

(defun are-fixed-posix-class-p (atom code)
  (declare (type (unsigned-byte 32) atom code))
  (let* ((class (ldb (byte 4 0) atom))
         (inside
           (and (< code 160)
                (or (logbitp (logand code 31) (aref +are-class-membership+ class (ash code -5)))
                    (and (logbitp 17 atom) (<= 97 code 122)
                         (logbitp (logand code 31) (aref +are-class-membership+ class (1- (ash code -5)))))))))
    (are-fixed-bracket-result-p atom code inside)))

;; Bitmap payloads occupy the tail of the caller's packed atom workspace.
(defconstant +are-packed-bracket-union+ #x10000000)

;; ASCII collating-element names from src/backend/regex/regc_locale.c.
;; The table is expressed in character codes for the Lisp parser.
;; Copyright (c) 1998 by Scriptics Corporation.
;;
;; This software is copyrighted by the Regents of the University of
;; California, Sun Microsystems, Inc., Scriptics Corporation, ActiveState
;; Corporation and other parties.  The following terms apply to all files
;; associated with the software unless explicitly disclaimed in
;; individual files.
;;
;; The authors hereby grant permission to use, copy, modify, distribute,
;; and license this software and its documentation for any purpose, provided
;; that existing copyright notices are retained in all copies and that this
;; notice is included verbatim in any distributions. No written agreement,
;; license, or royalty fee is required for any of the authorized uses.
;; Modifications to this software may be copyrighted by their authors
;; and need not follow the licensing terms described here, provided that
;; the new terms are clearly indicated on the first page of each file where
;; they apply.
;;
;; IN NO EVENT SHALL THE AUTHORS OR DISTRIBUTORS BE LIABLE TO ANY PARTY
;; FOR DIRECT, INDIRECT, SPECIAL, INCIDENTAL, OR CONSEQUENTIAL DAMAGES
;; ARISING OUT OF THE USE OF THIS SOFTWARE, ITS DOCUMENTATION, OR ANY
;; DERIVATIVES THEREOF, EVEN IF THE AUTHORS HAVE BEEN ADVISED OF THE
;; POSSIBILITY OF SUCH DAMAGE.
;;
;; THE AUTHORS AND DISTRIBUTORS SPECIFICALLY DISCLAIM ANY WARRANTIES,
;; INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY,
;; FITNESS FOR A PARTICULAR PURPOSE, AND NON-INFRINGEMENT.  THIS SOFTWARE
;; IS PROVIDED ON AN "AS IS" BASIS, AND THE AUTHORS AND DISTRIBUTORS HAVE
;; NO OBLIGATION TO PROVIDE MAINTENANCE, SUPPORT, UPDATES, ENHANCEMENTS, OR
;; MODIFICATIONS.
;;
;; GOVERNMENT USE: If you are acquiring this software on behalf of the
;; U.S. government, the Government shall have only "Restricted Rights"
;; in the software and related documentation as defined in the Federal
;; Acquisition Regulations (FARs) in Clause 52.227.19 (c) (2).  If you
;; are acquiring the software on behalf of the Department of Defense, the
;; software shall be classified as "Commercial Computer Software" and the
;; Government shall have only "Restricted Rights" as defined in Clause
;; 252.227-7013 (c) (1) of DFARs.  Notwithstanding the foregoing, the
;; authors grant the U.S. Government and others acting in its behalf
;; permission to use and distribute the software in accordance with the
;; terms specified in this license.
;;

(defparameter +are-collating-names+
  '(("NUL" . 0) ("SOH" . 1) ("STX" . 2)
    ("ETX" . 3) ("EOT" . 4) ("ENQ" . 5)
    ("ACK" . 6) ("BEL" . 7) ("alert" . 7)
    ("BS" . 8) ("backspace" . 8) ("HT" . 9)
    ("tab" . 9) ("LF" . 10) ("newline" . 10)
    ("VT" . 11) ("vertical-tab" . 11) ("FF" . 12)
    ("form-feed" . 12) ("CR" . 13) ("carriage-return" . 13)
    ("SO" . 14) ("SI" . 15) ("DLE" . 16)
    ("DC1" . 17) ("DC2" . 18) ("DC3" . 19)
    ("DC4" . 20) ("NAK" . 21) ("SYN" . 22)
    ("ETB" . 23) ("CAN" . 24) ("EM" . 25)
    ("SUB" . 26) ("ESC" . 27) ("IS4" . 28)
    ("FS" . 28) ("IS3" . 29) ("GS" . 29)
    ("IS2" . 30) ("RS" . 30) ("IS1" . 31)
    ("US" . 31) ("space" . 32) ("exclamation-mark" . 33)
    ("quotation-mark" . 34) ("number-sign" . 35) ("dollar-sign" . 36)
    ("percent-sign" . 37) ("ampersand" . 38) ("apostrophe" . 39)
    ("left-parenthesis" . 40) ("right-parenthesis" . 41) ("asterisk" . 42)
    ("plus-sign" . 43) ("comma" . 44) ("hyphen" . 45)
    ("hyphen-minus" . 45) ("period" . 46) ("full-stop" . 46)
    ("slash" . 47) ("solidus" . 47) ("zero" . 48)
    ("one" . 49) ("two" . 50) ("three" . 51)
    ("four" . 52) ("five" . 53) ("six" . 54)
    ("seven" . 55) ("eight" . 56) ("nine" . 57)
    ("colon" . 58) ("semicolon" . 59) ("less-than-sign" . 60)
    ("equals-sign" . 61) ("greater-than-sign" . 62) ("question-mark" . 63)
    ("commercial-at" . 64) ("left-square-bracket" . 91) ("backslash" . 92)
    ("reverse-solidus" . 92) ("right-square-bracket" . 93) ("circumflex" . 94)
    ("circumflex-accent" . 94) ("underscore" . 95) ("low-line" . 95)
    ("grave-accent" . 96) ("left-brace" . 123) ("left-curly-bracket" . 123)
    ("vertical-line" . 124) ("right-brace" . 125) ("right-curly-bracket" . 125)
    ("tilde" . 126) ("DEL" . 127)))

(defun are-collating-code (pattern start end)
  (if (= (1+ start) end)
      (char-code (char pattern start))
      (cdr (find-if (lambda (entry) (string= (car entry) pattern :start2 start :end2 end))
                    +are-collating-names+))))

(defun are-collating-element (pattern open &optional (length (length pattern)))
  "Read one C collation element or equivalence element."
  (let* ((delimiter (char pattern (1+ open)))
         (start (+ open 2))
         (end (loop for index from start below (1- length)
                    when (and (char= (char pattern index) delimiter)
                              (char= (char pattern (1+ index)) #\]))
                      return index))
         (code (when end (are-collating-code pattern start end))))
    (when code (values code (+ end 2) (char= delimiter #\=)))))

(defun are-fixed-bracket-union (pattern start syntax fold newline-stop capture-count atoms storage minimum-storage)
  "Compile bracket members into an ASCII bitmap and optional Unicode intervals."
  (declare (type simple-string pattern) (type fixnum start storage minimum-storage)
           (type (simple-array (unsigned-byte 32) (*)) atoms))
  (let* ((end (length pattern))
         (negated (and (< start end) (char= (char pattern start) #\^)))
         (index (if negated (1+ start) start))
         (outside nil)
         ;; The bitmap starts at STORAGE. When intervals are present, their
         ;; count and endpoint pairs occupy the words immediately below it.
         (tail storage)
         (intervals 0))
    (fill atoms 0 :start storage :end (+ storage +are-bracket-union-words+))
    (flet ((include-code (code)
             (let ((word (+ storage (ash code -5))))
               (setf (aref atoms word) (logior (aref atoms word) (ash 1 (logand code 31))))))
           (include-interval (low high)
             (when (zerop intervals) (decf tail))
             (decf tail 2)
             (when (< tail minimum-storage) (return-from are-fixed-bracket-union nil))
             (setf (aref atoms tail) low
                   (aref atoms (1+ tail)) high)
             (incf intervals))
           (include-class (class complement)
             (when complement (setf outside t))
             (dotimes (word +are-bracket-union-words+)
               (let* ((slot (+ storage word))
                      (bits (aref +are-class-membership+ class word)))
                 (setf (aref atoms slot)
                       (logior (aref atoms slot) (if complement (logxor bits #xffffffff) bits))))))
           (endpoint (position)
             (when (< position end)
               (let* ((character (char pattern position))
                      (next (1+ position)))
                 (cond
                   ((and (eq syntax :advanced) (char= character #\\))
                    (multiple-value-bind (code after)
                        (are-character-escape pattern next syntax capture-count)
                      (cond ((and code (< code char-code-limit)) (values code after))
                            (code
                             (let* ((name
                                      (case code
                                        ((#.+are-digit+ #.+are-non-digit+) "digit")
                                        ((#.+are-space+ #.+are-non-space+) "space")
                                        ((#.+are-word+ #.+are-non-word+) "word")))
                                    (class (position name +are-class-ranges+ :key #'first :test #'equal)))
                               (when class
                                 (values class after
                                         (if (member code '(#.+are-non-digit+ #.+are-non-space+ #.+are-non-word+))
                                             :complement :class))))))))
                   ((and (char= character #\[) (< next end)
                         (find (char pattern next) ".="))
                    (multiple-value-bind (code after equivalent)
                        (are-collating-element pattern position)
                      (when (and code (< code char-code-limit)) (values code after equivalent))))
                   ((and (char= character #\[) (< next end)
                         (char= (char pattern next) #\:))
                    nil)
                   (t
                    (let ((code (char-code character)))
                      (when (< code char-code-limit) (values code next)))))))))
      (loop for first = t then nil
            for character = (if (< index end) (char pattern index) (loop-finish))
            do (cond
                 ((and (not first) (char= character #\]))
                  (when (plusp intervals) (setf (aref atoms (1- storage)) intervals))
                  (return-from are-fixed-bracket-union
                    (values (logior +are-packed-bracket-union+ storage
                                    (if (plusp intervals) (ash 1 23) 0)
                                    (if outside (ash 1 24) 0)
                                    (if negated (ash 1 25) 0)
                                    (if (and negated newline-stop) (ash 1 26) 0)
                                    (if fold (ash 1 27) 0))
                            (1+ index) tail)))
                 ((and (char= character #\[) (< (1+ index) end)
                       (char= (char pattern (1+ index)) #\:))
                  (multiple-value-bind (class next) (are-fixed-posix-class pattern index)
                    (unless class (return-from are-fixed-bracket-union nil))
                    (include-class class nil)
                    (setf index next)))
                 (t
                  (when (and (not first) (char= character #\-)
                             (< (1+ index) end) (char/= (char pattern (1+ index)) #\]))
                    (return-from are-fixed-bracket-union nil))
                  (multiple-value-bind (low next kind) (endpoint index)
                    (unless low (return-from are-fixed-bracket-union nil))
                    (setf index next)
                    (if (and (< (1+ index) end) (char= (char pattern index) #\-)
                             (char/= (char pattern (1+ index)) #\]))
                        (progn
                          (when (or kind
                                    (and (char= (char pattern (1+ index)) #\-)
                                         (or (>= (+ index 2) end)
                                             (char/= (char pattern (+ index 2)) #\]))))
                            (return-from are-fixed-bracket-union nil))
                          (multiple-value-bind (high after upper-equivalent) (endpoint (1+ index))
                            (unless (and high (not upper-equivalent) (<= low high))
                              (return-from are-fixed-bracket-union nil))
                            (loop for code from low to (min high 159) do (include-code code))
                            (when (>= high 160) (include-interval (max low 160) high))
                            (setf index after)))
                        (case kind
                          (:class (include-class low nil))
                          (:complement (include-class low t))
                          (otherwise (if (< low 160) (include-code low) (include-interval low low))))))))))))

(declaim (inline are-fixed-bracket-union-p))
(defun are-fixed-bracket-union-p (atom code atoms)
  (declare (type (unsigned-byte 32) atom code)
           (type (simple-array (unsigned-byte 32) (*)) atoms))
  (let* ((storage (ldb (byte 23 0) atom))
         (inside
           (if (>= code 160)
               (or (logbitp 24 atom)
                   (and (logbitp 23 atom)
                        (loop for index of-type fixnum downfrom (- storage 3) by 2
                              repeat (aref atoms (1- storage))
                                thereis (<= (aref atoms index) code (aref atoms (1+ index))))))
               (or (logbitp (logand code 31) (aref atoms (+ storage (ash code -5))))
                   (and (logbitp 27 atom) (<= 97 code 122)
                        (logbitp (logand code 31) (aref atoms (+ storage (1- (ash code -5))))))))))
    (if (logbitp 25 atom)
        (and (not inside) (or (not (logbitp 26 atom)) (/= code 10)))
        inside)))

(defun are-fixed-compile (pattern first syntax fold newline-stop newline-anchor atoms &optional expanded)
  "Compile a sequence of consuming atoms with optional outer anchors.
Return its width and anchors, or NIL if another matcher must handle it."
  (declare (type simple-string pattern)
           (type fixnum first)
           (type (simple-array (unsigned-byte 32) (*)) atoms))
  (let ((index first)
        (last (length pattern))
        (basic (eq syntax :basic))
        (width 0)
        (scratch-end (length atoms))
        (groups 0)
        (capture-count 0)
        (capture-start nil)
        (capture-end nil)
        (anchored-start nil)
        (anchored-end nil))
    (setf index (are-skip-regex-comments pattern index syntax expanded))
    (when (and (< index last) (char= (char pattern index) #\^))
      (setf anchored-start (if newline-anchor :line :string))
      (incf index))
    (when (and (eq syntax :advanced) (<= (+ index 2) last)
               (not anchored-start)
               (char= (char pattern index) #\\)
               (char= (char pattern (1+ index)) #\A))
      (setf anchored-start :string)
      (incf index 2))
    (labels ((compile-sequence (in-group)
               (loop for character = (progn
                                       (setf index (are-skip-regex-comments pattern index syntax expanded))
                                       (if (< index last) (char pattern index) (loop-finish)))
                     for escaped = (and basic (char= character #\\))
                     for begin = width
                     for group-start = groups
                     for captures-before = capture-count
                     do (incf index)
                        (when escaped
                          (when (= index last) (return-from are-fixed-compile nil))
                          (setf character (char pattern index))
                          (incf index))
                        (cond
                          ((and (or (not basic) escaped) (char= character #\)))
                           (if in-group
                               (return-from compile-sequence nil)
                               (return-from are-fixed-compile nil)))
                          ((and (or (not basic) escaped) (char= character #\())
                           (let ((capturing (or basic (= index last) (char/= (char pattern index) #\?))))
                             (if capturing
                                 (incf capture-count)
                                 (progn
                                   (unless (and (eq syntax :advanced) (< (1+ index) last)
                                                (char= (char pattern (1+ index)) #\:))
                                     (return-from are-fixed-compile nil))
                                   (incf index 2)))
                             (incf groups)
                             (compile-sequence t)
                             (when (and capturing (zerop captures-before))
                               (setf capture-start begin capture-end width))))
                          (t
                           (let ((atom
                                   (cond
                                     (escaped
                                      (when (find character "123456789<>{")
                                        (return-from are-fixed-compile nil))
                                      (char-code character))
                                     ((and basic (find character "(){}+?|"))
                                      (char-code character))
                                     (t (case character
                                          (#\. (if newline-stop +are-non-newline+ +are-dot+))
                                          (#\\
                                           (when (and (not in-group) (eq syntax :advanced)
                                                      (< index last) (char= (char pattern index) #\Z)
                                                      (= (are-skip-regex-comments pattern (1+ index) syntax expanded) last))
                                             (setf anchored-end :string)
                                             (return-from compile-sequence nil))
                                           (multiple-value-bind (code end)
                                               (are-character-escape pattern index syntax capture-count)
                                             (unless code (return-from are-fixed-compile nil))
                                             (setf index end)
                                             (are-escape-atom code)))
                                          (#\$
                                           (unless (and (not in-group)
                                                        (= (are-skip-regex-comments pattern index syntax expanded) last))
                                             (return-from are-fixed-compile nil))
                                           (setf anchored-end (if newline-anchor :line :string))
                                           (return-from compile-sequence nil))
                                          (#\[
                                           (multiple-value-bind (code end)
                                               (are-fixed-bracket pattern index fold newline-stop)
                                             (unless code
                                               (let ((storage (- scratch-end +are-bracket-union-words+)))
                                                 (unless (and (< width storage) (< storage (ash 1 23)))
                                                   (return-from are-fixed-compile nil))
                                                 (setf (values code end scratch-end)
                                                       (are-fixed-bracket-union pattern index syntax fold newline-stop
                                                                                capture-count atoms storage (1+ width)))
                                                 (unless code (return-from are-fixed-compile nil))))
                                             (setf index end)
                                             code))
                                          ((#\* #\+ #\? #\{ #\| #\^)
                                           (return-from are-fixed-compile nil))
                                          (otherwise (char-code character)))))))
                             (when (and fold (<= 65 atom 90)) (incf atom 32))
                             (when (= width scratch-end) (return-from are-fixed-compile nil))
                             (setf (aref atoms width) atom)
                             (incf width))))
                        (setf index (are-skip-regex-comments pattern index syntax expanded))
                        (let ((bound (if basic
                                         (and (< (1+ index) last) (char= (char pattern index) #\\)
                                              (char= (char pattern (1+ index)) #\{)
                                              (1+ index))
                                         (and (< index last) (char= (char pattern index) #\{) index))))
                          (when bound
                            (multiple-value-bind (count next) (are-fixed-repeat-count pattern bound syntax expanded)
                              (unless count (return-from are-fixed-compile nil))
                              ;; Empty groups can expand C's compiler work without
                              ;; consuming any packed atom storage.
                              (setf groups (+ group-start (* count (- groups group-start))))
                              (when (> groups +are-compile-work-limit+) (return-from are-fixed-compile nil))
                              (let* ((body-width (- width begin))
                                     (end (+ begin (* body-width count))))
                                (when (> end scratch-end) (return-from are-fixed-compile nil))
                                (cond ((= body-width 1)
                                       (fill atoms (aref atoms begin) :start begin :end end))
                                      ((plusp body-width)
                                       (loop for start from width below end by body-width
                                             do (replace atoms atoms :start1 start :end1 (+ start body-width)
                                                                     :start2 begin :end2 width))))
                                (when (and (zerop captures-before) (plusp capture-count) capture-start)
                                  (if (zerop count)
                                      (setf capture-start nil capture-end nil)
                                      (let ((shift (* (1- count) body-width)))
                                        (incf capture-start shift)
                                        (incf capture-end shift))))
                                (setf width end index next)))))
                     finally (when in-group (return-from are-fixed-compile nil)))))
      (compile-sequence nil))
    (values width anchored-start anchored-end (plusp capture-count) capture-start capture-end)))

(declaim (inline are-fixed-atom-p))
(defun are-fixed-atom-p (atom code)
  (declare (type (unsigned-byte 32) atom code))
  (case atom
    (#.+are-dot+ t)
    (#.+are-non-newline+ (/= code 10))
    (#.+are-digit+ (<= 48 code 57))
    (#.+are-non-digit+ (not (<= 48 code 57)))
    (#.+are-space+ (or (= code 32) (<= 9 code 13)))
    (#.+are-non-space+ (not (or (= code 32) (<= 9 code 13))))
    ((#.+are-word+ #.+are-non-word+)
     (let ((word (or (<= 48 code 57) (<= 65 code 90) (<= 97 code 122) (= code 95))))
       (if (= atom +are-word+) word (not word))))
    (#.+are-never+ nil)
    (otherwise
     (cond ((logbitp 30 atom) (are-fixed-bracket-p atom code))
           ((logbitp 29 atom) (are-fixed-posix-class-p atom code))
           (t (= atom code))))))

(declaim (inline are-range-code-p))
(defun are-range-code-p (code low high fold)
  (declare (type (unsigned-byte 32) code low high))
  (or (<= low code high)
      (and fold
           (cond ((<= 65 code 90) (<= low (+ code 32) high))
                 ((<= 97 code 122) (<= low (- code 32) high))))))

(defvar *are-vector-probe* nil
  "The optional vector scanner, installed only on a CPU that supports it.")

(defvar *are-vector-probe-fixed-ranges* nil
  "Optional SIMD search for an unanchored sequence of positive ASCII ranges.")

(defvar *are-vector-match-fixed-prefix* nil
  "Optional SIMD comparison of an ASCII range sequence at offset zero.")

(declaim (type (or null function) *are-vector-probe-fixed-ranges* *are-vector-match-fixed-prefix*))

(declaim (ftype (function (character simple-string fixnum fixnum (or null function)
                                     &optional (or null character) (or null character) (or null character))
                          (values (or null fixnum) &optional))
                are-seek-literal)
         (ftype (function (simple-string fixnum fixnum (unsigned-byte 32) (unsigned-byte 32) boolean t)
                          (values (or null fixnum) &optional))
                are-probe-characters))

(declaim (type (or null function) *are-vector-probe*))

(defun are-probe-characters (text start end low high outside-p fold)
  "Scan a bounded slice, using the scalar loop for the final partial vector."
  (declare (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 32) low high) (type boolean outside-p)
           (optimize (speed 3) (safety 1)))
  ;; When fold is requested on a range that cannot intersect ASCII letters,
  ;; case folding has no effect and SIMD can run directly.
  (when (and fold (or (> low 122) (< high 65) (and (> low 90) (< high 97))))
    (setf fold nil))
  (let* ((probe *are-vector-probe*)
         (fold-ascii-p nil)
         (vlow low)
         (vhigh high))
    (declare (type (unsigned-byte 32) vlow vhigh))
    (when (and fold (<= 65 low high 90))
      (setf vlow (+ low 32) vhigh (+ high 32) fold-ascii-p t))
    (when (and fold (<= 97 low high 122))
      (setf fold-ascii-p t))
    (when (and probe (or (not fold) fold-ascii-p) (>= (- end start) 32)
               (<= 0 start end (length text))
               (or (<= vlow vhigh 255)
                   (and (<= vlow vhigh #x7fffffff) (not (typep text 'simple-base-string)))))
      (multiple-value-bind (found tail) (funcall probe text start end vlow vhigh outside-p fold-ascii-p)
        (when found (return-from are-probe-characters (the fixnum found)))
        (setf start (the fixnum tail)))))
  (macrolet ((scan ()
               '(loop for index of-type fixnum from start below end
                 for code = (char-code (char text index))
                 unless (eq outside-p (are-range-code-p code low high fold))
                 return index)))
    (%with-string-layout text
      (scan))))

(defun are-seek-range-chunks (text start end low high fold poll displacement &optional outside-p)
  "Seek in candidate offsets, polling before crossing a candidate chunk boundary."
  (declare (type simple-string text) (type fixnum start end displacement)
           (type (unsigned-byte 32) low high)
           (type (or null function) poll) (optimize (speed 3)))
  (let* ((singleton (when (and (not outside-p) (= low high)) (code-char low)))
         (literal (if (and singleton fold) (are-fold-c singleton) singleton))
         (uppercase (are-leading-uppercase literal fold)))
    (flet ((probe (begin limit)
             (declare (type fixnum begin limit))
             (let* ((first (the fixnum (+ begin displacement)))
                    (last (the fixnum (+ limit displacement)))
                    (found (if literal
                               (are-seek-literal literal text first last nil nil uppercase)
                               (are-probe-characters text first last low high outside-p fold))))
               (when found (the fixnum (- (the fixnum found) displacement))))))
      (declare (inline probe))
      (if poll
          (loop for index of-type fixnum = start then limit
                for limit of-type fixnum = (if (< index end) (are-poll-chunk-end index end) (loop-finish))
                do (when (zerop (logand index 4095)) (funcall poll))
                   (let ((found (probe index limit)))
                     (when found (return found))))
          (probe start end)))))

(declaim (inline are-seek-range))
(defun are-seek-range (text start end low high fold poll)
  "Find the first character in a positive range."
  (declare (type simple-string text) (type fixnum start end)
           (type (unsigned-byte 32) low high))
  (when (< start end)
    (if (are-range-code-p (char-code (char text start)) low high fold)
        start
        (are-seek-range-chunks text (1+ start) end low high fold poll 0))))

(declaim (inline are-fixed-atom-range))

(defun are-fixed-atom-range (atom &optional allow-negated)
  "Return the interval and whether a candidate must be outside it."
  (cond ((null atom) nil)
        ((< atom char-code-limit) (values atom atom))
        ((= atom +are-digit+) (values 48 57))
        ((and (logtest +are-packed-bracket+ atom)
              (not (logbitp 14 atom))
              (or allow-negated (not (logbitp 15 atom))))
         ;; A negated bracket can additionally exclude newline. The full
         ;; verifier tests that condition at the candidates we retain.
         (values (ldb (byte 7 0) atom) (ldb (byte 7 7) atom) (logbitp 15 atom)))))

(declaim (inline are-fixed-mismatch))

(defun are-fixed-mismatch (text offset atoms width fold poll)
  "Return the index and packed atom of the first rejected character."
  (declare (type simple-string text)
           (type (simple-array (unsigned-byte 32) (*)) atoms)
           (type fixnum offset width) (type (or null function) poll)
           (optimize (speed 3)))
  (loop for index of-type fixnum below width
        for position of-type fixnum from offset
        for code = (char-code (char text position))
        for atom = (aref atoms index)
        for folded = (if (and fold (<= 65 code 90)) (+ code 32) code)
        do (when (and poll (plusp index) (zerop (logand index 4095)))
             (funcall poll))
        unless (if (logbitp 28 atom)
                   (are-fixed-bracket-union-p atom folded atoms)
                   (are-fixed-atom-p atom folded))
          return (values index atom)))

(declaim (inline are-fixed-find-core))

(defun are-fixed-find-core (text atoms width fold anchored-start anchored-end poll
                            &optional (subject-start 0) (subject-end (length text)))
  "Return the first character offset accepted by the packed atom sequence."
  (declare (type simple-string text)
           (type (simple-array (unsigned-byte 32) (*)) atoms)
           (type (integer 0 #.most-positive-fixnum) width)
           (type fixnum subject-start subject-end)
           (type (or null function) poll)
           (optimize (speed 3)))
  (let* ((limit (the fixnum (- subject-end width)))
         (start (if (eq anchored-end :string) limit subject-start))
         (stop (if (eq anchored-start :string) subject-start limit))
         (candidate-end (the fixnum (1+ stop)))
         (poll-atoms (when (> width 4096) poll)))
    (declare (type fixnum limit start stop candidate-end))
    (when (>= limit subject-start)
      (let ((seek-p (and (plusp width) (>= (the fixnum (- stop start)) 64)))
            (first nil)
            (lit1-pos -1)
            (lit2-pos -1)
            (lit1-code 0)
            (lit2-code 0))
        (declare (type fixnum lit1-pos lit2-pos) (type (unsigned-byte 32) lit1-code lit2-code))
        (when seek-p
          (setf first (aref atoms 0))
          ;; Find the first and last literal atoms in the fixed pattern for
          ;; single-literal (memchr) or dual-literal AVX2 pair seeking.
          (loop for i of-type fixnum below width
                for atom = (aref atoms i)
                when (< atom char-code-limit)
                  do (if (minusp lit1-pos)
                         (setf lit1-pos i lit1-code atom)
                         (setf lit2-pos i lit2-code atom))))
        (let ((fixed-probe *are-vector-probe-fixed-ranges*))
          (when (and fixed-probe seek-p (minusp lit1-pos)
                     (not (or fold anchored-start anchored-end))
                     (<= 3 width 32) (typep text 'simple-base-string)
                     (loop for index of-type fixnum below width
                           always (are-fixed-atom-range (aref atoms index))))
            ;; The vector loop checks the whole sequence at 32 possible starts
            ;; at once. Keep the scalar search for the last partial block.
            (loop for begin of-type fixnum = start then chunk-end
                  for chunk-end of-type fixnum = (if poll
                                                     (are-poll-chunk-end begin candidate-end)
                                                     candidate-end)
                  do (when (and poll (zerop (logand begin 4095))) (funcall poll))
                     (multiple-value-bind (hit next)
                         (funcall (the function fixed-probe) text begin chunk-end atoms width)
                       (declare (type (or null fixnum) hit) (type fixnum next))
                       (when hit (return-from are-fixed-find-core (values hit (the fixnum (+ hit width)))))
                       (loop for offset of-type fixnum from next below chunk-end
                             unless (are-fixed-mismatch text offset atoms width nil nil)
                               do (return-from are-fixed-find-core (values offset (the fixnum (+ offset width))))))
                  until (= chunk-end candidate-end))
            (return-from are-fixed-find-core nil)))
        (let* ((pair-p (and (>= lit2-pos 0)
                            (or *are-vector-probe-pair*
                                (and (typep text 'simple-base-string) *are-swar-probe-pair*))))
               (leading (when (>= lit1-pos 0) (code-char lit1-code)))
               (uppercase (are-leading-uppercase leading fold))
               (fold0 (and pair-p fold (<= 97 lit1-code 122)))
               (fold1 (and pair-p fold (<= 97 lit2-code 122)))
               (delta (if pair-p (the fixnum (- lit2-pos lit1-pos)) 0)))
          (declare (type fixnum delta))
          (multiple-value-bind (low high)
              (when (and seek-p (null leading)) (are-fixed-atom-range first))
            (loop named candidates
                  for offset of-type fixnum from start to stop
                  do (when (and poll (zerop (logand offset 4095))) (funcall poll))
                     (loop
                       (cond
                         (pair-p
                          (let ((a (char-code (char text (the fixnum (+ offset lit1-pos)))))
                                (b (char-code (char text (the fixnum (+ offset lit2-pos))))))
                            (unless (and (if fold0 (= (logior a 32) lit1-code) (= a lit1-code))
                                         (if fold1 (= (logior b 32) lit2-code) (= b lit2-code)))
                              (let ((hit
                                      (if (and poll (plusp lit1-pos))
                                          (loop for pos of-type fixnum = (1+ offset) then chunk-end
                                                for nil = (unless (< pos candidate-end) (loop-finish))
                                                for chunk-end of-type fixnum = (are-poll-chunk-end pos candidate-end)
                                                do (when (zerop (logand pos 4095)) (funcall poll))
                                                   (let ((found (are-seek-literal-pair
                                                                 text (the fixnum (+ pos lit1-pos))
                                                                 (the fixnum (+ chunk-end lit1-pos))
                                                                 lit1-code lit2-code delta fold0 fold1 nil)))
                                                     (when found (return (the fixnum (- (the fixnum found) lit1-pos))))))
                                          (let ((found (are-seek-literal-pair
                                                        text (the fixnum (+ offset 1 lit1-pos))
                                                        (the fixnum (+ candidate-end lit1-pos))
                                                        lit1-code lit2-code delta fold0 fold1 poll)))
                                            (when found (the fixnum (- (the fixnum found) lit1-pos)))))))
                                (unless hit (return-from candidates nil))
                                (setf offset hit)))))
                         (leading
                          (when (are-leading-literal-miss-p
                                 (char text (the fixnum (+ offset lit1-pos))) leading nil uppercase)
                            (let ((hit (are-seek-range-chunks
                                        text (1+ offset) candidate-end lit1-code lit1-code fold poll lit1-pos nil)))
                              (unless hit (return-from candidates nil))
                              (setf offset hit))))
                         (low
                          (setf offset (or (are-seek-range text offset candidate-end low high fold poll)
                                           (return-from candidates nil)))))
                       (let ((end (+ offset width)))
                         (declare (type fixnum end))
                         (unless (and (or (not (eq anchored-start :line)) (= offset subject-start)
                                          (char= (char text (1- offset)) #\Newline))
                                      (or (not (eq anchored-end :line)) (= end subject-end)
                                          (char= (char text end) #\Newline)))
                           (return))
                         (multiple-value-bind (mismatch atom)
                             (are-fixed-mismatch text offset atoms width fold poll-atoms)
                           (unless mismatch (return-from candidates (values offset end)))
                           (unless (and first (not pair-p) (/= mismatch lit1-pos)) (return))
                           (multiple-value-bind (later-low later-high outside-p)
                               (are-fixed-atom-range atom t)
                             (unless later-low (return))
                             (let ((next (1+ offset)))
                               (declare (type fixnum next))
                               ;; Leave adjacent candidates and polling boundaries
                               ;; to the normal loop to avoid a short generic seek.
                               (when (or (= next candidate-end)
                                         (and poll (zerop (logand next 4095)))
                                         (not (eq outside-p
                                                  (are-range-code-p
                                                   (char-code (char text (+ next mismatch)))
                                                   later-low later-high fold))))
                                 (return))
                               ;; Recheck earlier atoms after moving the candidate.
                               (setf offset
                                     (or (are-seek-range-chunks text (1+ next) candidate-end
                                                                later-low later-high fold poll mismatch outside-p)
                                         (return-from candidates nil)))))))))))))))

(defun are-fixed-find (text atoms width fold anchored-start anchored-end poll
                       &optional (subject-start 0) (subject-end (length text)))
  ;; Specialize character loads when base and wide strings have distinct layouts.
  (%with-string-layout text
    (are-fixed-find-core text atoms width fold anchored-start anchored-end poll subject-start subject-end)))

(defstruct are-fixed-program
  (atoms (make-array 0 :element-type '(unsigned-byte 32)) :type (simple-array (unsigned-byte 32) (*)))
  width fold anchored-start anchored-end captures capture-start capture-end
  (prefix-ranges nil :read-only t))

(defun are-fixed-match-ascii-p (program bytes start end poll)
  "Match a compiled fixed-width sequence in an already validated ASCII span."
  (declare (type are-fixed-program program)
           (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end)
           (type (or null function) poll)
           (optimize (speed 3)))
  (let* ((atoms (are-fixed-program-atoms program))
         (width (the fixnum (are-fixed-program-width program)))
         (fold (are-fixed-program-fold program))
         (anchored-start (are-fixed-program-anchored-start program))
         (anchored-end (are-fixed-program-anchored-end program))
         (last-start (- end width)))
    (when (>= last-start start)
      (loop for offset of-type fixnum from (if (eq anchored-end :string) last-start start)
              to (if (eq anchored-start :string) start last-start)
            for finish of-type fixnum = (+ offset width)
            do (when (and poll (> offset start) (zerop (logand (- offset start) 255)))
                 (funcall poll))
              thereis (and (or (not (eq anchored-start :line)) (= offset start)
                               (= (aref bytes (1- offset)) 10))
                           (or (not (eq anchored-end :line)) (= finish end)
                               (= (aref bytes finish) 10))
                           (loop for index of-type fixnum below width
                                 for position of-type fixnum from offset
                                 for code = (aref bytes position)
                                 for atom = (aref atoms index)
                                 for folded = (if (and fold (<= 65 code 90)) (+ code 32) code)
                                 always (if (logbitp 28 atom)
                                            (are-fixed-bracket-union-p atom folded atoms)
                                            (are-fixed-atom-p atom folded))))))))

(defun are-fixed-prefix-ranges (atoms width)
  "Prepare the per-position ASCII bounds for an anchored vector comparison."
  (let ((bounds (make-array 64 :element-type '(unsigned-byte 8) :initial-element 0)))
    (loop for index below width
          for atom = (aref atoms index)
          do (multiple-value-bind (low high) (are-fixed-atom-range atom)
               (unless (and high (< high 128))
                 (return-from are-fixed-prefix-ranges nil))
               (setf (aref bounds index) low
                     (aref bounds (+ index 32)) high)))
    bounds))

(defun are-compile-fixed-program (pattern ignore-case &optional newline-stop newline-anchor expanded)
  (when (<= (length pattern) 256)
    (multiple-value-bind (first syntax fold newline-stop newline-anchor expanded)
        (are-prefix pattern ignore-case newline-stop newline-anchor expanded)
      (when (member syntax '(:advanced :extended :basic))
        (let ((atoms (make-array 256 :element-type '(unsigned-byte 32))))
          (declare (dynamic-extent atoms))
          (multiple-value-bind (width anchored-start anchored-end captures capture-start capture-end)
              (are-fixed-compile pattern first syntax fold newline-stop newline-anchor atoms expanded)
            (when width
              (make-are-fixed-program
               :atoms (copy-seq atoms) :width width :fold fold :anchored-start anchored-start
               :anchored-end anchored-end :captures captures :capture-start capture-start
               :capture-end capture-end
               :prefix-ranges
               (when (and *are-vector-match-fixed-prefix* (not fold)
                          (eq anchored-start :string) (not anchored-end)
                          (<= 4 width 32))
                 (are-fixed-prefix-ranges atoms width))))))))))

(defun are-execute-fixed-atoms (text span poll atoms width fold anchored-start anchored-end
                                captures capture-start capture-end)
  (when poll (funcall poll))
  (when (and span captures (null capture-start))
    (return-from are-execute-fixed-atoms (values nil t)))
  (multiple-value-bind (start end)
      (are-fixed-find text atoms width fold anchored-start anchored-end poll)
    (when (and span start)
      (if captures
          (setf (aref span 0) (+ start capture-start)
                (aref span 1) (+ start capture-end))
          (setf (aref span 0) start (aref span 1) end)))
    (values (not (null start)) t)))

(defun are-execute-fixed-program (program text span poll)
  (when (and (not (or span poll))
             *are-vector-match-fixed-prefix*
             (are-fixed-program-prefix-ranges program)
             (typep text 'simple-base-string)
             (>= (length text) 32))
    (return-from are-execute-fixed-program
      (values (funcall *are-vector-match-fixed-prefix* text
                       (are-fixed-program-prefix-ranges program)
                       (are-fixed-program-width program))
              t)))
  (are-execute-fixed-atoms
   text span poll (are-fixed-program-atoms program) (are-fixed-program-width program)
   (are-fixed-program-fold program) (are-fixed-program-anchored-start program)
   (are-fixed-program-anchored-end program) (are-fixed-program-captures program)
   (are-fixed-program-capture-start program) (are-fixed-program-capture-end program)))

(defun are-fixed-exec (text pattern span ignore-case poll &optional workspace)
  "Match a fixed-width sequence with the same results as ARE-LITERAL-EXEC.
WORKSPACE, when supplied, holds one unsigned 32-bit word per expanded atom
and five words for each bracket union. A union with Unicode intervals uses
one additional word for their count and two words per interval."
  (unless (and (typep text 'simple-string) (typep pattern 'simple-string)
               (<= (length pattern) 256))
    (return-from are-fixed-exec (values nil nil)))
  (multiple-value-bind (first syntax fold newline-stop newline-anchor expanded)
      (are-prefix pattern ignore-case)
    (unless (member syntax '(:advanced :extended :basic))
      (return-from are-fixed-exec (values nil nil)))
    (flet ((execute (atoms)
             (multiple-value-bind (width anchored-start anchored-end captures capture-start capture-end)
                 (are-fixed-compile pattern first syntax fold newline-stop newline-anchor atoms expanded)
               (unless width (return-from are-fixed-exec (values nil nil)))
               (are-execute-fixed-atoms text span poll atoms width fold anchored-start anchored-end
                                        captures capture-start capture-end))))
      (if workspace
          (execute workspace)
          ;; The entry point bounds the pattern before reserving stack space.
          (let ((atoms (make-array 256 :element-type '(unsigned-byte 32))))
            (declare (dynamic-extent atoms))
            (execute atoms))))))
