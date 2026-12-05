;;;; SQL entry points for PostgreSQL ARE.
(in-package #:pg)

(defvar *regex-library-loaded-p* nil)
(defvar *regex-library-lock* (sb-thread:make-mutex :name "regex library"))
(defvar *regex-interrupt-condition* nil)

(defun regex-library-path ()
  "Resolve the configured override or the adapter installed beside the pg system."
  (let ((override (sb-ext:posix-getenv "PG_LISP_REGEX_LIBRARY")))
    (if (and override (plusp (length override)))
        override
        (let ((installed (asdf:system-relative-pathname
                          "pg" #+darwin "port/libpg-lisp-regex.dylib"
                          #-darwin "port/libpg-lisp-regex.so")))
          (or (probe-file installed)
              (ereport "0A000" "regular expression adapter is missing: ~a" installed))))))

(defun ensure-regex-library ()
  (sb-thread:with-mutex (*regex-library-lock*)
    (unless *regex-library-loaded-p*
      (let ((path (regex-library-path)))
        (handler-case-noninterrupt (sb-alien:load-shared-object path)
                                   (condition
                                    (ereport "58030" "could not load the regular expression library: ~a" condition)))
        (unless (sb-sys:find-foreign-symbol-address "pg_lisp_regex_match")
          (ereport "58030" "regular expression library does not export pg_lisp_regex_match"))
        (setf *regex-library-loaded-p* t)))))

(declaim (ftype (function () *) check-for-interrupts))

(sb-alien:define-alien-callable regex-cancellation-requested sb-alien:int ()
  ;; Store the condition and return normally so C can release its lock and memory.
  (handler-case
      (progn (check-for-interrupts) 0)
    (error (condition)
      (setf *regex-interrupt-condition* condition)
      1)))

(sb-alien:define-alien-routine ("pg_lisp_regex_match" native-regex-match) sb-alien:int
  (pattern sb-alien:system-area-pointer)
  (pattern-length sb-alien:size-t)
  (text sb-alien:system-area-pointer)
  (text-length sb-alien:size-t)
  (diagnostic sb-alien:system-area-pointer)
  (diagnostic-length sb-alien:size-t)
  (cancelled sb-alien:system-area-pointer))

(sb-alien:define-alien-routine ("pg_lisp_regex_substring" native-regex-substring) sb-alien:int
  (pattern sb-alien:system-area-pointer)
  (pattern-length sb-alien:size-t)
  (text sb-alien:system-area-pointer)
  (text-length sb-alien:size-t)
  (span sb-alien:system-area-pointer)
  (diagnostic sb-alien:system-area-pointer)
  (diagnostic-length sb-alien:size-t)
  (cancelled sb-alien:system-area-pointer))

(sb-alien:define-alien-routine ("pg_lisp_regex_match_icase" native-regex-match-icase) sb-alien:int
  (pattern sb-alien:system-area-pointer)
  (pattern-length sb-alien:size-t)
  (text sb-alien:system-area-pointer)
  (text-length sb-alien:size-t)
  (diagnostic sb-alien:system-area-pointer)
  (diagnostic-length sb-alien:size-t)
  (cancelled sb-alien:system-area-pointer))

(defun regex-code-points (text)
  (let ((points (make-array (max 1 (length text)) :element-type '(unsigned-byte 32))))
    (loop for character across text for index from 0
          do (setf (aref points index) (char-code character)))
    points))

(defun call-native-regex (text pattern span &optional ignore-case)
  "Run PostgreSQL ARE under the server's fixed deterministic C collation."
  (ensure-regex-library)
  (when (and ignore-case (not (sb-sys:find-foreign-symbol-address "pg_lisp_regex_match_icase")))
    (ereport "58030" "regular expression library does not export pg_lisp_regex_match_icase; rebuild the adapter"))
  (when (and span (not (sb-sys:find-foreign-symbol-address "pg_lisp_regex_substring")))
    (ereport "58030" "regular expression library does not export pg_lisp_regex_substring"))
  (let* ((text-points (regex-code-points text))
         (pattern-points (regex-code-points pattern))
         (diagnostic (make-array 256 :element-type '(unsigned-byte 8) :initial-element 0))
         (native-span (when span
                        (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits))))
         (*regex-interrupt-condition* nil)
         (result
           (sb-sys:without-interrupts
             (sb-sys:with-pinned-objects (text-points pattern-points diagnostic native-span)
               (let ((pattern-sap (sb-sys:vector-sap pattern-points))
                     (text-sap (sb-sys:vector-sap text-points))
                     (diagnostic-sap (sb-sys:vector-sap diagnostic))
                     (cancelled (sb-alien:alien-sap
                                 (sb-alien:alien-callable-function 'regex-cancellation-requested))))
                 (if span
                     (native-regex-substring pattern-sap (length pattern) text-sap (length text)
                                             (sb-sys:vector-sap native-span)
                                             diagnostic-sap (length diagnostic) cancelled)
                     (funcall (if ignore-case #'native-regex-match-icase #'native-regex-match)
                              pattern-sap (length pattern) text-sap (length text)
                              diagnostic-sap (length diagnostic) cancelled)))))))
    (when *regex-interrupt-condition*
      (error *regex-interrupt-condition*))
    (case result
      (0 (when span
           (setf (aref span 0) (aref native-span 0)
                 (aref span 1) (aref native-span 1)))
       t)
      (1 nil)
      (-1 (ereport "57014" "canceling regular expression evaluation"))
      (-2 (ereport "XX000" "regular expression runtime failure"))
      (otherwise
       (ereport "2201B" "invalid regular expression: ~a"
                (sb-ext:octets-to-string diagnostic :end (position 0 diagnostic)
                                                    :external-format :utf-8))))))

;; Backend connections bind this independently. Allocate entries only after
;; compiling a program that the literal and fixed-width paths could not handle.
(defvar *sql-regex-cache* :disabled)
(defconstant +sql-regex-cache-size+ 8)

(defstruct sql-regex-cache-entry
  ;; Own a simple copy for later compilation, including column matcher inputs.
  (pattern "" :type simple-string :read-only t)
  (ignore-case nil :read-only t)
  (capture-p nil :read-only t)
  (program nil :read-only t)
  ;; :UNCOMPILED defers the attempt. NIL records an unsuccessful compilation.
  (general-reference :uncompiled)
  (general-reference-length nil :type (or null fixnum)))

(defun sql-regex-cache-lookup (pattern ignore-case capture-p)
  (when (simple-vector-p *sql-regex-cache*)
    (let ((entries *sql-regex-cache*))
      (loop for index below +sql-regex-cache-size+
            for entry = (svref entries index)
            while entry
            when (and (eq ignore-case (sql-regex-cache-entry-ignore-case entry))
                      (eq capture-p (sql-regex-cache-entry-capture-p entry))
                      (string= pattern (sql-regex-cache-entry-pattern entry)))
              do (when (plusp index)
                   (loop for slot of-type fixnum downfrom index above 0
                         do (setf (svref entries slot) (svref entries (1- slot))))
                   (setf (svref entries 0) entry))
                 (return (values (sql-regex-cache-entry-program entry) entry))))))

(defun sql-regex-cache-store (pattern ignore-case capture-p program)
  (unless (eq *sql-regex-cache* :disabled)
    (let* ((entries (or *sql-regex-cache*
                        (setf *sql-regex-cache*
                              (make-array +sql-regex-cache-size+ :initial-element nil))))
           (entry (make-sql-regex-cache-entry
                   :pattern (copy-seq pattern) :ignore-case ignore-case
                   :capture-p capture-p :program program)))
      (replace entries entries :start1 1 :end2 (1- +sql-regex-cache-size+))
      (setf (svref entries 0) entry))))

(defvar *sql-regex-scratch* :disabled)
(defconstant +sql-regex-retained-scratch-limit+ 65536)

(defstruct sql-regex-scratch
  frontier
  lookaround-bits
  capture-bits
  backref)

(defun sql-regex-grow-scratch (buffer size element-type)
  (if (>= (length buffer) size)
      buffer
      (make-array (max size (min +sql-regex-retained-scratch-limit+ (* 2 (length buffer))))
                  :element-type element-type)))

(defun sql-regex-session-scratch ()
  ;; Nested execution leaves the outer match's session buffers exclusively owned.
  (unless (eq *sql-regex-scratch* :disabled)
    (or *sql-regex-scratch*
        (setf *sql-regex-scratch* (make-sql-regex-scratch)))))

(defmacro sql-regex-retain-scratch (accessor owner size element-type)
  "Grow and return an owned buffer for a positive request within the retention limit.
Return NIL outside that range so the matcher can use temporary scratch."
  (let ((object (gensym "OWNER"))
        (required (gensym "SIZE")))
    `(let ((,object ,owner)
           (,required ,size))
       (when (<= 1 ,required +sql-regex-retained-scratch-limit+)
         (setf (,accessor ,object)
               (sql-regex-grow-scratch (,accessor ,object) ,required ,element-type))))))

(defun execute-wide-sql-regex (program text span)
  (let ((scratch (sql-regex-session-scratch))
        (frontier nil)
        (lookaround-bits nil)
        (capture-bits nil))
    (when scratch
      (setf frontier
            (sql-regex-retain-scratch
             sql-regex-scratch-frontier scratch
             (max (if span
                      (pg-are::are-wide-nfa-extract-workspace-size program)
                      (pg-are::are-wide-nfa-workspace-size program))
                  (pg-are::are-lookaround-frontier-size program))
             'fixnum)
            lookaround-bits
            (sql-regex-retain-scratch sql-regex-scratch-lookaround-bits scratch
                                      (pg-are::are-nfa-lookaround-workspace-size program text) 'bit))
      (when span
        (setf capture-bits
              (sql-regex-retain-scratch sql-regex-scratch-capture-bits scratch
                                        (pg-are::are-wide-nfa-capture-workspace-size program text) 'bit))))
    ;; Assertion evaluation finishes before execution reuses the frontier.
    ;; Keep scratch exclusive if an interrupt hook enters the matcher again.
    (let ((*sql-regex-scratch* :disabled))
      (if span
          (pg-are::are-wide-nfa-extract program text span #'check-for-interrupts
                                        frontier lookaround-bits frontier capture-bits)
          (pg-are::are-wide-nfa-match-p program text #'check-for-interrupts
                                        frontier lookaround-bits frontier)))))

(defun execute-sql-regex-reference (program text span execute frontier-size wide-variable-p context
                                    &optional (capture-size 0) repeat-stack-p)
  ;; A variable repeat can use retained scratch even with a narrow program
  ;; and no lookarounds.
  (when (and (not repeat-stack-p) (<= capture-size pg-are::+are-capture-slots+)
             (zerop frontier-size) (not wide-variable-p)
             (not (and context (pg-are::are-program-lookarounds context))))
    (return-from execute-sql-regex-reference
      (funcall execute program text span #'check-for-interrupts)))
  (let ((scratch (sql-regex-session-scratch))
        (workspace nil)
        (lookaround-bits nil))
    (when scratch
      (let ((backref (or (sql-regex-scratch-backref scratch)
                         (setf (sql-regex-scratch-backref scratch)
                               (pg-are::make-are-backref-workspace
                                0 0 pg-are::+are-capture-slots+ 0 +sql-regex-retained-scratch-limit+)))))
        (setf workspace backref)
        (when (> capture-size (length (pg-are::are-backref-workspace-starts backref)))
          (psetf (pg-are::are-backref-workspace-starts backref)
                 (sql-regex-grow-scratch (pg-are::are-backref-workspace-starts backref) capture-size 'fixnum)
                 (pg-are::are-backref-workspace-ends backref)
                 (sql-regex-grow-scratch (pg-are::are-backref-workspace-ends backref) capture-size 'fixnum)))
        (sql-regex-retain-scratch pg-are::are-backref-workspace-frontier backref frontier-size 'fixnum)
        (when wide-variable-p
          (sql-regex-retain-scratch pg-are::are-backref-workspace-endpoints backref
                                    (pg-are::are-backref-endpoint-workspace-size text) 'bit))
        (when context
          (setf lookaround-bits
                (sql-regex-retain-scratch sql-regex-scratch-lookaround-bits scratch
                                          (pg-are::are-nfa-lookaround-workspace-size context text) 'bit)))))
    (let ((*sql-regex-scratch* :disabled))
      (funcall execute program text span #'check-for-interrupts lookaround-bits workspace))))

(defun execute-compiled-sql-regex (program text span)
  (etypecase program
    (pg-are::are-fixed-program (pg-are::are-execute-fixed-program program text span #'check-for-interrupts))
    (pg-are::are-nfa
     (values (if span
                 (pg-are::are-nfa-extract program text span #'check-for-interrupts)
                 (pg-are::are-nfa-match-p program text #'check-for-interrupts))
             t))
    (pg-are::are-wide-nfa (values (execute-wide-sql-regex program text span) t))
    (pg-are::are-backref
     (let ((prefix (pg-are::are-backref-prefix program)))
       (execute-sql-regex-reference
        program text span #'pg-are::are-backref-exec
        (pg-are::are-backref-frontier-size program) (pg-are::are-backref-wide-variable-p program)
        (if (pg-are::are-backref-wide-region-p prefix) (pg-are::are-backref-wide-region-program prefix) prefix))))
    (pg-are::are-capture-sequence
     (execute-sql-regex-reference
      program text span #'pg-are::are-capture-sequence-exec
      (pg-are::are-capture-sequence-frontier-size program) (pg-are::are-capture-sequence-wide-variable-p program)
      (pg-are::are-capture-sequence-assertion-context program)
      (pg-are::are-capture-sequence-capture-count program)
      (pg-are::are-capture-sequence-repeat-stack-p program)))))

(defun execute-general-sql-reference (text pattern span fold entry)
  ;; Compile the secondary matcher only when the primary cannot handle a match.
  (let ((general (if entry (sql-regex-cache-entry-general-reference entry) :uncompiled)))
    (when (eq general :uncompiled)
      (setf general (pg-are::are-compile-capture-sequence
                     (if entry (sql-regex-cache-entry-pattern entry) pattern) fold t))
      (when entry (setf (sql-regex-cache-entry-general-reference entry) general)))
    (when general
      (execute-compiled-sql-regex general text span))))

(declaim (inline execute-prepared-sql-regex))
(defun execute-prepared-sql-regex (program text pattern span fold entry)
  ;; Try the general matcher first at the length of the last successful retry.
  ;; If it declines, clear the hint and try the primary.
  (let ((general-first (and entry
                            (eql (sql-regex-cache-entry-general-reference-length entry) (length text)))))
    (when general-first
      (multiple-value-bind (matched handled)
          (execute-general-sql-reference text pattern span fold entry)
        (when handled (return-from execute-prepared-sql-regex (values matched t)))
        (setf (sql-regex-cache-entry-general-reference-length entry) nil)))
    (multiple-value-bind (matched handled) (execute-compiled-sql-regex program text span)
      (when handled (return-from execute-prepared-sql-regex (values matched t))))
    (when (and (not general-first) (pg-are::are-backref-p program))
      (multiple-value-bind (matched handled)
          (execute-general-sql-reference text pattern span fold entry)
        (when handled
          (when entry
            (setf (sql-regex-cache-entry-general-reference-length entry) (length text)))
          (values matched t))))))

(defun execute-sql-regex-fallback (text pattern span ignore-case)
  (let ((diagnostic (pg-are::are-regex-syntax-diagnostic pattern ignore-case)))
    (when diagnostic (ereport "2201B" "invalid regular expression: ~a" diagnostic)))
  (call-native-regex text pattern span ignore-case))

(defun execute-sql-regex (text pattern span &optional ignore-case)
  ;; Compiled matchers use simple strings. Preserve the active length of
  ;; adjustable strings and character offsets in displaced strings.
  (unless (simple-string-p text)
    (setf text (coerce text 'simple-string)))
  (unless (simple-string-p pattern)
    (setf pattern (coerce pattern 'simple-string)))
  (let ((capture-p (not (null span)))
        (fold (not (null ignore-case))))
    (multiple-value-bind (program entry) (sql-regex-cache-lookup pattern fold capture-p)
      (unless program
        (multiple-value-bind (matched handled diagnostic)
            (pg-are::are-literal-exec text pattern span ignore-case #'check-for-interrupts)
          (when diagnostic (ereport "2201B" "invalid regular expression: ~a" diagnostic))
          (when handled (return-from execute-sql-regex matched)))
        (let ((cache-fixed (not (eq *sql-regex-cache* :disabled))))
          (unless cache-fixed
            (multiple-value-bind (matched handled)
                (pg-are::are-fixed-exec text pattern span ignore-case #'check-for-interrupts)
              (when handled (return-from execute-sql-regex matched))))
          (setf program (or (when cache-fixed (pg-are::are-compile-fixed-program pattern fold))
                            (pg-are::are-compile-general pattern fold capture-p)))
          (when program
            (setf entry (sql-regex-cache-store pattern fold capture-p program)))))
      (when program
        (multiple-value-bind (matched handled)
            (execute-prepared-sql-regex program text pattern span fold entry)
          (when handled (return-from execute-sql-regex matched))))))
  (execute-sql-regex-fallback text pattern span ignore-case))

(defun sql-regex-match-p (text pattern &optional ignore-case)
  (execute-sql-regex text pattern nil ignore-case))

(defun sql-regexp-like-flags (options)
  "Resolve SQL match options in PostgreSQL order before compiling the pattern."
  (let ((syntax :advanced)
        (fold nil)
        (newline-stop nil)
        (newline-anchor nil)
        (expanded nil)
        (global nil))
    (loop for option across options
          do (case option
               ;; parse_re_flags clears REG_ADVANCED, including its REG_EXTENDED bit.
               ((#\b #\e) (setf syntax :basic))
               (#\c (setf fold nil))
               (#\g (setf global t))
               (#\i (setf fold t))
               ((#\m #\n) (setf newline-stop t newline-anchor t))
               (#\p (setf newline-stop t newline-anchor nil))
               (#\q (setf syntax :quote))
               (#\s (setf newline-stop nil newline-anchor nil))
               (#\t (setf expanded nil))
               (#\w (setf newline-stop nil newline-anchor t))
               (#\x (setf expanded t))
               (otherwise
                (ereport "22023" "invalid regular expression option: \"~a\"" option))))
    (when global
      (ereport "22023" "regexp_like() does not support the \"global\" option"))
    (when (and (eq syntax :quote) (or newline-stop newline-anchor expanded))
      (ereport "2201B" "invalid regular expression: invalid argument to regex function"))
    (values syntax fold newline-stop newline-anchor expanded)))

(defun sql-regexp-like (text pattern &optional (options ""))
  "Use the existing ARE matcher after folding the SQL flags and pattern prefix.
The matcher accepts embedded options, so encode the final options in one prefix."
  (when (zerop (length options))
    (return-from sql-regexp-like (sql-regex-match-p text pattern)))
  (multiple-value-bind (syntax fold newline-stop newline-anchor expanded)
      (sql-regexp-like-flags options)
    (when (and (eq syntax :advanced) (not (or newline-stop newline-anchor expanded)))
      (return-from sql-regexp-like (sql-regex-match-p text pattern fold)))
    (let ((start 0))
      ;; Directors can switch basic syntax back to ARE before embedded options.
      (when (and (not (eq syntax :quote))
                 (or (eq syntax :advanced)
                     (and (>= (length pattern) 4) (string= "***" pattern :end2 3))))
        (multiple-value-setq (start syntax fold newline-stop newline-anchor expanded)
          (pg-are::are-prefix pattern fold newline-stop newline-anchor expanded))
        (when (stringp start)
          (ereport "2201B" "invalid regular expression: ~a" start)))
      (let ((effective-pattern
              (with-output-to-string (out)
                (if (eq syntax :quote)
                    (write-string "***=" out)
                    (progn
                      (write-string "(?" out)
                      (case syntax
                        (:basic (write-char #\b out))
                        (:extended (write-char #\e out)))
                      (cond ((and newline-stop newline-anchor) (write-char #\n out))
                            (newline-stop (write-char #\p out))
                            (newline-anchor (write-char #\w out)))
                      (write-char (if expanded #\x #\t) out)
                      (write-char #\) out)))
                (write-string pattern out :start start))))
        (sql-regex-match-p text effective-pattern fold)))))

(defun regex-operator-p (operator)
  (case (length operator)
    (1 (char= (char operator 0) #\~))
    (2 (or (and (char= (char operator 0) #\!) (char= (char operator 1) #\~))
           (and (char= (char operator 0) #\~) (char= (char operator 1) #\*))))
    (3 (and (char= (char operator 0) #\!)
            (char= (char operator 1) #\~)
            (char= (char operator 2) #\*)))))

(defun sql-regex-operator (operator left right)
  (if (or (eq left +null+) (eq right +null+))
      +null+
      (let* ((negated (char= (char operator 0) #\!))
             (fold (char= (char operator (1- (length operator))) #\*))
             (matched (sql-regex-match-p left right fold)))
        (if negated (not matched) matched))))

(defun sql-regex-substring (text pattern)
  "Return the first capture or the whole match, using character offsets."
  (let ((span (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits)
                            :initial-element 0)))
    (declare (dynamic-extent span))
    (if (execute-sql-regex text pattern span)
        (subseq text (aref span 0) (aref span 1))
        +null+)))

(defun sql-similar-regex-pattern (pattern &optional (escape (string #\\)))
  "Translate a SQL regular expression to PostgreSQL ARE for matching or extraction."
  (when (> (length escape) 1)
    (ereport "22025" "invalid escape string"))
  (let ((escape-character (when (plusp (length escape)) (char escape 0)))
        (escaped-p nil)
        (separators 0)
        (bracket-depth 0)
        (class-position 0))
    (with-output-to-string (out)
      (write-string "^(?:" out)
      (loop for character across pattern
            do (cond
                 ;; With a multibyte escape, PostgreSQL copies multibyte
                 ;; pattern characters without advancing the class position.
                 ((and escape-character (> (char-code escape-character) 127)
                       (> (char-code character) 127))
                  (cond (escaped-p
                         (write-char #\\ out)
                         (write-char character out)
                         (setf escaped-p nil))
                        ((char= character escape-character) (setf escaped-p t))
                        (t (write-char character out))))
                 (escaped-p
                  (if (and (char= character #\") (zerop bracket-depth))
                      (progn
                        ;; SQL picks the shortest prefix and longest captured middle.
                        (write-string (case separators
                                        (0 "){1,1}?(")
                                        (1 "){1,1}(?:")
                                        (otherwise
                                         (ereport "2200C"
                                                  "SQL regular expression may not contain more than two escape-double-quote separators")))
                                      out)
                        (incf separators))
                      (progn
                        (write-char #\\ out)
                        (write-char character out)
                        (setf class-position 3)))
                  (setf escaped-p nil))
                 ((eql character escape-character) (setf escaped-p t))
                 ((plusp bracket-depth)
                  (when (char= character #\\) (write-char #\\ out))
                  (write-char character out)
                  (cond ((and (char= character #\]) (> class-position 2))
                         (decf bracket-depth))
                        ((char= character #\[)
                         (incf bracket-depth)
                         (setf class-position 3))
                        ((char= character #\^) (incf class-position))
                        (t (setf class-position 3))))
                 (t
                  (case character
                    (#\[ (setf bracket-depth 1 class-position 1) (write-char character out))
                    (#\% (write-string ".*" out))
                    (#\_ (write-char #\. out))
                    (#\( (write-string "(?:" out))
                    (otherwise
                     (when (find character "\\.^$") (write-char #\\ out))
                     (write-char character out))))))
      (write-string ")$" out))))

(defun sql-similar-substring (text pattern escape)
  (sql-regex-substring text (sql-similar-regex-pattern pattern escape)))
