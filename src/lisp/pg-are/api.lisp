(in-package #:pg-are)

(define-condition regex-error (error)
  ((pattern :initarg :pattern :reader regex-error-pattern))
  (:documentation "Base condition for pg-are compilation and execution errors.
REGEX-ERROR-PATTERN returns the source pattern string."))

(define-condition invalid-pattern (regex-error)
  ((diagnostic :initarg :diagnostic :reader invalid-pattern-diagnostic))
  (:documentation "Signaled when a pattern violates PostgreSQL ARE syntax.
INVALID-PATTERN-DIAGNOSTIC returns the PostgreSQL-compatible error message.")
  (:report (lambda (condition stream)
             (format stream "Invalid regular expression: ~a"
                     (invalid-pattern-diagnostic condition)))))

(define-condition unsupported-pattern (regex-error) ()
  (:documentation "Signaled when a valid PostgreSQL ARE exceeds pg-are's supported subset or work limits.")
  (:report (lambda (condition stream)
             (format stream "The Lisp regex engine could not handle ~s"
                     (regex-error-pattern condition)))))

(defstruct (compiled-pattern (:constructor %make-compiled-pattern))
  "Immutable compiled PostgreSQL ARE produced by COMPILE-PATTERN.
Safe to share across threads and concurrent matches."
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
                              (and (are-backref-p primary)
                                   (not (are-backref-delimited-repeat primary))
                                   (not (are-backref-fast-ascii primary))))
                      (are-compile-capture-sequence source ignore-case t))))
    (when (or primary secondary)
      (cons (or primary secondary) (when primary secondary)))))

(defstruct literal-program
  (pattern "" :type simple-string :read-only t)
  (first 0 :type fixnum :read-only t)
  (last 0 :type fixnum :read-only t)
  (fold nil :read-only t)
  (anchored-start nil :read-only t)
  (anchored-end nil :read-only t)
  (packed nil :type (or null (unsigned-byte 64)) :read-only t)
  (short-plan nil :read-only t))

(defun compile-literal-program (source ignore-case &optional newline-stop newline-anchor expanded)
  (multiple-value-bind (first last fold anchored-start anchored-end)
      (are-literal-pattern source ignore-case newline-stop newline-anchor expanded)
    (cond ((stringp first) (error 'invalid-pattern :pattern source :diagnostic first))
          (first
           (let ((ascii-short
                   #+(and little-endian 64-bit)
                   (and (not (or fold anchored-start anchored-end))
                        (<= 2 (- last first) 8)
                        (loop for index from first below last
                              always (< (char-code (char source index)) 128)))
                   #-(and little-endian 64-bit) nil))
             (make-literal-program :pattern source :first first :last last :fold fold
                                   :anchored-start anchored-start :anchored-end anchored-end
                                   :packed
                                   #+(and little-endian 64-bit)
                                   (when ascii-short
                                     (loop for index from first below last
                                           for shift from 0 by 8
                                           sum (ash (char-code (char source index)) shift)))
                                   #-(and little-endian 64-bit) nil
                                   :short-plan
                                   #+(and sbcl little-endian 64-bit)
                                   (when ascii-short
                                     (make-are-short-literal source first last))
                                   #-(and sbcl little-endian 64-bit) nil))))))

(defun compile-literal-choices-program (source ignore-case &optional newline-stop newline-anchor expanded)
  (multiple-value-bind (start syntax fold newline-stop newline-anchor expanded)
      (are-prefix source ignore-case newline-stop newline-anchor expanded)
    (declare (ignore newline-stop newline-anchor))
    (when (and (eq syntax :advanced) (not expanded)
               (<= (- (length source) start) +are-pattern-length-limit+))
      (multiple-value-bind (ranges lead-boundary trail-boundary)
          (literal-choice-ranges source start)
        ;; Keep small unfolded assertion-free alternations on narrow are-nfa
        ;; (which uses 2-branch alt-triples and small-DFA), and dispatch
        ;; folded, boundary-wrapped, or wide alternations to literal-choices.
        (when (and ranges
                   (or fold
                       (plusp lead-boundary)
                       (plusp trail-boundary)
                       (> (loop for (begin . end) in ranges sum (- end begin)) 48)))
          (build-literal-choices source start fold))))))

(defun compile-pattern (pattern &key ignore-case (capture t))
  "Compile a PostgreSQL ARE string into an immutable, thread-safe COMPILED-PATTERN.
IGNORE-CASE enables C-collation ASCII case folding unless overridden by embedded
options such as (?c). CAPTURE (default T) also compiles span/first-capture
extraction for MATCH-SPAN; pass :CAPTURE NIL for Boolean-only MATCH-P use.
Signals INVALID-PATTERN for syntax errors or UNSUPPORTED-PATTERN if PATTERN
falls outside pg-are's supported subset."
  (check-type pattern string)
  (let* ((source (coerce (copy-seq pattern) 'simple-string))
         (fixed (or (compile-literal-program source ignore-case)
                    (compile-literal-choices-program source ignore-case)
                    (are-compile-fixed-program source ignore-case)))
         (boolean-plan (if fixed (cons fixed nil) (compile-plan source ignore-case nil)))
         (capture-plan
           (when capture
             ;; Reuse programs that already know how to extract a span.
             (if (typecase (car boolean-plan)
                   ((or literal-program literal-choices are-fixed-program are-backref) t)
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
  "Reusable mutable scratch bound to one COMPILED-PATTERN and subject length cap.
Create with MAKE-WORKSPACE; use for at most one active match at a time."
  (pattern nil :read-only t)
  (maximum-length 0 :type fixnum :read-only t)
  (boolean-scratch nil :read-only t)
  (capture-scratch nil :read-only t)
  busy-p)

(defun make-program-scratch (program maximum-length capture)
  (when (and (are-backref-p program)
             (or (are-backref-delimited-repeat program)
                 (are-backref-fast-ascii program)))
    (return-from make-program-scratch nil))
  (flet ((fixnums (size) (when (plusp size) (make-array size :element-type 'fixnum)))
         (bits (size) (when (plusp size) (make-array size :element-type 'bit)))
         (lookaround-size (context)
           (if context (* (1+ maximum-length) (length (are-program-lookarounds context))) 0)))
    (typecase program
      (are-nfa
       (when (or capture (are-nfa-lookarounds program))
         (make-execution-scratch
          :frontier (fixnums (are-lookaround-frontier-size program))
          :lookaround-bits (bits (lookaround-size program))
          :origins (when capture (fixnums +are-nfa-states+))
          :next-origins (when capture (fixnums +are-nfa-states+)))))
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
  "Allocate reusable scratch for PATTERN and subjects up to MAXIMUM-LENGTH characters.
Supplying the resulting WORKSPACE to MATCH-P or MATCH-SPAN avoids per-call
scratch allocation on simple strings. A workspace belongs to one COMPILED-PATTERN
and may be used by only one active match at a time; concurrent or nested matches
must use separate workspaces."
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
      (literal-choices
       (multiple-value-bind (first last) (find-literal-choice program text 0 (length text) poll)
         (when (and first span)
           (setf (aref span 0) first (aref span 1) last))
         (values (not (null first)) t)))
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

(declaim (inline check-workspace run-pattern))

(defun check-workspace (workspace pattern text)
  (declare (type string text))
  (when workspace
    (check-type workspace workspace)
    (unless (and (eq (workspace-pattern workspace) pattern)
                 (<= (length text) (workspace-maximum-length workspace))
                 (not (workspace-busy-p workspace)))
      (error "The regex workspace is busy or does not fit this pattern and subject."))))

(defun run-pattern (pattern text span poll workspace)
  (check-type pattern compiled-pattern)
  (check-type text string)
  (check-workspace workspace pattern text)
  (let ((plan (if span (compiled-pattern-capture-plan pattern) (compiled-pattern-boolean-plan pattern)))
        (subject (if (simple-string-p text) text (coerce text 'simple-string))))
    (unless plan
      (error "MATCH-SPAN requires a pattern compiled with :CAPTURE T."))
    ;; These bounded boolean paths use no scratch and cannot call user code.
    ;; Validate a supplied workspace first, even though neither path uses it.
    (let ((length (length subject)))
      (when (and (not (or poll span)) (< length 256))
        (let ((program (car plan)))
          (when (< length 128)
            (when (and (are-nfa-p program) (are-nfa-start-probe program)
                       (not (are-start-probe-p (are-nfa-start-probe program) subject 0 length)))
              (return-from run-pattern nil)))
          #+(and sbcl little-endian 64-bit)
          (when (and (literal-program-p program) (typep subject 'simple-base-string)
                     (literal-program-short-plan program))
            (let ((short-plan (literal-program-short-plan program))
                  (probe *are-vector-probe-short-literal*))
              (return-from run-pattern
                (if probe
                    (funcall (the function probe) short-plan subject 0 length)
                    (are-short-literal-swar-search short-plan subject 0 length)))))
          (when (and (are-nfa-p program) (are-nfa-dfa program)
                     (not (are-nfa-literal-run program)))
            (return-from run-pattern (are-small-dfa-match-p program subject))))))
    (let ((scratch (when workspace
                     (if span (workspace-capture-scratch workspace)
                         (workspace-boolean-scratch workspace)))))
      (flet ((run ()
               (multiple-value-bind (matched handled)
                   (run-program (car plan) subject span poll (car scratch))
                 (when handled (return-from run-pattern matched)))
               (when (cdr plan)
                 (multiple-value-bind (matched handled)
                     (run-program (cdr plan) subject span poll (cdr scratch))
                   (when handled (return-from run-pattern matched))))
               (error 'unsupported-pattern :pattern (compiled-pattern-source pattern))))
        ;; Scratch-free executions without callbacks never touch the workspace
        ;; after validation.
        (if (and workspace (or poll (car scratch) (cdr scratch)))
            (unwind-protect
                 (progn (setf (workspace-busy-p workspace) t) (run))
              (setf (workspace-busy-p workspace) nil))
            (run))))))

(declaim (inline match-p match-span))

(defun match-p (pattern text &key poll workspace)
  "Return generalized boolean true if compiled PATTERN matches anywhere in TEXT.
POLL, when non-NIL, is a zero-argument callback invoked periodically (at least
every 4096 characters on long scans); a nonlocal exit from POLL cancels the match.
WORKSPACE, when supplied, must be created by MAKE-WORKSPACE for PATTERN with a
capacity >= (LENGTH TEXT) and not currently in use."
  #+(and sbcl little-endian 64-bit)
  (when (and (not poll) (typep pattern 'compiled-pattern)
             (typep text 'simple-base-string))
    (let ((program (car (compiled-pattern-boolean-plan pattern))))
      (when (literal-choices-p program)
        (check-workspace workspace pattern text)
        (return-from match-p (not (null (find-literal-choice program text 0 (length text))))))
      (when (and (are-backref-p program) (are-backref-fast-ascii program))
        (check-workspace workspace pattern text)
        (return-from match-p
          (not (null (are-exec-fast-ascii-backref (are-backref-fast-ascii program) text nil nil)))))
      (when (< (length text) 256)
        (cond
          ((literal-program-p program)
           (let ((short-plan (literal-program-short-plan program)))
             (when short-plan
               (check-workspace workspace pattern text)
               (let ((probe *are-vector-probe-short-literal*))
                 (return-from match-p
                   (if probe
                       (funcall (the function probe) short-plan text 0 (length text))
                       (are-short-literal-swar-search short-plan text 0 (length text))))))))
          ((are-nfa-p program)
           (let ((length (length text)))
             (let ((probe (are-nfa-start-probe program)))
               (when (and probe (not (are-start-probe-p probe text 0 length)))
                 (check-workspace workspace pattern text)
                 (return-from match-p nil)))
             (let ((run (are-nfa-literal-run program)))
               (cond
                 ((and (< length 128) run)
                  (check-workspace workspace pattern text)
                  (return-from match-p (not (null (are-match-literal-run run text)))))
                 ((and (not run) (are-nfa-dfa program))
                  (check-workspace workspace pattern text)
                  (return-from match-p (are-small-dfa-match-p program text)))))))
          ((are-backref-p program)
           (let ((delim (are-backref-delimited-repeat program)))
             (when (and delim (are-delimited-reference-single-ascii-p delim))
               (check-workspace workspace pattern text)
               (return-from match-p (are-backref-match-single-ascii-delimited delim text)))))))))
  (run-pattern pattern text nil poll workspace))

(defun match-span (pattern text &key poll workspace)
  "Search TEXT for compiled PATTERN and return (VALUES START END) as half-open
character offsets of the first capturing group (or the whole match if PATTERN
has no captures), following PostgreSQL leftmost-longest/greedy-vs-non-greedy
match selection. Returns (VALUES NIL NIL) if there is no match or the first
capture did not participate. Requires PATTERN to be compiled with :CAPTURE T.
POLL and WORKSPACE follow the same contracts as MATCH-P."
  #+(and sbcl little-endian 64-bit)
  (when (and (not poll) (typep pattern 'compiled-pattern)
             (typep text 'simple-base-string))
    (let ((length (length text))
          (program (car (compiled-pattern-capture-plan pattern))))
      (cond
        ((literal-choices-p program)
         (check-workspace workspace pattern text)
         (multiple-value-bind (first last) (find-literal-choice program text 0 length)
           (return-from match-span (if first (values first last) (values nil nil)))))
        ((and (< length 256) (are-nfa-p program))
         (let ((probe (are-nfa-start-probe program)))
           (when (and probe (not (are-start-probe-p probe text 0 length)))
             (check-workspace workspace pattern text)
             (return-from match-span (values nil nil))))
         (let ((run (are-nfa-literal-run program)))
           (when (and (< length 128) run (not (are-literal-run-assertion run)))
             (check-workspace workspace pattern text)
             (return-from match-span (are-match-literal-run run text)))))
        ((and (< length 256) (literal-program-p program))
         (let ((short-plan (literal-program-short-plan program)))
           (when short-plan
             (check-workspace workspace pattern text)
             (let* ((probe *are-vector-probe-short-literal*)
                    (hit (if probe
                             (funcall (the function probe) short-plan text 0 length)
                             (are-short-literal-swar-search short-plan text 0 length))))
               (return-from match-span
                 (if hit
                     (values hit (the fixnum (+ (the fixnum hit) (are-short-literal-width short-plan))))
                     (values nil nil)))))))
        ((are-backref-p program)
         (let ((delim (are-backref-delimited-repeat program)))
           (when (and delim (are-delimited-reference-single-ascii-p delim))
             (check-workspace workspace pattern text)
             (let ((width (are-backref-match-single-ascii-delimited delim text)))
               (return-from match-span
                 (if width (values 0 width) (values nil nil))))))))))
  (let ((span (make-array 2 :element-type 'span-word)))
    (declare (dynamic-extent span))
    (if (run-pattern pattern text span poll workspace)
        (values (aref span 0) (aref span 1))
        (values nil nil))))
