;;;; boot.lisp -- load the pg system and run the server.
;;;; Invoked by pg-lisp.sh.

(require :asdf)

(let ((here (make-pathname :name nil :type nil :defaults *load-truename*)))
  (pushnew here asdf:*central-registry* :test #'equal)
  (pushnew (merge-pathnames "vendor/swank/" here)
           asdf:*central-registry* :test #'equal))

(let ((*compile-verbose* nil)
      (*load-verbose* nil)
      (*standard-output* *error-output*)
      (runtime-gc-interval (min (sb-ext:bytes-consed-between-gcs) (* 64 1024 1024))))
  ;; Collect transient loader allocations more frequently than server work.
  ;; PG:MAIN uses the same runtime ceiling when entered outside this launcher.
  (unwind-protect
       (progn
         (setf (sb-ext:bytes-consed-between-gcs)
               (min runtime-gc-interval (* 32 1024 1024)))
         (let ((saved-image (uiop:getenv "PG_LISP_CORE")))
           (dolist (system '("pg" "pg-swank"))
             (unless (and saved-image (plusp (length saved-image))
                          (asdf:component-loaded-p system))
               (asdf:load-system system)))))
    (setf (sb-ext:bytes-consed-between-gcs) runtime-gc-interval)))

(handler-case
    (pg:main)
  (error (e)
    (format *error-output* "~&pg-lisp: fatal: ~a~%" e)
    (finish-output *error-output*)
    (sb-ext:exit :code 1)))
