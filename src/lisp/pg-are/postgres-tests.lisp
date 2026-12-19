(in-package #:pg-are-tests)

(defun postgres-case-value (value)
  (cond ((atom value) value)
        ((eq (first value) :string)
         (with-output-to-string (stream)
           (dolist (part (rest value))
             (if (stringp part)
                 (write-string part stream)
                 (write-char (code-char part) stream)))))
        (t (mapcar #'postgres-case-value value))))

(defun postgres-result (run)
  (handler-case (funcall run)
    (invalid-pattern (condition)
      (list :error (invalid-pattern-diagnostic condition)))
    (unsupported-pattern () :unsupported)))

(defun postgres-match-value (text start end indices)
  (when start
    (if indices (list start end) (subseq text start end))))

(defun test-postgres-case (case)
  (destructuring-bind (line pattern text fold expected) (postgres-case-value case)
    (let* ((diagnostic (and (consp expected) (eq (first expected) :error) expected))
           (indices (and (consp expected) (consp (first expected))))
           (backreference (member line *postgres-backreference-cases*)))
      (flet ((check (api wanted run)
               (let ((actual (postgres-result run)))
                 (unless (equal wanted actual)
                   (error "PostgreSQL test_regex.sql:~D ~A for ~S on ~S expected ~S, got ~S."
                          line api pattern text wanted actual)))))
        (check :match-p (or diagnostic (not (null expected)))
               (lambda ()
                 (not (null (match-p (compile-pattern pattern :ignore-case fold :capture nil)
                                     text)))))
        (unless (eq expected t)
          (check :match-span (or diagnostic (if (rest expected) (second expected) (first expected)))
                 (lambda ()
                   (multiple-value-bind (start end)
                       (match-span (compile-pattern pattern :ignore-case fold) text)
                     (postgres-match-value text start end indices))))
          ;; The scanner interface does not support valid backreferences.
          (check :scan (if backreference :unsupported expected)
                 (lambda ()
                   (multiple-value-bind (start end starts ends)
                       (scan (create-scanner pattern :case-insensitive-mode fold :single-line-mode t)
                             text)
                     (when start
                       (cons (postgres-match-value text start end indices)
                             (loop for left across starts
                                   for right across ends
                                   collect (postgres-match-value text left right indices))))))))))))

(defun run-postgres-tests ()
  (mapc #'test-postgres-case *postgres-cases*)
  t)
