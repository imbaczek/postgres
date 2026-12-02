(asdf:defsystem "pg-are"
  :description "PostgreSQL advanced regular expressions for SBCL"
  :version "0.1.0"
  :license "PostgreSQL and Spencer regex license"
  :in-order-to ((asdf:test-op (asdf:test-op "pg-are/tests")))
  :serial t
  ;; Older SBCL releases omit the unaligned byte load. Keep their scalar build.
  :components #.(append '((:file "package") (:file "are"))
                        (when (and (member :x86-64 *features*)
                                   (ignore-errors
                                    (require :sb-simd)
                                    (every (lambda (name)
                                             (eq :external (nth-value 1 (find-symbol name "SB-SIMD-AVX2"))))
                                           '("S8.32-SAP-REF" "S32.8-SAP-REF"))))
                          '((:file "simd")))
                        '((:file "nfa") (:file "backref") (:file "api") (:file "scan"))))

(asdf:defsystem "pg-are/tests"
  :depends-on ("pg-are")
  :components ((:file "tests"))
  :perform (asdf:test-op (op system)
                         (declare (ignore op system))
                         (uiop:symbol-call :pg-are-tests :run-tests)))
