(require :asdf)
(require :sb-posix)

(in-package #:cl-user)

(defun call-with-pg-test-cache (function)
  "Run FUNCTION with a private ASDF output cache and remove it on exit."
  (let* ((cache (uiop:ensure-directory-pathname
                 (sb-posix:mkdtemp
                  (namestring (merge-pathnames "pg-unit-fasl.XXXXXX"
                                               (uiop:temporary-directory))))))
         ;; Rove resolves cached FASLs back to source using this cache root.
         (asdf:*user-cache* cache))
    (unwind-protect
         (let ((asdf/output-translations::*output-translations* nil)
               (asdf/output-translations::*output-translations-parameter* nil))
           (asdf:initialize-output-translations
            '(:output-translations ("/" :user-cache)
              :ignore-inherited-configuration))
           (funcall function))
      (uiop:delete-directory-tree cache :validate t))))

(defun pg-production-coverage-filter ()
  "Select the implementation's own source components. Traversing module
children skips separate systems such as pg-are and the test harnesses."
  (let ((files (make-hash-table :test #'equal)))
    (labels ((record (component)
               (typecase component
                 (asdf:cl-source-file
                  (setf (gethash (namestring (asdf:component-pathname component)) files) t))
                 (asdf:module
                  (mapc #'record (asdf:component-children component))))))
      (record (asdf:find-system "pg"))
      (record (asdf:find-system "pg/sql-types")))
    (lambda (path) (gethash path files))))

(defun report-pg-coverage (directory include)
  "Summarize the same source set passed to SB-COVER:REPORT.
SAVE-COVERAGE pairs source paths with a hit bitmap. Each conditional has
separate :THEN and :ELSE counters in that bitmap."
  (let ((files 0) (expressions 0) (hits 0) (branches 0) (taken 0))
    (loop for (file paths . marks) in (uiop:symbol-call :sb-cover :save-coverage)
          when (funcall include file)
            do (incf files)
               (loop for path across paths for hit across marks
                     do (if (member (first path) '(:then :else))
                            (progn (incf branches) (incf taken hit))
                            (progn (incf expressions) (incf hits hit)))))
    (unless (and (plusp expressions) (plusp branches))
      (error "No production coverage counters found."))
    (let ((report (uiop:symbol-call :sb-cover :report directory :if-matches include)))
      (unless report (error "SBCL produced no coverage report."))
      (format t "~&Coverage report: ~a~%~d files, ~d/~d expressions (~,2f%), ~d/~d branches (~,2f%)~%"
              report files hits expressions (* 100 (/ hits expressions))
              taken branches (* 100 (/ taken branches)))
      (+ hits taken))))

(defun merge-pg-client-coverage (path include)
  "SB-COVER compares source path vectors by identity on this SBCL.
MERGE-COVERAGE-FROM-FILE therefore rejects even an unchanged FASL's
round trip. Check every source and counter position before pairing the
server bits with the runner's original vectors."
  (let ((server (make-hash-table :test #'equal)))
    (with-open-file (input path)
      (with-standard-io-syntax
        (let ((*read-eval* nil))
          (dolist (entry (read input))
            (setf (gethash (first entry) server) entry)))))
    (uiop:symbol-call
     :sb-cover :merge-coverage
     (loop for (file paths . marks) in (uiop:symbol-call :sb-cover :save-coverage)
           when (funcall include file)
             collect (let ((entry (gethash file server)))
                       (unless (and entry (equalp paths (second entry))
                                    (typep (cddr entry) 'bit-vector)
                                    (= (length marks) (length (cddr entry))))
                         (error "Mismatched server counters for ~a" file))
                       (list* file paths (cddr entry)))))))

(defun collect-pg-client-coverage (include)
  "Use the instrumented FASLs for paired SQL and native replication.
Merge all server lifetimes only after the client assertions pass."
  (unless (uiop:getenvp "PG_C_BINDIR")
    (error "Client coverage needs PG_C_BINDIR for the PostgreSQL reference."))
  (let ((data (merge-pathnames "client-coverage/" asdf:*user-cache*))
        (translations (list :output-translations (list "/" (namestring asdf:*user-cache*))
                            :ignore-inherited-configuration)))
    (uiop:run-program (list "env" "-u" "PG_LISP_CORE"
                            (format nil "ASDF_OUTPUT_TRANSLATIONS=~s" translations)
                            (or (uiop:getenvp "PYTHON") "python3")
                            (namestring (asdf:system-relative-pathname "pg" "t/execution-paths.py"))
                            "--postgres-bin" (uiop:getenv "PG_C_BINDIR")
                            "--save-coverage" (namestring data))
                      :output t :error-output t)
    (dolist (name '("sql" "standby" "streaming-source" "promoted" "restarted" "source"))
      (merge-pg-client-coverage (merge-pathnames (make-pathname :name name :type "cover") data)
                                include))))

(defun report-pg-test-coverage (directory clients-p)
  (if clients-p
      (let* ((include (pg-production-coverage-filter))
             (unit (report-pg-coverage directory include)))
        (collect-pg-client-coverage include)
        (unless (> (report-pg-coverage (merge-pathnames "with-clients/" directory) include) unit)
          (error "The client server added no production coverage.")))
      (let ((report (uiop:symbol-call :sb-cover :report directory)))
        (unless report (error "SBCL produced no coverage report."))
        (format t "~&Coverage report: ~a~%" report))))

(defun call-with-pg-test-coverage (function &key isolate-uninstrumented-p)
  "Run FUNCTION, isolating instrumented FASLs and optional plain builds."
  (let ((output (uiop:getenv "PG_LISP_TEST_COVERAGE_DIR")))
    (when (or (null output) (zerop (length output)))
      (return-from call-with-pg-test-coverage
        (if isolate-uninstrumented-p
            (call-with-pg-test-cache function)
            (funcall function))))
    (when (uiop:getenv "PG_LISP_TEST_CAMPAIGN")
      (error "Run coverage outside the strict test campaign cache."))
    (when (member "pg" (asdf:already-loaded-systems) :test #'string=)
      (error "Coverage requires a fresh Lisp image without preloaded pg."))
    (require :sb-cover)
    (let ((directory (uiop:ensure-directory-pathname (merge-pathnames output))))
      (call-with-pg-test-cache
       (lambda ()
         (multiple-value-prog1
             (with-compilation-unit (:policy '(optimize (sb-c:store-coverage-data 3)))
               (funcall function))
           (report-pg-test-coverage directory (equal "1" (uiop:getenv "PG_LISP_TEST_COVERAGE_CLIENTS")))))))))
