(asdf:defsystem "pg-are"
  :description "Fast PostgreSQL advanced regular expressions for SBCL"
  :version "1.0.0"
  :license "PostgreSQL License with Spencer and Tcl notices (see LICENSE and are.lisp)"
  :in-order-to ((asdf:test-op (asdf:test-op "pg-are/tests")))
  :serial t
  :components #.(let* ((encoder (find-symbol "*INST-ENCODER*" "SB-ASSEM"))
                       (encoders (and encoder (boundp encoder) (symbol-value encoder)))
                       (field-bits-p
                         (and (member :x86-64 *features*)
                              (macro-function (find-symbol "INLINE-VOP" "SB-C"))
                              (fboundp (find-symbol "%CPU-IDENTIFICATION" "SB-VM"))
                              (hash-table-p encoders)
                              (every (lambda (name)
                                       (nth-value 1 (gethash (find-symbol name "SB-X86-64-ASM") encoders)))
                                     '("PEXT" "PDEP" "POPCNT")))))
                  (append '((:file "package") (:file "are"))
                          ;; Scalar BMI2 can validate the result of either mask collector.
                          (when field-bits-p '((:file "field-bits")))
                          (cond
                            ((and (member :x86-64 *features*)
                                  (ignore-errors
                                   ;; Replay exports the compiler's SIMD symbols
                                   ;; so ASDF selects the same compiled components.
                                   (unless (member :pg-precompiled-simd-runtime *features*)
                                     (require :sb-simd))
                                   (and
                                    (every (lambda (name)
                                             (eq :external (nth-value 1 (find-symbol name "SB-SIMD-AVX2"))))
                                           '("S8.32-SAP-REF" "S32.8-SAP-REF" "U32.4-SHIFTR"))
                                    (every (lambda (name)
                                             (eq :external (nth-value 1 (find-symbol name "SB-SIMD-AVX"))))
                                           '("U8.16-SAP-REF" "VZEROUPPER")))))
                             (append '((:file "simd"))
                                     (when field-bits-p '((:file "simd-fields")))))
                            ((and (member :64-bit *features*)
                                  (member :little-endian *features*)
                                  (member :sb-unicode *features*))
                             '((:file "simd-swar"))))
                          '((:file "nfa") (:file "backref") (:file "api") (:file "scan")))))

(asdf:defsystem "pg-are/tests"
  :depends-on ("pg-are")
  :serial t
  :components ((:file "tests") (:file "rebar-tests"))
  :perform (asdf:test-op (op system)
                         (declare (ignore op system))
                         (uiop:symbol-call :pg-are-tests :run-tests)
                         (uiop:symbol-call :pg-are-tests :run-rebar-tests)))
