;;;; Strict compiler shared by the shell, system tests and server image builder.
;;;;
;;;; Callers start a fresh image, register the source and select the output
;;;; directory before loading this file. Keep the warning handler active
;;;; through the end of the compilation unit for deferred warnings.

;;;; Standalone compile.sh uses the user's ASDF settings. The system tests
;;;; and server image builder direct output to their own private caches.

(in-package #:cl-user)

(let ((uiop:*compile-file-warnings-behaviour* :error)
      (uiop:*compile-file-failure-behaviour* :error)
      (start (get-internal-real-time))
      (cpu (get-internal-run-time)))
  (handler-bind ((warning (lambda (condition)
                            (if (typep condition 'sb-kernel:redefinition-warning)
                                (muffle-warning condition)
                                (error "Compiler warning: ~a" condition)))))
    (asdf:compile-system "pg" :force t))
  (format t "~&TEST-PHASE strict-compile wall=~,6f cpu=~,6f~%"
          (/ (- (get-internal-real-time) start) internal-time-units-per-second)
          (/ (- (get-internal-run-time) cpu) internal-time-units-per-second))
  (format t "~&TEST-STRICT-COMPILE-PASS~%"))
