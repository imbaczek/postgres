(asdf:defsystem "pg-are"
  :description "PostgreSQL advanced regular expressions for SBCL"
  :version "0.1.0"
  :license "PostgreSQL and Spencer regex license"
  :in-order-to ((asdf:test-op (asdf:test-op "pg-are/tests")))
  :serial t
  :components ((:file "package")
               (:file "are")
               (:file "nfa")
               (:file "backref")
               (:file "api")
               (:file "scan")))

(asdf:defsystem "pg-are/tests"
  :depends-on ("pg-are")
  :components ((:file "tests"))
  :perform (asdf:test-op (op system)
                         (declare (ignore op system))
                         (uiop:symbol-call :pg-are-tests :run-tests)))
