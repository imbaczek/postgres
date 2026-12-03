(asdf:defsystem "pg-are"
  :description "PostgreSQL advanced regular expressions for SBCL"
  :version "0.1.0"
  :license "PostgreSQL and Spencer regex license"
  :in-order-to ((asdf:test-op (asdf:test-op "pg-are/tests")))
  :serial t
  ;; Use AVX2 on x86-64 when SBCL's sb-simd exposes unaligned loads; otherwise
  ;; fall back to 64-bit little-endian SWAR (e.g. ARM64, RISC-V 64, stock SBCL).
  :components #.(append '((:file "package") (:file "are"))
                        (cond
                          ((and (member :x86-64 *features*)
                                (ignore-errors
                                 (require :sb-simd)
                                 (and
                                  (every (lambda (name)
                                           (eq :external (nth-value 1 (find-symbol name "SB-SIMD-AVX2"))))
                                         '("S8.32-SAP-REF" "S32.8-SAP-REF" "U32.4-SHIFTR"))
                                  (every (lambda (name)
                                           (eq :external (nth-value 1 (find-symbol name "SB-SIMD-AVX"))))
                                         '("U8.16-SAP-REF" "VZEROUPPER")))))
                           (append '((:file "simd"))
                                   ;; Some sb-simd versions expose the AVX2 probes before
                                   ;; the assembler can encode the BMI2 field operations.
                                   (let* ((var (find-symbol "*INST-ENCODER*" "SB-ASSEM"))
                                          (encoders (and var (boundp var) (symbol-value var))))
                                     (when (and (macro-function (find-symbol "INLINE-VOP" "SB-C"))
                                                (fboundp (find-symbol "%CPU-IDENTIFICATION" "SB-VM"))
                                                (hash-table-p encoders)
                                                (every (lambda (name)
                                                         (nth-value 1 (gethash (find-symbol name "SB-X86-64-ASM")
                                                                               encoders)))
                                                       '("PEXT" "PDEP" "POPCNT")))
                                       '((:file "simd-fields"))))))
                          ((and (member :64-bit *features*)
                                (member :little-endian *features*)
                                (member :sb-unicode *features*))
                           '((:file "simd-swar"))))
                        '((:file "nfa") (:file "backref") (:file "api") (:file "scan"))))

(asdf:defsystem "pg-are/tests"
  :depends-on ("pg-are")
  :serial t
  :components ((:file "tests") (:file "rebar-tests"))
  :perform (asdf:test-op (op system)
                         (declare (ignore op system))
                         (uiop:symbol-call :pg-are-tests :run-tests)
                         (uiop:symbol-call :pg-are-tests :run-rebar-tests)))
