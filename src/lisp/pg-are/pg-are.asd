(asdf:defsystem "pg-are"
  :description "Fast PostgreSQL advanced regular expressions for Common Lisp"
  :version "1.1.5"
  :license "PostgreSQL License with Spencer and Tcl notices (see LICENSE and are.lisp)"
  :in-order-to ((asdf:test-op (asdf:test-op "pg-are/tests")))
  :serial t
  :components #.(let* ((sb-assem (find-package "SB-ASSEM"))
                       (sb-c (find-package "SB-C"))
                       (sb-vm (find-package "SB-VM"))
                       (sb-x86-64-asm (find-package "SB-X86-64-ASM"))
                       (encoder (and sb-assem (find-symbol "*INST-ENCODER*" sb-assem)))
                       (encoders (and encoder (boundp encoder) (symbol-value encoder)))
                       (field-bits-p
                         (and (member :x86-64 *features*)
                              sb-c
                              (macro-function (find-symbol "INLINE-VOP" sb-c))
                              sb-vm
                              (fboundp (find-symbol "%CPU-IDENTIFICATION" sb-vm))
                              sb-x86-64-asm
                              (hash-table-p encoders)
                              (every (lambda (name)
                                       (nth-value 1 (gethash (find-symbol name sb-x86-64-asm) encoders)))
                                     '("PEXT" "PDEP" "POPCNT")))))
                  (append '((:file "package") (:file "are"))
                          ;; The fuzz driver can select either SWAR variant in its private build.
                          (when (and field-bits-p (not (member :pg-are-portable-swar *features*)))
                            '((:file "field-bits")))
                          (cond
                            ((and (member :sbcl *features*)
                                  (member :x86-64 *features*)
                                  (not (member :pg-are-force-swar *features*))
                                  (ignore-errors
                                   (flet ((simd-symbols-p ()
                                            (and (find-package "SB-SIMD-AVX2")
                                                 (find-package "SB-SIMD-AVX")
                                                 (every (lambda (name)
                                                          (eq :external (nth-value 1 (find-symbol name "SB-SIMD-AVX2"))))
                                                        '("S8.32-SAP-REF" "S32.8-SAP-REF" "U32.4-SHIFTR"))
                                                 (every (lambda (name)
                                                          (eq :external (nth-value 1 (find-symbol name "SB-SIMD-AVX"))))
                                                        '("U8.16-SAP-REF" "S8.16-SAP-REF" "S8.16=" "S8.16>"
                                                          "U8.16-AND" "U8.16-OR" "U8.16-ANDC1" "U8.16-MOVEMASK"
                                                          "VZEROUPPER")))))
                                     (or (simd-symbols-p)
                                         (progn
                                           (require :sb-simd)
                                           (simd-symbols-p))))))
                             (append '((:file "simd"))
                                     (when (and field-bits-p
                                                (not (member :pg-are-portable-swar *features*)))
                                       '((:file "simd-fields")))))
                            ((and (member :64-bit *features*)
                                  (member :little-endian *features*)
                                  (member :sb-unicode *features*))
                             '((:file "simd-swar"))))
                          '((:file "nfa") (:file "backref") (:file "api") (:file "scan")))))

(asdf:defsystem "pg-are/tests"
  :depends-on ("pg-are")
  :serial t
  :components ((:file "tests") (:file "rebar-tests")
                               (:file "postgres-cases") (:file "postgres-tests"))
  :perform (asdf:test-op (op system)
                         (declare (ignore op system))
                         (uiop:symbol-call :pg-are-tests :run-tests)
                         (uiop:symbol-call :pg-are-tests :run-rebar-tests)
                         (uiop:symbol-call :pg-are-tests :run-postgres-tests)))
