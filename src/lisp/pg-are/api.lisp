(in-package #:pg-are)

(define-condition regex-error (error)
  ((pattern :initarg :pattern :reader regex-error-pattern)))

(define-condition invalid-pattern (regex-error)
  ((diagnostic :initarg :diagnostic :reader invalid-pattern-diagnostic))
  (:report (lambda (condition stream)
             (format stream "Invalid regular expression: ~a"
                     (invalid-pattern-diagnostic condition)))))

(define-condition unsupported-pattern (regex-error) ()
  (:report (lambda (condition stream)
             (format stream "The Lisp regex engine could not handle ~s"
                     (regex-error-pattern condition)))))

(defstruct (compiled-pattern (:constructor %make-compiled-pattern))
  (source "" :type simple-string :read-only t)
  (boolean-plan nil :read-only t)
  (capture-plan nil :read-only t))

(defun are-compile-general (pattern fold capture-p)
  (let ((regular (are-compile-nfa pattern fold capture-p t)))
    (if (or (are-wide-nfa-p regular)
            (and regular (or (not capture-p) (are-nfa-extractable-p regular))))
        regular
        (are-compile-reference-pattern pattern fold capture-p))))

(defun compile-plan (source ignore-case capture)
  (let* ((primary (are-compile-general source ignore-case capture))
         (secondary (when (or (null primary)
                              (and (are-backref-p primary) (not (are-backref-delimited-repeat primary))))
                      (are-compile-capture-sequence source ignore-case t))))
    (when (or primary secondary)
      (cons (or primary secondary) (when primary secondary)))))

(defstruct literal-program
  (pattern "" :read-only t)
  (first 0 :read-only t)
  (last 0 :read-only t)
  (fold nil :read-only t)
  (anchored-start nil :read-only t)
  (anchored-end nil :read-only t))

(defun compile-literal-program (source ignore-case &optional newline-stop newline-anchor expanded)
  (multiple-value-bind (first last fold anchored-start anchored-end)
      (are-literal-pattern source ignore-case newline-stop newline-anchor expanded)
    (cond ((stringp first) (error 'invalid-pattern :pattern source :diagnostic first))
          (first
           (make-literal-program :pattern source :first first :last last :fold fold
                                 :anchored-start anchored-start :anchored-end anchored-end)))))

(defun compile-pattern (pattern &key ignore-case (capture t))
  "Compile a PostgreSQL ARE for repeated use, retaining a copy of PATTERN.
CAPTURE enables MATCH-SPAN."
  (check-type pattern string)
  (let* ((source (coerce (copy-seq pattern) 'simple-string))
         (fixed (or (compile-literal-program source ignore-case)
                    (are-compile-fixed-program source ignore-case)))
         (boolean-plan (if fixed (cons fixed nil) (compile-plan source ignore-case nil)))
         (capture-plan
           (when capture
             ;; Reuse programs that already know how to extract a span.
             (if (typecase (car boolean-plan)
                   ((or literal-program are-fixed-program are-backref) t)
                   (are-nfa (are-nfa-extractable-p (car boolean-plan)))
                   (are-wide-nfa (are-wide-nfa-extractable-p (car boolean-plan))))
                 boolean-plan
                 (compile-plan source ignore-case t)))))
    (unless (and boolean-plan (or (not capture) capture-plan))
      (let ((diagnostic (are-regex-syntax-diagnostic source ignore-case)))
        (if diagnostic
            (error 'invalid-pattern :pattern source :diagnostic diagnostic)
            (error 'unsupported-pattern :pattern source))))
    (%make-compiled-pattern :source source :boolean-plan boolean-plan :capture-plan capture-plan)))

(defstruct execution-scratch
  frontier lookaround-bits capture-bits origins next-origins backref)

(defstruct (workspace (:constructor %make-workspace))
  (pattern nil :read-only t)
  (maximum-length 0 :read-only t)
  (boolean-scratch nil :read-only t)
  (capture-scratch nil :read-only t)
  busy-p)

(defun make-program-scratch (program maximum-length capture)
  (when (and (are-backref-p program) (are-backref-delimited-repeat program))
    (return-from make-program-scratch nil))
  (flet ((fixnums (size) (when (plusp size) (make-array size :element-type 'fixnum)))
         (bits (size) (when (plusp size) (make-array size :element-type 'bit)))
         (lookaround-size (context)
           (if context (* (1+ maximum-length) (length (are-program-lookarounds context))) 0)))
    (typecase program
      (are-nfa
       (make-execution-scratch
        :frontier (fixnums (are-lookaround-frontier-size program))
        :lookaround-bits (bits (lookaround-size program))
        :origins (when capture (fixnums +are-nfa-states+))
        :next-origins (when capture (fixnums +are-nfa-states+))))
      (are-wide-nfa
       (make-execution-scratch
        :frontier (fixnums (max (are-lookaround-frontier-size program)
                                (if capture (are-wide-nfa-extract-workspace-size program)
                                    (are-wide-nfa-workspace-size program))))
        :lookaround-bits (bits (lookaround-size program))
        :capture-bits (when (and capture (are-wide-nfa-capture-plan program))
                        (bits (* 2 (1+ maximum-length))))))
      ((or are-backref are-capture-sequence)
       (multiple-value-bind (context frontier variable slots repeat-p)
           (if (are-backref-p program)
               (let ((prefix (are-backref-prefix program)))
                 (values (if (are-backref-wide-region-p prefix)
                             (are-backref-wide-region-program prefix)
                             prefix)
                         (are-backref-frontier-size program) (are-backref-wide-variable-p program)
                         +are-capture-slots+ nil))
               (values (are-capture-sequence-assertion-context program)
                       (are-capture-sequence-frontier-size program)
                       (are-capture-sequence-wide-variable-p program)
                       (max 1 (are-capture-sequence-capture-count program))
                       (are-capture-sequence-repeat-stack-p program)))
         (make-execution-scratch
          :lookaround-bits (bits (lookaround-size context))
          :backref (make-are-backref-workspace
                    frontier (if variable (are-backref-endpoint-capacity maximum-length) 0)
                    slots (if repeat-p 512 0) 65536)))))))

(defun make-workspace (pattern maximum-length)
  "Reserve scratch for PATTERN and subjects up to MAXIMUM-LENGTH characters.
Use the workspace for only one active match at a time."
  (check-type pattern compiled-pattern)
  (check-type maximum-length (integer 0 #.(1- array-dimension-limit)))
  (flet ((reserve (plan capture)
           (when plan
             (cons (make-program-scratch (car plan) maximum-length capture)
                   (make-program-scratch (cdr plan) maximum-length capture)))))
    (%make-workspace :pattern pattern :maximum-length maximum-length
                     :boolean-scratch (reserve (compiled-pattern-boolean-plan pattern) nil)
                     :capture-scratch (reserve (compiled-pattern-capture-plan pattern) t))))

(defun run-program (program text span poll scratch)
  (let ((frontier (when scratch (execution-scratch-frontier scratch)))
        (assertions (when scratch (execution-scratch-lookaround-bits scratch))))
    (etypecase program
      (literal-program
       (are-execute-literal text (literal-program-pattern program)
                            (literal-program-first program) (literal-program-last program)
                            (literal-program-fold program) (literal-program-anchored-start program)
                            (literal-program-anchored-end program) span poll))
      (are-fixed-program (are-execute-fixed-program program text span poll))
      (are-nfa
       (values (if span
                   (are-nfa-extract program text span poll
                                    (when scratch (execution-scratch-origins scratch))
                                    (when scratch (execution-scratch-next-origins scratch))
                                    assertions frontier)
                   (are-nfa-match-p program text poll assertions frontier))
               t))
      (are-wide-nfa
       (values (if span
                   (are-wide-nfa-extract program text span poll frontier assertions frontier
                                         (when scratch (execution-scratch-capture-bits scratch)))
                   (are-wide-nfa-match-p program text poll frontier assertions frontier))
               t))
      (are-backref
       (are-backref-exec program text span poll assertions
                         (when scratch (execution-scratch-backref scratch))))
      (are-capture-sequence
       (are-capture-sequence-exec program text span poll assertions
                                  (when scratch (execution-scratch-backref scratch)))))))

(defun run-pattern (pattern text span poll workspace)
  (check-type pattern compiled-pattern)
  (check-type text string)
  (when workspace
    (check-type workspace workspace)
    (unless (and (eq (workspace-pattern workspace) pattern)
                 (<= (length text) (workspace-maximum-length workspace))
                 (not (workspace-busy-p workspace)))
      (error "The regex workspace is busy or does not fit this pattern and subject.")))
  (let ((plan (if span (compiled-pattern-capture-plan pattern) (compiled-pattern-boolean-plan pattern)))
        (scratch (when workspace
                   (if span (workspace-capture-scratch workspace) (workspace-boolean-scratch workspace))))
        (subject (if (simple-string-p text) text (coerce text 'simple-string))))
    (unless plan
      (error "MATCH-SPAN requires a pattern compiled with :CAPTURE T."))
    (flet ((run ()
             (multiple-value-bind (matched handled)
                 (run-program (car plan) subject span poll (car scratch))
               (when handled (return-from run-pattern matched)))
             (when (cdr plan)
               (multiple-value-bind (matched handled)
                   (run-program (cdr plan) subject span poll (cdr scratch))
                 (when handled (return-from run-pattern matched))))
             (error 'unsupported-pattern :pattern (compiled-pattern-source pattern))))
      (if workspace
          (unwind-protect
               (progn (setf (workspace-busy-p workspace) t) (run))
            (setf (workspace-busy-p workspace) nil))
          (run)))))

(defun match-p (pattern text &key poll workspace)
  "Return true if compiled PATTERN matches any part of TEXT."
  (run-pattern pattern text nil poll workspace))

(defun match-span (pattern text &key poll workspace)
  "Return the half-open character offsets of the first capture or whole match.
Return NIL, NIL if there is no match or its first capture did not participate."
  (let ((span (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits))))
    (declare (dynamic-extent span))
    (if (run-pattern pattern text span poll workspace)
        (values (aref span 0) (aref span 1))
        (values nil nil))))
