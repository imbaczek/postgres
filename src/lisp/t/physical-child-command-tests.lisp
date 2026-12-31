(in-package #:pg-physical-tests)

(cl-spec:defproperty physical-child-cache-command-roundtrips
    ((suffix (range integer 0 1000000000)))
  (:about physical-test-child-command)
  (:trials (:normal 200))
  (let* ((*physical-test-plain-cache*
           (pathname (format nil "/tmp/pg child ~d/quote\" dollar$/" suffix)))
         (argv (list "owned-sbcl" "--script" "child.lisp" (format nil "argument ~d" suffix)))
         (command (physical-test-child-command argv))
         (*read-eval* nil)
         (*package* (find-package :cl-user))
         (config (read-from-string
                  (subseq (second command) (length "ASDF_OUTPUT_TRANSLATIONS=")))))
    (and (equal "env" (first command))
         (equal argv (cdddr command))
         (equal "PG_LISP_TEST_CHILD_CACHE_EXPECTED=1" (third command))
         (equal config
                (list :output-translations
                      (list t (namestring (uiop:ensure-directory-pathname *physical-test-plain-cache*)))
                      :ignore-inherited-configuration)))))

(deftest physical-child-cache-command-generated-contract
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'physical-child-cache-command-roundtrips :seed 10753))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest physical-child-command-keeps-default-argv-and-parent-environment
    (let* ((argv (list "owned-sbcl" "--script" "child with spaces.lisp" "$(literal)"))
           (saved (copy-tree argv))
           (before (uiop:getenv "ASDF_OUTPUT_TRANSLATIONS")))
      (let ((*physical-test-plain-cache* nil))
        (ok (eq argv (physical-test-child-command argv))))
      (let ((*physical-test-plain-cache* #p"/tmp/strict plain cache/"))
        (ok (equal argv (cdddr (physical-test-child-command argv)))))
      (ok (equal saved argv))
      (ok (equal before (uiop:getenv "ASDF_OUTPUT_TRANSLATIONS")))))

(deftest physical-child-command-rejects-shell-strings-and-invalid-argv
    (let ((cycle (list "owned-sbcl")))
      (setf (cdr cycle) cycle)
      (dolist (argv (list nil "sbcl --script unsafe.lisp" '("owned-sbcl" 42)
                          (list "owned-sbcl" (string (code-char 0))) cycle))
        (ok (handler-case (progn (physical-test-child-command argv) nil) (error () t)))))
  (let ((*physical-test-plain-cache* #p"relative-cache/"))
    (ok (handler-case (progn (physical-test-child-command '("owned-sbcl")) nil) (error () t)))))

(deftest physical-child-cache-follows-the-compiler-qualification
    (let ((argv '("owned-sbcl" "--eval" "(values)")) (path nil))
      (catch 'stop
        (with-physical-child-cache (cache)
          (setf path cache)
          (ok (zerop (logand #o077 (sb-posix:stat-mode (sb-posix:stat (namestring cache))))))
          (let* ((*physical-test-plain-cache* nil)
                 (command (physical-test-child-command argv cache)))
            (ok (equal argv (cddr command)))
            (ok (search (namestring cache) (second command))))
          (let* ((*physical-test-plain-cache* #p"/verified/")
                 (command (physical-test-child-command argv cache)))
            (ok (equal command (physical-test-child-command argv)))
            (ok (search "/verified/" (second command))))
          (throw 'stop nil)))
      (ok (and path (not (probe-file path))))))

(deftest physical-child-rejects-missing-qualified-output-before-compiling
    (with-physical-child-cache (cache root)
      (let* ((*physical-test-plain-cache* cache)
             (log (merge-pathnames "guard.log" root))
             (status (physical-test-run-child cache log "(error \"unreached\")")))
        (ok (eq :exited (first status)))
        (ok (not (zerop (second status))))
        (ok (search "Unqualified compilation in physical child" (uiop:read-file-string log)))
        (ok (null (directory (merge-pathnames "**/*.fasl" cache)))))))

(deftest physical-child-load-policy-isolates-special-compilations
    (let ((*physical-test-plain-cache* #p"/verified/")
          (private #p"/private/")
          (*read-eval* nil)
          (*package* (find-package :cl-user)))
      (flet ((translations (arguments)
               (loop for (flag expression) on (nthcdr 4 arguments) by #'cddr
                     for form = (read-from-string expression)
                     when (and (string= flag "--eval")
                               (eq (first form) 'asdf:initialize-output-translations))
                       return (second (second form)))))
        (ok (equal (physical-child-output-translations *physical-test-plain-cache*)
                   (translations (physical-pg-child-arguments private '(values)))))
        (ok (equal (physical-child-output-translations private)
                   (translations
                    (physical-pg-child-arguments
                     private '(values) :before-load '((declaim (notinline sb-posix:close)))))))
        (let* ((suite #p"/suite/")
               (*physical-test-suite-output* (cons (physical-suite-child-registry) suite)))
          (ok (equal (physical-child-output-translations suite)
                     (translations (physical-suite-child-arguments private '(values)))))
          (setf (car *physical-test-suite-output*) '(:source-registry :changed))
          (ok (equal (physical-child-output-translations private)
                     (translations (physical-suite-child-arguments private '(values)))))))))

(deftest physical-child-image-stays-with-its-own-plain-cache
    (let* ((*physical-test-plain-cache* #p"/verified/")
           (image #p"/run/owned.core")
           (*physical-test-child-image* (cons *physical-test-plain-cache* image))
           (cache #p"/private/")
           (argv (physical-pg-child-arguments cache '(values))))
      (ok (equal (subseq argv 0 2) (list "--core" (namestring image))))
      (ok (member (namestring image)
                  (physical-test-script-command "t/physical-store-crash-child.lisp" "probe")
                  :test #'equal))
      (ok (not (member "--core" (physical-suite-child-arguments cache '(values)) :test #'equal)))
      (ok (not (member "--core" (physical-pg-child-arguments
                                 cache '(values) :before-load '((declaim (notinline sb-posix:close))))
                       :test #'equal)))
      (dolist (*physical-test-plain-cache* (list nil cache))
        (ok (not (member "--core" (physical-pg-child-arguments cache '(values)) :test #'equal))))))
