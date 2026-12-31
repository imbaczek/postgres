;;;; Load the same PG system in every standalone no-init crash child.
(require :asdf)
(in-package #:cl-user)

(let ((root (uiop:pathname-parent-directory-pathname
             (uiop:pathname-directory-pathname *load-truename*))))
  (asdf:initialize-source-registry
   `(:source-registry (:directory ,root) :ignore-inherited-configuration)))

(defvar *physical-child-verified-cache* (uiop:getenv "PG_LISP_TEST_CHILD_CACHE_EXPECTED"))

(defvar *physical-child-pg-compilations* 0)

(defmethod asdf:perform :before ((operation asdf:compile-op) (component asdf:cl-source-file))
  ;; A strict child must never repair missing or stale compiler output.
  (declare (ignore operation))
  (when *physical-child-verified-cache*
    (error "Unqualified compilation in physical child for ~a" component))
  (incf *physical-child-pg-compilations*))

(let ((start (get-internal-real-time)) (cpu (get-internal-run-time)))
  (asdf:load-system "pg")
  (format t "~&CHILD-PG-LOAD wall=~,6f cpu=~,6f compiles=~d~%"
          (/ (- (get-internal-real-time) start) internal-time-units-per-second)
          (/ (- (get-internal-run-time) cpu) internal-time-units-per-second)
          *physical-child-pg-compilations*)
  (finish-output))
