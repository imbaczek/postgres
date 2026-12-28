(require :asdf)

;;;; Load the control-data formatter without starting the SQL server.
;;;; Compilation output goes to stderr so stdout remains machine-readable.

(in-package #:cl-user)

(let ((base (merge-pathnames "../" (uiop:pathname-directory-pathname *load-truename*))))
  ;; Patroni invokes this short-lived reader repeatedly. Bound loader garbage
  ;; and collect it before the PGDATA read so process RSS reflects the control.
  (setf (sb-ext:bytes-consed-between-gcs)
        (min (sb-ext:bytes-consed-between-gcs) (* 32 1024 1024)))
  (pushnew base asdf:*central-registry* :test #'equal)
  (let ((*compile-verbose* nil) (*load-verbose* nil) (*standard-output* *error-output*))
    (asdf:load-system "pg"))
  (sb-ext:gc))

(sb-ext:exit :code (pg::native-controldata-main (uiop:command-line-arguments)))
