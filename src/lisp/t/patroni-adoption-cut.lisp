;;;; Test-only postmaster launcher for process-crash adoption cuts.
(require :asdf)

(let ((base (uiop:pathname-parent-directory-pathname
             (uiop:pathname-directory-pathname *load-truename*))))
  (pushnew base asdf:*central-registry* :test #'equal)
  (pushnew (merge-pathnames "vendor/swank/" base)
           asdf:*central-registry* :test #'equal))

(let ((*compile-verbose* nil)
      (*load-verbose* nil)
      (*standard-output* *error-output*))
  (asdf:load-system "pg")
  (asdf:load-system "pg-swank"))

(let* ((name (uiop:getenv "PG_LISP_ADOPTION_CUT"))
       (point (cdr (assoc name
                          '(("after-evacuation-rename" . :after-evacuation-rename)
                            ("after-installation-rename" . :after-installation-rename)
                            ("after-follow-journal-rename" . :after-follow-journal-rename))
                          :test #'equal)))
       (marker (uiop:getenv "PG_LISP_ADOPTION_CUT_MARKER")))
  (unless (and point marker (uiop:absolute-pathname-p marker))
    (error "test-only Patroni cut requires a named point and absolute marker"))
  (setf pg::*physical-adoption-install-test-hook*
        (lambda (observed path)
          (when (eq observed point)
            (let ((fd (handler-case
                          (sb-posix:open marker
                                         (logior sb-posix:o-wronly sb-posix:o-creat
                                                 sb-posix:o-excl)
                                         #o600)
                        (sb-posix:syscall-error (condition)
                          (unless (= sb-posix:eexist
                                     (sb-posix:syscall-errno condition))
                            (error condition))
                          nil))))
              (when fd
                (unwind-protect (sb-posix:fsync fd)
                  (sb-posix:close fd))
                (pg::fsync-directory (uiop:pathname-directory-pathname marker))
                (format *error-output* "~&pg-lisp test cut: ~a at ~a~%"
                        observed path)
                (finish-output *error-output*)
                (sb-posix:kill (sb-posix:getpid) sb-posix:sigkill)))))))

(handler-case (pg:main)
  (error (condition)
    (format *error-output* "~&pg-lisp: fatal: ~a~%" condition)
    (finish-output *error-output*)
    (sb-ext:exit :code 1)))
