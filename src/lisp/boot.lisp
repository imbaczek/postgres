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
      (saved-image (uiop:getenv "PG_LISP_CORE"))
      (loaded-p nil))
  ;; Bound transient allocations while loading. PG:MAIN also sets the
  ;; server ceiling for callers that bypass this launcher.
  (setf (sb-ext:bytes-consed-between-gcs)
        (min (sb-ext:bytes-consed-between-gcs) (* 32 1024 1024)))
  (dolist (system '("pg" "pg-swank"))
    (unless (and saved-image (plusp (length saved-image))
                 (asdf:component-loaded-p system))
      (asdf:load-system system)
      (setf loaded-p t)))
  ;; Reclaim temporary loader objects before accepting queries. A saved
  ;; image with both systems preloaded has no such work to collect.
  (when loaded-p
    (sb-ext:gc)))

(handler-case
    (pg:main)
  (error (e)
    (format *error-output* "~&pg-lisp: fatal: ~a~%" e)
    (finish-output *error-output*)
    (sb-ext:exit :code 1)))
