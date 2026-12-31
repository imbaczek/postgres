;;;; Owned work directories and fresh PG-only processes for physical crash tests.

(in-package #:pg-physical-tests)

(defun call-with-physical-store-directory (function)
  (let ((root (merge-pathnames (format nil "pg-physical-store-~d-~a/" (sb-posix:getpid) (gensym))
                               (uiop:temporary-directory))))
    (ensure-directories-exist (merge-pathnames "dummy" root))
    (unwind-protect (funcall function root)
      (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore))))

(defmacro with-physical-store-directory ((root) &body body)
  `(call-with-physical-store-directory (lambda (,root) ,@body)))

(defvar *physical-test-plain-cache*
  ;; Use only a cache from a completed successful plain strict production
  ;; compile of the identical pinned source and runtime.
  nil)

(defun physical-test-child-command (command &optional scratch)
  ;; Pass environment entries as literal arguments and retain a fresh child.
  (unless (and (consp command) (list-length command)
               (every (lambda (argument)
                        (and (stringp argument) (not (find (code-char 0) argument)))) command)
               (plusp (length (first command))))
    (error "physical test children require an argument list, not a shell command"))
  (let ((cache (or *physical-test-plain-cache* scratch)))
    (unless cache (return-from physical-test-child-command command))
    (unless (uiop:absolute-pathname-p cache) (error "physical child cache must be absolute"))
    (let ((*print-length* nil) (*print-level* nil) (*print-readably* t)
                               (*package* (find-package :cl-user)))
      (list* "env"
             (concatenate 'string "ASDF_OUTPUT_TRANSLATIONS="
                          (write-to-string
                           (list :output-translations
                                 (list t (namestring (uiop:ensure-directory-pathname cache)))
                                 :ignore-inherited-configuration)))
             (if *physical-test-plain-cache*
                 (cons "PG_LISP_TEST_CHILD_CACHE_EXPECTED=1" command)
                 command)))))

(defmacro with-physical-child-cache ((cache &optional (root (gensym "ROOT"))) &body body)
  "Keep any fallback compiler output private for this head's crash and restart cases."
  `(with-physical-store-directory (,root)
     (let ((,cache (uiop:ensure-directory-pathname
                    (sb-posix:mkdtemp
                     (namestring (merge-pathnames "child-cache.XXXXXX" ,root))))))
       ,@body)))

(defun physical-test-script-command (script &rest arguments)
  "Pass the checked cache only to standalone scripts loading ordinary PG."
  (physical-test-child-command
   (list* (or (uiop:getenv "SBCL") "sbcl") "--noinform" "--no-sysinit" "--no-userinit"
          "--script" (namestring (asdf:system-relative-pathname "pg" script)) arguments)))

(defun physical-test-run-child (cache log code)
  "Run one fault or verification form in an isolated PG process.
Return both the exact exit or signal status and the PID used by fixture markers.
UIOP:RUN-PROGRAM alone would conflate a SIGKILL with an ordinary exit code."
  (let ((stat (sb-posix:lstat (string-right-trim "/" (namestring cache)))))
    (unless (and (sb-posix:s-isdir (sb-posix:stat-mode stat))
                 (= (sb-posix:geteuid) (sb-posix:stat-uid stat))
                 (zerop (logand #o077 (sb-posix:stat-mode stat))))
      (error "child verification cache requires an owned private directory")))
  (let* ((command
           (physical-test-child-command
            (list (namestring sb-ext:*runtime-pathname*)
                  "--noinform" "--no-sysinit" "--no-userinit" "--non-interactive"
                  "--load" (namestring (asdf:system-relative-pathname "pg" "t/physical-child-boot.lisp"))
                  "--eval" code)
            cache))
         (process nil))
    (unwind-protect
         (progn
           (sb-sys:without-interrupts
             (setf process
                   (sb-ext:run-program (first command) (rest command)
                                       :search t :wait nil :output log :error :output
                                       :if-output-exists :supersede)))
           (sb-ext:process-wait process)
           (values (list (sb-ext:process-status process) (sb-ext:process-exit-code process))
                   (sb-ext:process-pid process)))
      (when process
        (when (sb-ext:process-alive-p process)
          (sb-ext:process-kill process sb-posix:sigkill)
          (sb-ext:process-wait process))
        (sb-ext:process-close process)))))
