;;;; Run with sbcl --script regex-literal.lisp /path/to/libpg-lisp-regex.so.
(require :asdf)
(asdf:load-asd (merge-pathnames "../pg-are/pg-are.asd" *load-truename*))
(asdf:load-system "pg-are")
(in-package #:pg-are)

(sb-alien:load-shared-object (second sb-ext:*posix-argv*))

(sb-alien:define-alien-routine ("pg_lisp_regex_substring" reference-substring) sb-alien:int
  (pattern sb-alien:system-area-pointer)
  (pattern-length sb-alien:size-t)
  (text sb-alien:system-area-pointer)
  (text-length sb-alien:size-t)
  (span sb-alien:system-area-pointer)
  (error-buffer sb-alien:system-area-pointer)
  (error-size sb-alien:size-t)
  (cancelled sb-alien:system-area-pointer))

(sb-alien:define-alien-routine ("pg_lisp_regex_match" reference-match) sb-alien:int
  (pattern sb-alien:system-area-pointer)
  (pattern-length sb-alien:size-t)
  (text sb-alien:system-area-pointer)
  (text-length sb-alien:size-t)
  (error-buffer sb-alien:system-area-pointer)
  (error-size sb-alien:size-t)
  (cancelled sb-alien:system-area-pointer))

(sb-alien:define-alien-routine ("pg_lisp_regex_repeat" reference-repeat) sb-alien:int
  (pattern sb-alien:system-area-pointer)
  (pattern-length sb-alien:size-t)
  (text sb-alien:system-area-pointer)
  (text-length sb-alien:size-t)
  (span sb-alien:system-area-pointer)
  (executions sb-alien:size-t))

(defun reference-points (string)
  (map '(simple-array (unsigned-byte 32) (*)) #'char-code string))

(defun make-span ()
  (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits)
                :initial-element 0))

(defun reference-exec (text pattern span diagnostic)
  (sb-sys:with-pinned-objects (text pattern span diagnostic)
    (reference-substring (sb-sys:vector-sap pattern) (length pattern)
                         (sb-sys:vector-sap text) (length text)
                         (sb-sys:vector-sap span) (sb-sys:vector-sap diagnostic)
                         (length diagnostic) (sb-sys:int-sap 0))))

(let ((expected (make-span))
      (actual (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("" "^" "$" "^$" "aa" "aa$" "^aa" "^aa$" "é🦉"
                     "aa]}" "(?i)^aA$" "(?i)É" "(?i)ii" "(?ip)AA" "***:a" "***:a$"
                     "***=" "***=^a$" "(?qx)[a]." "(?q)[a]." "(?et)aa"))
    (dolist (text '("" "a" "aa" "aaa" "baa" "aab" "baab" "aA" "AA" "aa]}"
                    "é🦉" "🦉é🦉" "é" "É" "ıi" "iI" "ſa" "^a$" "[a]."
                    #.(format nil "aa~%") #.(format nil "~%aa")))
      (let ((status (reference-exec (reference-points text) (reference-points pattern)
                                    expected diagnostic)))
        (multiple-value-bind (match handled)
            (are-literal-exec text pattern actual nil nil)
          (assert handled () "Literal matcher did not handle ~s" pattern)
          (assert (eql status (if match 0 1)) () "Status mismatch for ~s on ~s" pattern text)
          (when match
            (assert (equalp expected actual) () "Span mismatch for ~s on ~s" pattern text))))))
  (dolist (pattern '("(?b)a" "(?x)aa" "(?n)^a" "[z-a]" "(.)\\1" "a|b" "a*" "a\\$"))
    (assert (not (nth-value 1 (are-literal-exec "a" pattern actual nil nil)))))
  (dolist (pattern '("***?" "****" "(?f)a" "(?i" "(?i1)a"))
    (assert (> (reference-exec (reference-points "a") (reference-points pattern)
                               expected diagnostic)
               1))
    (multiple-value-bind (matched handled message)
        (are-literal-exec "a" pattern actual nil nil)
      (assert (and handled (not matched)))
      (assert (string= message
                       (sb-ext:octets-to-string diagnostic :end (position 0 diagnostic))))))
  (assert (are-literal-exec "WORD" "^word$" nil t nil))
  (multiple-value-bind (match handled)
      (are-literal-exec "WORD" "(?c)^word$" nil t nil)
    (assert (and handled (not match))))
  (setf (aref actual 0) 7 (aref actual 1) 9)
  (assert (not (are-literal-exec "a" "b" actual nil nil)))
  (assert (and (= (aref actual 0) 7) (= (aref actual 1) 9)))
  (let ((text (make-string 20000 :initial-element #\a))
        (polls 0))
    (assert (eq :cancelled
                (catch 'cancelled
                  (are-literal-exec text "b" actual nil
                                    (lambda ()
                                      (when (= (incf polls) 3)
                                        (throw 'cancelled :cancelled)))))))))

(defun literal-test-poll () nil)

(defun measure-literal (text pattern span iterations)
  (let ((start (get-internal-run-time))
        (bytes (sb-ext:get-bytes-consed)))
    (dotimes (i iterations)
      (are-literal-exec text pattern span nil #'literal-test-poll))
    (values (- (get-internal-run-time) start)
            (- (sb-ext:get-bytes-consed) bytes))))

(defun measure-reference (text pattern span diagnostic iterations)
  (let ((start (get-internal-run-time)))
    (dotimes (i iterations)
      (reference-exec text pattern span diagnostic))
    (- (get-internal-run-time) start)))

(let ((span (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (iterations 10000))
  (dolist (case (list (list "short hit" "abcdef" "^abcdef$")
                      (list "late hit" (concatenate 'string (make-string 2048 :initial-element #\x)
                                                    "needle") "needle")
                      (list "long miss" (make-string 4096 :initial-element #\x) "needle")
                      (list "folded hit" "aBcDeF" "(?i)^abcdef$")
                      (list "multibyte hit" "é-a🦉b" "🦉b")))
    (destructuring-bind (label text pattern) case
      (let ((text-points (reference-points text))
            (pattern-points (reference-points pattern)))
        (measure-literal text pattern span 1000)
        (let ((c-time (measure-reference text-points pattern-points span diagnostic iterations)))
          (multiple-value-bind (lisp-time bytes) (measure-literal text pattern span iterations)
            (assert (zerop bytes) () "~a allocated ~d bytes" label bytes)
            (format t "~a: Lisp ~,2f us, C ~,2f us, ~d Lisp bytes~%" label
                    (/ (* 1000000.0 lisp-time) iterations internal-time-units-per-second)
                    (/ (* 1000000.0 c-time) iterations internal-time-units-per-second)
                    bytes)))))))

(let ((atoms (make-array 256 :element-type '(unsigned-byte 32)))
      (expected (make-span))
      (actual (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("." "^.$" "a.." "(?n)^.$" "(?p)." "(?w)^.$"
                     "\\A.\\Z" "(?n)\\A." "(?n).\\Z" "(?n)\\A$" "(?n)^\\Z"
                     "(?n)^$" "(?n)b$" "(?w)^b" "(?n)\\D" "(?n)\\W" "(?n)\\s"
                     "^\\d\\s\\w$" "\\D\\S\\W" "(?i)\\u0041\\x42\\U00000043"
                     "\\u00e9\\U0001f989" "\\a\\b\\B\\cA\\e\\f\\n\\r\\t\\v"
                     "a\\+b" "\\é" "abc\\$" "(?e)\\d" "\\x00000000000000002e"
                     "\\u0000" "\\U00110000"))
    (dolist (text (list "" "abc" "abc$" "é🦉" "é" "🦉" "a+b" "d" "." "a"
                        "aBC" "x1 Z" "!éü" "ᵃ" (string (code-char 0))
                        (format nil "~%") (format nil "~%b~%") (format nil "a~%b~%c")
                        (map 'string #'code-char '(7 8 92 1 27 12 10 13 9 11))))
      (let ((status (reference-exec (reference-points text) (reference-points pattern)
                                    expected diagnostic)))
        (multiple-value-bind (match handled)
            (are-fixed-exec text pattern actual nil nil atoms)
          (assert handled () "Fixed-width matcher declined ~s" pattern)
          (assert (= status (if match 0 1)) () "Status mismatch for ~s on ~s" pattern text)
          (when match
            (assert (equalp expected actual) () "Span mismatch for ~s on ~s" pattern text))))))
  (dolist (pattern '("\\mword" "\\1" "\\x7fffffff" "\\u123" "\\z" ".*" "(a)\\1" "[z-a]" "\\"))
    (assert (not (nth-value 1 (are-fixed-exec "a" pattern actual nil nil atoms)))))
  (let ((before (sb-ext:get-bytes-consed)))
    (dotimes (index 10000)
      (assert (are-fixed-exec "a0" "^.\\d$" actual nil #'literal-test-poll))
      (assert (not (nth-value 1 (are-fixed-exec "a0" ".*" actual nil #'literal-test-poll)))))
    (assert (= before (sb-ext:get-bytes-consed)) ()
            "Fixed-width matching with default workspace allocated"))
  (dolist (workload (list (list "newline-anchored hit" (format nil "z~%aB9~%") "(?in)^\\u0041.\\d$")
                          (list "late class hit"
                                (concatenate 'string (make-string 2048 :initial-element #\x) "9 Ab")
                                "\\d\\s\\w.")
                          (list "class miss" (make-string 4096 :initial-element #\x) "\\d\\s")))
    (destructuring-bind (label text pattern) workload
      (let* ((text-points (reference-points text))
             (pattern-points (reference-points pattern))
             (iterations 10000)
             (reference-time
               (measure-reference text-points pattern-points expected diagnostic iterations))
             (start (get-internal-run-time))
             (before (sb-ext:get-bytes-consed)))
        (dotimes (index iterations)
          (are-fixed-exec text pattern actual nil #'literal-test-poll atoms))
        (let ((bytes (- (sb-ext:get-bytes-consed) before))
              (elapsed (- (get-internal-run-time) start)))
          (assert (zerop bytes) () "Fixed-width matcher allocated ~d bytes" bytes)
          (format t "~a: Lisp ~,2f us, C ~,2f us, ~d Lisp bytes~%" label
                  (/ (* 1000000.0 elapsed) iterations internal-time-units-per-second)
                  (/ (* 1000000.0 reference-time) iterations internal-time-units-per-second)
                  bytes))))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (long (make-string 90 :initial-element #\a)))
  (dolist (workload (list (list "^a{80}b+$" (concatenate 'string (subseq long 0 80) "bb"))
                          (list "^(?:a|bc){0,50}d$" (concatenate 'string (subseq long 0 50) "d"))
                          (list "(?ni)^(?:a{80}|[B-D]{100})\\M$"
                                (concatenate 'string long (string #\Newline)
                                             (make-string 100 :initial-element #\B)))
                          (list "(?:a{80}b|)*c" (concatenate 'string (subseq long 0 80) "bc"))))
    (destructuring-bind (pattern hit) workload
      (let* ((program (are-compile-nfa pattern nil nil t))
             (pattern-points (reference-points pattern)))
        (assert (are-wide-nfa-p program))
        (let ((scratch (make-array (are-wide-nfa-workspace-size program)
                                   :element-type 'fixnum :initial-element -1)))
          (dolist (text (list "" "a" long hit (concatenate 'string hit "x")))
            (let* ((points (reference-points text))
                   (status
                     (sb-sys:with-pinned-objects (points pattern-points diagnostic)
                       (reference-match
                        (sb-sys:vector-sap pattern-points) (length pattern-points)
                        (sb-sys:vector-sap points) (length points)
                        (sb-sys:vector-sap diagnostic) (length diagnostic) (sb-sys:int-sap 0)))))
              (assert (= status (if (are-wide-nfa-match-p program text nil scratch) 0 1)))))
          (let ((bytes (sb-ext:get-bytes-consed)))
            (dotimes (index 5000)
              (assert (are-wide-nfa-match-p program hit nil scratch)))
            (assert (= bytes (sb-ext:get-bytes-consed)))))))))

(let* ((program (are-compile-nfa "a{100}b+$" nil nil t))
       (text (make-string 3000 :initial-element #\x))
       (scratch (make-array (are-wide-nfa-workspace-size program) :element-type 'fixnum))
       (polls 0))
  (assert (eq :cancelled
              (catch 'cancelled
                (are-wide-nfa-match-p program text
                                      (lambda ()
                                        (when (= (incf polls) 3)
                                          (throw 'cancelled :cancelled)))
                                      scratch))))
  (assert (not (are-wide-nfa-match-p program text nil scratch))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (span (make-span))
      (expected (make-span))
      (long (make-string 90 :initial-element #\a)))
  (dolist (workload
           (list (list "(a{80,90})" (concatenate 'string "z" long "bb"))
                 (list "z(a{80,90}?)" (concatenate 'string "qz" long "bb"))
                 (list "z(a{80,90})bc" (concatenate 'string "qz" long "bc"))
                 (list "(?:ab|a){70,75}" (concatenate 'string long "b" long))
                 (list "^(?:a{80}b|)*c" (concatenate 'string (subseq long 0 80) "bc"))))
    (destructuring-bind (pattern hit) workload
      (let* ((program (are-compile-nfa pattern nil t t))
             (pattern-points (reference-points pattern)))
        (assert (and (are-wide-nfa-p program) (are-wide-nfa-extractable-p program)))
        (let ((scratch (make-array (are-wide-nfa-extract-workspace-size program)
                                   :element-type 'fixnum :initial-element 1)))
          (dolist (text (list "" "a" long hit (concatenate 'string "y" hit hit)))
            (let* ((status (reference-exec (reference-points text) pattern-points
                                           expected diagnostic))
                   (found (are-wide-nfa-extract program text span nil scratch)))
              (assert (= status (if found 0 1)) () "Span status for ~s on ~s" pattern text)
              (when found
                (assert (equalp expected span) () "Span for ~s on ~s" pattern text))))
          (let ((bytes (sb-ext:get-bytes-consed)))
            (dotimes (index 5000)
              (assert (are-wide-nfa-extract program hit span nil scratch)))
            (assert (= bytes (sb-ext:get-bytes-consed)))))))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (span (make-span))
      (expected (make-span))
      (prefix (make-string 80 :initial-element #\a)))
  (dolist (workload '(("^a{80}(?=bc)b+c$" "bc")
                      ("^a{80}(?!bd)(b.+)$" "bc")
                      ("^a{80}(?<=aa)(b+)$" "bb")
                      ("^a{80}(?<!ab)(b+)$" "bb")
                      ("(?i)^a{80}(?=[B-D])(.+)$" "Bc")
                      ("^a{80}(?=b(?=c)c)(b.+)$" "bc")))
    (destructuring-bind (pattern suffix) workload
      (let* ((program (are-compile-nfa pattern nil t t))
             (pattern-points (reference-points pattern))
             (text (concatenate 'string prefix suffix)))
        (assert (and (are-wide-nfa-p program) (are-wide-nfa-extractable-p program)))
        (let ((scratch (make-array (are-wide-nfa-extract-workspace-size program)
                                   :element-type 'fixnum))
              (bits (make-array (are-nfa-lookaround-workspace-size program text)
                                :element-type 'bit :initial-element 1)))
          (dolist (input (list "" prefix text (concatenate 'string prefix "bd")
                               (concatenate 'string prefix "zz")))
            (let* ((status (reference-exec (reference-points input) pattern-points
                                           expected diagnostic))
                   (found (are-wide-nfa-extract program input span nil scratch bits)))
              (assert (= status (if found 0 1)))
              (assert (eq found (are-wide-nfa-match-p program input nil scratch bits)))
              (when found (assert (equalp expected span)))))
          (let ((bytes (sb-ext:get-bytes-consed)))
            (dotimes (index 5000)
              (assert (are-wide-nfa-match-p program text nil scratch bits))
              (assert (are-wide-nfa-extract program text span nil scratch bits)))
            (assert (= bytes (sb-ext:get-bytes-consed)))))))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (span (make-span))
      (expected (make-span))
      (prefix (make-string 80 :initial-element #\a)))
  (dolist (workload '(("(?=(?:a{80}b))a" "" "bc")
                      ("(?!(?:a{80}b))a" "" "bc")
                      ("(?<=a{80}b)c" "" "bc")
                      ("(?<!a{80}b)c" "" "cc")
                      ("(?i)(?<=^a{80}(?=b)b)(c)" "" "bC")
                      ("^a{80}(?<=^a{80})(b)" "" "bc")
                      ("^(?=a{80}(?=bc$)bc)(a{80})bc$" "" "bc")))
    (destructuring-bind (pattern before after) workload
      (let* ((program (are-compile-nfa pattern nil t t))
             (pattern-points (reference-points pattern))
             (text (concatenate 'string before prefix after))
             (frontier-size (are-lookaround-frontier-size program))
             (wide (are-wide-nfa-p program))
             (doubled (concatenate 'string text text))
             (bits (make-array (are-nfa-lookaround-workspace-size program doubled)
                               :element-type 'bit :initial-element 1))
             (assertion-frontier (make-array frontier-size :element-type 'fixnum
                                                           :initial-element -1))
             (scratch (when wide
                        (make-array (are-wide-nfa-extract-workspace-size program)
                                    :element-type 'fixnum)))
             (origins (make-array +are-nfa-states+ :element-type 'fixnum))
             (next-origins (make-array +are-nfa-states+ :element-type 'fixnum)))
        (assert (plusp frontier-size))
        (flet ((extract (input)
                 (if wide
                     (are-wide-nfa-extract program input span nil scratch bits assertion-frontier)
                     (are-nfa-extract program input span nil origins next-origins bits assertion-frontier)))
               (match-p (input)
                 (if wide
                     (are-wide-nfa-match-p program input nil scratch bits assertion-frontier)
                     (are-nfa-match-p program input nil bits assertion-frontier))))
          (dolist (input (list "" prefix text doubled (concatenate 'string prefix "dc")))
            (let* ((status (reference-exec (reference-points input) pattern-points
                                           expected diagnostic))
                   (found (extract input)))
              (assert (= status (if found 0 1)) () "~s on ~s" pattern input)
              (assert (eq found (match-p input)))
              (when found (assert (equalp expected span)))))
          (let ((bytes (sb-ext:get-bytes-consed)))
            (dotimes (index 5000)
              (assert (match-p text))
              (assert (extract text)))
            (assert (= bytes (sb-ext:get-bytes-consed)))))))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (span (make-span))
      (expected (make-span))
      (prefix (make-string 80 :initial-element #\a)))
  (dolist (workload '(("a{70,85}(a+)b+" "bc")
                      ("a{70,85}?(a+)b+" "bc")
                      ("a{70,85}(a+?)b+" "bc")
                      ("a{70,85}(b)|c" "b")
                      ("a{70,85}(b)?c+" "bcc")
                      ("(?:a{70,85}(b|c)){1,2}" "bc")
                      ("a{70,85}(a+)(?=b)b+" "bc")))
    (destructuring-bind (pattern suffix) workload
      (let* ((program (are-compile-nfa pattern nil t t))
             (pattern-points (reference-points pattern))
             (text (concatenate 'string prefix suffix))
             (long (concatenate 'string "z" text text))
             (scratch (make-array (are-wide-nfa-extract-workspace-size program)
                                  :element-type 'fixnum :initial-element 1))
             (bits (make-array (are-wide-nfa-capture-workspace-size program long)
                               :element-type 'bit :initial-element 1))
             (lookaround-bits (make-array (are-nfa-lookaround-workspace-size program long)
                                          :element-type 'bit :initial-element 1)))
        (assert (are-wide-nfa-capture-plan program))
        (flet ((extract (input)
                 (are-wide-nfa-extract program input span nil scratch lookaround-bits nil bits)))
          (dolist (input (list "" "c" prefix text long (concatenate 'string prefix "cc")))
            (let* ((status (reference-exec (reference-points input) pattern-points
                                           expected diagnostic))
                   (found (extract input)))
              (assert (= status (if found 0 1)) () "~s on ~s" pattern input)
              (when found (assert (equalp expected span) () "~s on ~s" pattern input))))
          (let ((bytes (sb-ext:get-bytes-consed)))
            (dotimes (index 5000)
              (assert (extract text)))
            (assert (= bytes (sb-ext:get-bytes-consed)))))))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (span (make-span))
      (expected (make-span))
      (long (make-string 80 :initial-element #\a)))
  (dolist (workload
           (list (list "^a{80}(b+)\\1$" (concatenate 'string long "bbbb"))
                 (list "^(a{80})-\\1$" (concatenate 'string long "-" long))
                 (list "^(b)a{80}\\1c$" (concatenate 'string "b" long "bc"))
                 (list "^(b)\\1a{80}$" (concatenate 'string "bb" long))
                 (list "(?i)a{80}(b)\\1" (concatenate 'string "xyz" long "bB"))
                 (list "^a{80}(?=bb)(b)\\1$" (concatenate 'string long "bb"))
                 (list "^(a*)(?:\\1{0,2}b{62})+$" (make-string 62 :initial-element #\b))
                 (list "^(a?)(?:b{62}\\1c?)+" (make-string 62 :initial-element #\b))
                 (list "^(a?)(?:b?\\1c{62})+$" (make-string 62 :initial-element #\c))))
    (destructuring-bind (pattern text) workload
      (let* ((program (are-compile-backref pattern nil))
             (pattern-points (reference-points pattern))
             (workspace (make-are-backref-workspace (are-backref-frontier-size program)))
             (context (are-backref-prefix program))
             (nfa (if (are-backref-wide-region-p context)
                      (are-backref-wide-region-program context)
                      context))
             (bits (make-array (are-nfa-lookaround-workspace-size nfa text) :element-type 'bit)))
        (assert (plusp (are-backref-frontier-size program)))
        (fill (are-backref-workspace-frontier workspace) 1)
        (dolist (input (list "" "bbbb" text (concatenate 'string text "x")))
          (let ((status (reference-exec (reference-points input) pattern-points
                                        expected diagnostic)))
            (multiple-value-bind (found handled)
                (are-backref-exec program input span nil nil workspace)
              (assert handled)
              (assert (= status (if found 0 1)) () "~s on ~s" pattern input)
              (when found (assert (equalp expected span))))))
        (let ((bytes (sb-ext:get-bytes-consed)))
          (dotimes (index 5000)
            (assert (are-backref-exec program text span nil bits workspace)))
          (assert (= bytes (sb-ext:get-bytes-consed))))))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (span (make-span))
      (expected (make-span))
      (a (make-string 72 :initial-element #\a))
      (b (make-string 72 :initial-element #\b)))
  (dolist (workload
           (list (list "^(a{65,80})-\\1$" (concatenate 'string a "-" a))
                 (list "^a{65,80}(a+)\\1$" (concatenate 'string a "aa"))
                 (list "^a{65,80}?(a+)\\1$" (concatenate 'string a "aa"))
                 (list "^(b)a{65,80}\\1c$" (concatenate 'string "b" a "bc"))
                 (list "^(b)\\1a{65,80}$" (concatenate 'string "bb" a))
                 (list "^(a{65,80})(?:b{65,80}\\1){1,2}$"
                       (concatenate 'string a b a b a))))
    (destructuring-bind (pattern text) workload
      (let* ((program (are-compile-backref pattern nil))
             (pattern-points (reference-points pattern))
             (workspace (make-are-backref-workspace
                         (are-backref-frontier-size program)
                         (are-backref-endpoint-workspace-size (concatenate 'string text "x")))))
        (assert (are-backref-wide-variable-p program))
        (fill (are-backref-workspace-frontier workspace) 1)
        (fill (are-backref-workspace-endpoints workspace) 1)
        (dolist (input (list "" "bbbb" a text (concatenate 'string text "x")))
          (let ((status (reference-exec (reference-points input) pattern-points
                                        expected diagnostic)))
            (multiple-value-bind (found handled)
                (are-backref-exec program input span nil nil workspace)
              (assert handled)
              (assert (= status (if found 0 1)) () "~s on ~s" pattern input)
              (when found (assert (equalp expected span))))))
        (let ((bytes (sb-ext:get-bytes-consed)))
          (dotimes (index 5000)
            (assert (are-backref-exec program text span nil nil workspace)))
          (assert (= bytes (sb-ext:get-bytes-consed))))))))

(let* ((body (make-string 300 :initial-element #\a))
       (text (concatenate 'string body "bbb"))
       (pattern (concatenate 'string "^" body "(b+)$"))
       (reference-pattern (concatenate 'string "^" body "(b+)\\1$"))
       (reference-text (concatenate 'string body "bbbb"))
       (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
       (span (make-span))
       (expected (make-span))
       (nfa (are-compile-nfa pattern nil t t))
       (scratch (make-array (are-wide-nfa-extract-workspace-size nfa) :element-type 'fixnum))
       (backref (are-compile-backref reference-pattern nil))
       (workspace (make-are-backref-workspace (are-backref-frontier-size backref))))
  (assert (are-wide-nfa-p nfa))
  (assert (plusp (are-backref-frontier-size backref)))
  (dolist (workload (list (list pattern text
                                (lambda (input) (are-wide-nfa-extract nfa input span nil scratch)))
                          (list reference-pattern reference-text
                                (lambda (input) (are-backref-exec backref input span nil nil workspace)))))
    (destructuring-bind (pattern input match) workload
      (dolist (text (list "" input (concatenate 'string input "x")))
        (let ((status (reference-exec (reference-points text) (reference-points pattern)
                                      expected diagnostic)))
          (assert (= status (if (funcall match text) 0 1)))
          (when (zerop status) (assert (equalp expected span)))))
      (let ((bytes (sb-ext:get-bytes-consed)))
        (dotimes (index 5000) (assert (funcall match input)))
        (assert (= bytes (sb-ext:get-bytes-consed))))))
  (flet ((nested (depth opening closing &optional (body "a"))
           (with-output-to-string (stream)
             (dotimes (index depth) (write-string opening stream))
             (write-string body stream)
             (dotimes (index depth) (write-string closing stream)))))
    (dolist (workload (list (nested 512 "(" ")")
                            (concatenate 'string "(?b)"
                                         (nested 512 "\\(" "\\)"))))
      (let ((program (are-compile-nfa workload nil t t)))
        (assert (are-nfa-p program))
        (assert (zerop (reference-exec (reference-points "a") (reference-points workload)
                                       expected diagnostic)))
        (assert (are-nfa-extract program "a" span nil))
        (assert (equalp expected span))))
    (let* ((pattern (nested 511 "(?:" ")" "(a)\\1"))
           (program (are-compile-reference-pattern pattern nil t)))
      (assert (zerop (reference-exec (reference-points "aa") (reference-points pattern)
                                     expected diagnostic)))
      (assert (etypecase program
                (are-backref (are-backref-exec program "aa" span nil))
                (are-capture-sequence (are-capture-sequence-exec program "aa" span nil))))
      (assert (equalp expected span)))
    (let* ((body "^(a)(?:\\1|b)(a*)\\2$")
           (pattern (nested 700 "(?:" ")" body))
           (program (are-compile-reference-pattern pattern nil t)))
      (assert (zerop (reference-exec (reference-points "aaaa") (reference-points body)
                                     expected diagnostic)))
      (assert (are-capture-sequence-exec program "aaaa" span nil))
      (assert (equalp expected span))
      (multiple-value-bind (found handled) (are-capture-sequence-exec program "aaab" span nil)
        (assert (and handled (not found)))))
    (let ((program (are-compile-nfa (nested (1- +are-group-depth-limit+) "(" ")") nil t t)))
      (assert (are-nfa-extract program "a" span nil))
      (assert (equalp span #(0 1))))
    (let ((outer-capture (are-compile-nfa (nested 700 "(" ")" "a+?|bb") nil t t))
          (inner-capture (are-compile-nfa (nested 700 "(?:" ")" "(a+)b") nil t t)))
      (assert (are-nfa-extract outer-capture "aa" span nil))
      (assert (equalp span #(0 2)))
      (assert (are-nfa-extract inner-capture "aab" span nil))
      (assert (equalp span #(0 2))))
    (let* ((body "(a+?)\\1|b+")
           (pattern (format nil "^~a$" (nested 700 "(?:" ")" body)))
           (program (are-compile-reference-pattern pattern nil t)))
      (assert (are-capture-sequence-exec program "aaaa" span nil))
      (assert (equalp span #(0 2))))
    (let* ((pattern (format nil "^a~ab$" (nested 700 "(" ")" "[ab]+")))
           (program (are-compile-nfa pattern nil t t)))
      (assert (are-nfa-extract program "aabb" span nil))
      (assert (equalp span #(1 3))))
    (assert (equal "parentheses () not balanced"
                   (are-regex-syntax-diagnostic (nested 1000 "(" ")" "(") nil)))
    (assert (not (are-compile-nfa (nested 1000 "(" ")?") nil t t)))
    (assert (not (are-compile-nfa (nested (1+ +are-group-depth-limit+) "(" ")") nil t t)))
    (assert (not (are-compile-nfa
                  (concatenate 'string "(?b)" (nested (1+ +are-group-depth-limit+) "\\(" "\\)"))
                  nil t t))))
  (assert (not (are-compile-nfa (make-string (1+ +are-pattern-length-limit+) :initial-element #\a)
                                nil nil t))))

(let ((program (are-compile-reference-pattern "^b((?:(?=ab)){0}(){1,1}?)*\\2$" nil t)))
  (assert (are-capture-sequence-p program))
  (assert (null (are-capture-sequence-assertion-context program)))
  (assert (are-capture-sequence-exec program "b" (make-span) nil)))

(defun many-capture-pattern (count)
  (with-output-to-string (stream)
    (write-char #\^ stream)
    (dotimes (index count) (write-string "(a)" stream))
    (format stream "\\~d$" count)))

(let* ((count (1+ +are-capture-slots+))
       (pattern (many-capture-pattern count))
       (text (make-string (1+ count) :initial-element #\a))
       (program (are-compile-capture-sequence pattern nil))
       (span (make-span)))
  (assert (= count (are-capture-sequence-capture-count program)))
  (dolist (workspace (list nil (make-are-backref-workspace)
                           (make-are-backref-workspace 0 0 count)))
    (assert (are-capture-sequence-exec program text span nil nil workspace))
    (assert (equalp span #(0 1)))))


(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (span (make-span))
      (expected (make-span)))
  (dolist (workload '(("[a-f]+" "bDz" t)
                      ("(?i)[a-f]+(z+)" "BDzz" t)
                      ("(?i)[A-F]+(z+)" "bdzz" t)
                      ("[α-ω]+(🦉+)" "λβ🦉🦉" t)
                      ("(?:[a-f]|[e-j])+(z+)" "gjzz" t)
                      ("[a-f]*z" "z" nil)
                      ("[^a-f]+z" "z" nil)))
    (destructuring-bind (pattern suffix optimized) workload
      (let* ((program (are-compile-nfa pattern nil t))
             (pattern-points (reference-points pattern))
             (long (concatenate 'string (make-string 5000 :initial-element #\X) suffix)))
        (assert (eql optimized (not (null (are-nfa-leading-range program)))))
        (dolist (text (list long
                            (when (every (lambda (character) (typep character 'base-char)) long)
                              (coerce long 'simple-base-string))
                            (make-string 5000 :initial-element #\X)))
          (when text
            (let* ((status (reference-exec (reference-points text) pattern-points
                                           expected diagnostic))
                   (found (are-nfa-extract program text span nil)))
              (assert (= status (if found 0 1)) () "~s / ~s" pattern status)
              (assert (eq found (are-nfa-match-p program text nil)))
              (when found (assert (equalp expected span)))))))))
  (let* ((body (make-string 5000 :element-type 'base-char :initial-element #\X))
         (text (format nil "~a~%dz~%ef" body))
         (pattern "(?in)^([A-F]Z)$")
         (status (reference-exec (reference-points text) (reference-points pattern)
                                 expected diagnostic)))
    (multiple-value-bind (found handled) (are-fixed-exec text pattern span nil nil)
      (assert handled)
      (assert (= status (if found 0 1)))
      (assert (and found (equalp expected span)))))
  (let ((program (are-compile-nfa "[a-f]+" nil))
        (text (make-string 9000 :initial-element #\X))
        (polls 0))
    (assert (eq :cancelled
                (catch 'cancelled
                  (are-nfa-match-p program text (lambda ()
                                                  (when (= (incf polls) 3) (throw 'cancelled :cancelled)))))))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (span (make-span))
      (expected (make-span))
      (a (make-string 80 :initial-element #\a)))
  (dolist (workload
           (list (list "^(?=a{80}b)(a+)\\1b$" (concatenate 'string a "b"))
                 (list "^(a+)(?<=^a{80})b\\1$" (concatenate 'string a "b" a))
                 (list "^(?!a{80}c)(a+)\\1b$" (concatenate 'string a "b"))
                 (list "^(?=a{80}(?<=^a{80})b)(a+)\\1b$" (concatenate 'string a "b"))
                 (list "^(?=a{80}b)(a+)(b+)\\2\\1$"
                       (concatenate 'string a "bb" a))
                 (list "^(?=a{80}b)(a+)(b+)\\2\\1$|c"
                       (concatenate 'string a "bb" a))))
    (destructuring-bind (pattern text) workload
      (let* ((program (are-compile-reference-pattern pattern nil t))
             (context (etypecase program
                        (are-backref (are-backref-prefix program))
                        (are-capture-sequence (are-capture-sequence-assertion-context program))))
             (frontier-size (etypecase program
                              (are-backref (are-backref-frontier-size program))
                              (are-capture-sequence (are-lookaround-frontier-size context))))
             (pattern-points (reference-points pattern))
             (long (concatenate 'string text "x"))
             (workspace (make-are-backref-workspace frontier-size))
             (bits (make-array (are-nfa-lookaround-workspace-size context long)
                               :element-type 'bit :initial-element 1)))
        (assert (plusp frontier-size))
        (fill (are-backref-workspace-frontier workspace) 1)
        (flet ((extract (input)
                 (etypecase program
                   (are-backref (are-backref-exec program input span nil bits workspace))
                   (are-capture-sequence
                    (are-capture-sequence-exec program input span nil bits workspace)))))
          (dolist (input (list "" "c" a text long))
            (let ((status (reference-exec (reference-points input) pattern-points
                                          expected diagnostic)))
              (multiple-value-bind (found handled) (extract input)
                (assert handled)
                (assert (= status (if found 0 1)) () "~s on ~s" pattern input)
                (when found (assert (equalp expected span))))))
          (let ((bytes (sb-ext:get-bytes-consed)))
            (dotimes (index 5000) (assert (extract text)))
            (assert (= bytes (sb-ext:get-bytes-consed)))))))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (span (make-span))
      (expected (make-span))
      (a (make-string 72 :initial-element #\a)))
  (dolist (workload
           (list (list "^(a{65,80})(b+)\\2\\1$" (concatenate 'string a "bb" a))
                 (list "^(a{65,80}?)(a+)(b+)\\3\\2\\1$"
                       (concatenate 'string a "aaaa" "bb" a "aaaa"))
                 (list "^a{65,80}(b+)(c+)\\2\\1$" (concatenate 'string a "bccb"))
                 (list "^(b+)(c+)a{65,80}\\2\\1$" (concatenate 'string "bc" a "cb"))
                 (list "^(a{65,80})(b+)\\2\\1$|x" (concatenate 'string a "bb" a))
                 (list "^((a{65,80})|(c{65,80}))(b+)\\4\\2$"
                       (concatenate 'string a "bb" a))))
    (destructuring-bind (pattern text) workload
      (let* ((program (are-compile-reference-pattern pattern nil t))
             (pattern-points (reference-points pattern))
             (long (concatenate 'string text "x"))
             (workspace
               (make-are-backref-workspace (are-capture-sequence-frontier-size program)
                                           (are-backref-endpoint-workspace-size long))))
        (assert (are-capture-sequence-wide-variable-p program))
        (fill (are-backref-workspace-frontier workspace) 1)
        (fill (are-backref-workspace-endpoints workspace) 1)
        (dolist (input (list "" "x" a text long))
          (let ((status (reference-exec (reference-points input) pattern-points
                                        expected diagnostic)))
            (multiple-value-bind (found handled)
                (are-capture-sequence-exec program input span nil nil workspace)
              (assert handled)
              (assert (= status (if found 0 1)) () "~s on ~s" pattern input)
              (when found (assert (equalp expected span))))))
        (let ((bytes (sb-ext:get-bytes-consed)))
          (dotimes (index 5000)
            (assert (are-capture-sequence-exec program text span nil nil workspace)))
          (assert (= bytes (sb-ext:get-bytes-consed))))))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (span (make-span))
      (expected (make-span))
      (a (make-string 72 :initial-element #\a)))
  (dolist (workload
           (list (list "^((a{65,80})(b+))\\2\\3$" (concatenate 'string a "bb" a "bb"))
                 (list "^((a{65,80}?)(a+))b\\2\\3$" (concatenate 'string a "b" a))
                 (list "^(a{65,80}b){1,2}(c+)\\2\\1$"
                       (concatenate 'string a "b" a "bcc" a "b"))
                 (list "^(a{65,80}b){0,2}(c+)\\2\\1$"
                       (concatenate 'string a "b" a "bcc" a "b"))
                 (list "^(a{65,80}b)*(c+)\\2\\1$"
                       (concatenate 'string a "b" a "bcc" a "b"))))
    (destructuring-bind (pattern text) workload
      (let* ((program (are-compile-capture-sequence pattern nil))
             (pattern-points (reference-points pattern))
             (long (concatenate 'string text "x"))
             (workspace
               (make-are-backref-workspace (are-capture-sequence-frontier-size program)
                                           (are-backref-endpoint-workspace-size long))))
        (assert (are-capture-sequence-wide-variable-p program))
        (fill (are-backref-workspace-frontier workspace) 1)
        (fill (are-backref-workspace-endpoints workspace) 1)
        (dolist (input (list "" "cc" a text long))
          (let ((status (reference-exec (reference-points input) pattern-points
                                        expected diagnostic)))
            (multiple-value-bind (found handled)
                (are-capture-sequence-exec program input span nil nil workspace)
              (assert handled)
              (assert (= status (if found 0 1)) () "~s on ~s" pattern input)
              (when found (assert (equalp expected span))))))
        (let ((bytes (sb-ext:get-bytes-consed)))
          (dotimes (index 5000)
            (assert (are-capture-sequence-exec program text span nil nil workspace)))
          (assert (= bytes (sb-ext:get-bytes-consed))))))))

(let ((workspace (make-array +are-nfa-states+ :element-type 'fixnum))
      (next-workspace (make-array +are-nfa-states+ :element-type 'fixnum))
      (span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (workload '(("a|b" 25 #\b) ("a|b" 48 #\b)
                      ("[a-d]|[c-h]|i" 48 #\h)
                      ("[α-δ]|[γ-ω]|🦉" 48 #\λ)
                      ("[[:digit:]]|[A-F]" 48 #\7)
                      ("[A-D]|[C-H]" 48 #\h "(?i)")))
    (destructuring-bind (alternatives bound character &optional (prefix "")) workload
      (let* ((pattern (format nil "~a^((?:~a){0,~d})c$" prefix alternatives bound))
             (program (are-compile-nfa pattern nil t))
             (input (concatenate 'string (make-string bound :initial-element character) "c")))
        (assert (and program (are-nfa-extractable-p program)))
        (assert (= (+ bound 4) (length (are-nfa-atoms program))))
        (dolist (text (list "" "c" "aabc" input (concatenate 'string "a" input)))
          (let ((status (reference-exec (reference-points text) (reference-points pattern)
                                        expected diagnostic))
                (found (are-nfa-extract program text span nil workspace next-workspace)))
            (assert (= status (if found 0 1)))
            (when found (assert (equalp expected span)))))
        (let ((bytes (sb-ext:get-bytes-consed)))
          (dotimes (index 10000)
            (assert (are-nfa-extract program input span nil workspace next-workspace)))
          (assert (= bytes (sb-ext:get-bytes-consed))))))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("a+" "a|bc" "(a|aa)*b" "^(ab){2,3}x$" "^a{0,2}b$"
                     "^a{2,}b$" "^a{0}b$" "a??" "ab+?" "ab*?"
                     "(a+|b){1,2}" "()*" "(a|)*" "^()+$"
                     "(?:a|b)+c" "a||b" "(^|$)+b" "^$|a"
                     "(?n)^(ab)*c+$" "(?i)\\d+(ab|c)" "(?w)\\A(.|b)+\\Z"
                     "(?e)(a|b)+c" "\\mab\\M" "\\yab\\y" "\\Yab\\Y" "^[a-z]" "[]abc]+" "[-a]+" "[a-]+"
                     "(?n)^[^x]+$" "(?i)[B-Za-c]+" "(?i)[[:upper:]]+[[:digit:]]?"
                     "[[:cntrl:]_]+" "[🦉-🦋]+" "[\\d\\w]+"
                     "[[:alpha:]]+é" "🦉{2,3}é" "\\u00e9+" ".*|^$"))
    (let ((program (are-compile-nfa pattern nil))
          (reference-pattern (reference-points pattern)))
      (assert program () "NFA compiler declined ~s" pattern)
      (dolist (input (list "" "a" "aa" "ab" "aaab" "abababx" "b" "aaab"
                           "zzxxbc" "bc" "ccc" "zzéé" "🦉🦉é" "🦉é"
                           "zBC" "55Ab" "hello" (format nil "z~%ababccc~%x")
                           (format nil "a~%c") (format nil "~%")))
        (let* ((input-points (reference-points input))
               (status (sb-sys:with-pinned-objects (input-points reference-pattern diagnostic)
                         (reference-match
                          (sb-sys:vector-sap reference-pattern) (length reference-pattern)
                          (sb-sys:vector-sap input-points) (length input-points)
                          (sb-sys:vector-sap diagnostic) (length diagnostic) (sb-sys:int-sap 0)))))
          (assert (= status (if (are-nfa-match-p program input nil) 0 1)) ()
                  "NFA status mismatch for ~s on ~s" pattern input)))))
  (dolist (pattern '("a{999}" "(a{0}){255}{255}" "a**" "[z-a]" "[[:<:]]+" "(.)\\1"
                     "a(?=b)*" "(?<=a)+" "(?x)a * ?" "(?b)\\(a" "(?e)a+?"
                     "(a" "\\x" "^+" "a{2,1}" "a{2,,}"))
    (assert (null (are-compile-nfa pattern nil)) () "Expected fallback for ~s" pattern))
  (let* ((pattern "(?in)^(abc|def)+[") ; Ensure an incomplete class reaches fallback.
         (program (are-compile-nfa pattern nil)))
    (assert (null program)))
  (let* ((program (are-compile-nfa "(?in)^(abc|def)+$" nil))
         (text (format nil "z~%aBcdeF~%"))
         (before (sb-ext:get-bytes-consed)))
    (dotimes (index 10000)
      (assert (are-nfa-match-p program text #'literal-test-poll)))
    (let ((bytes (- (sb-ext:get-bytes-consed) before)))
      (assert (zerop bytes) () "Compiled NFA allocated ~d bytes" bytes)
      (format t "compiled NFA: ~d bytes across 10000 calls~%" bytes))))

(let ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (iterations 10000))
  (dolist (workload
           (list (list "alternating repetition" "abcabcabc" "^(abc|def)+$")
                 (list "late variable-width hit"
                       (concatenate 'string (make-string 2048 :initial-element #\x) "abababc")
                       "(ab)+c")
                 (list "class repetition miss" (make-string 4096 :initial-element #\x)
                       "[[:digit:]]+[a-z]")))
    (destructuring-bind (label text pattern) workload
      (let* ((input (reference-points text))
             (pattern-points (reference-points pattern))
             (program (are-compile-nfa pattern nil))
             (c-start (get-internal-run-time)))
        (sb-sys:with-pinned-objects (input pattern-points diagnostic)
          (dotimes (index iterations)
            (reference-match
             (sb-sys:vector-sap pattern-points) (length pattern-points)
             (sb-sys:vector-sap input) (length input)
             (sb-sys:vector-sap diagnostic) (length diagnostic) (sb-sys:int-sap 0))))
        (let* ((c-time (- (get-internal-run-time) c-start))
               (lisp-start (get-internal-run-time))
               (before (sb-ext:get-bytes-consed)))
          (dotimes (index iterations)
            (are-nfa-match-p program text #'literal-test-poll))
          (let ((bytes (- (sb-ext:get-bytes-consed) before))
                (lisp-time (- (get-internal-run-time) lisp-start)))
            (assert (zerop bytes) () "Compiled NFA allocated ~d bytes" bytes)
            (let ((compile-start (get-internal-run-time)))
              (dotimes (index iterations)
                (are-nfa-match-p (are-compile-nfa pattern nil) text #'literal-test-poll))
              (format t "~a: Lisp one-shot ~,2f us, compiled ~,2f us, C one-shot ~,2f us, ~d compiled Lisp bytes~%"
                      label
                      (/ (* 1000000.0 (- (get-internal-run-time) compile-start))
                         iterations internal-time-units-per-second)
                      (/ (* 1000000.0 lisp-time) iterations internal-time-units-per-second)
                      (/ (* 1000000.0 c-time) iterations internal-time-units-per-second)
                      bytes))))))))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (origins (make-array +are-nfa-states+ :element-type 'fixnum))
      (next-origins (make-array +are-nfa-states+ :element-type 'fixnum)))
  (dolist (pattern '("a+" "a+?" "a|aaa" "(a|aaa)" "(a+?)" "(a+)b" "b(a+)" "a(a+?)b" "(x)(a)" "(a)()" "(a)(b|x)" "^(a+)$" "(?n)^(a+)$" "(?:(a+))" "(?:a+?)a*"
                     "(?:a+?){1,1}a*" "(?:a+?){1}a*" "a{0,0}?a+"
                     "a.*z|b" "a.*?z|b" "a.*?z" "b+|a.*z" "(?:a?)*"
                     "a*?(?:a|b)" "(?n)^[a-z]+$" "\\A(?:a|b)*\\Z"
                     "(?:^|$)+b" "(?:^a|b$)" "\\m(a+)\\M" "\\Ya+\\Y" "a*$" "🦉{1,2}" "a?"))
    (let ((program (are-compile-nfa pattern nil))
          (reference-pattern (reference-points pattern)))
      (assert (and program (are-nfa-extractable-p program)) () "Expected extractable span for ~s" pattern)
      (dolist (text (list "" "abc" "aaa" "b" "baaa" "xab" "zb" "abbbz" "abbb" "bbbbzz"
                          "aaaaaaa" "🦉🦉🦉" (format nil "~%a~%ab~%")))
        (let ((status (reference-exec (reference-points text) reference-pattern expected diagnostic))
              (matched (are-nfa-extract program text actual nil origins next-origins)))
          (assert (= status (if matched 0 1)) () "Match mismatch for ~s on ~s" pattern text)
          (when matched
            (assert (equalp actual expected) () "Span mismatch for ~s on ~s: ~s vs ~s"
                    pattern text actual expected))))))
  (dolist (pattern '("(a)+b" "b+(a+)" "(x)?a" "(x)|a" "(a)b+" "(x)(a*)"))
    (assert (not (are-nfa-extractable-p (are-compile-nfa pattern nil)))))
  (let* ((program (are-compile-nfa "(?:a+?)a*" nil))
         (before (sb-ext:get-bytes-consed)))
    (dotimes (index 10000)
      (assert (are-nfa-extract program "xaaaa" actual #'literal-test-poll origins next-origins))
      (assert (are-nfa-extract program "xaaaa" actual #'literal-test-poll)))
    (assert (= before (sb-ext:get-bytes-consed)) () "Compiled span extraction allocated")
    (format t "compiled span extraction: 0 bytes across 20000 calls~%")))

(let ((span (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (origins (make-array +are-nfa-states+ :element-type 'fixnum))
      (next-origins (make-array +are-nfa-states+ :element-type 'fixnum))
      (iterations 10000))
  (dolist (workload
           (list (list "longest span" "abcabcabc" "(?:abc|def)+")
                 (list "shortest span" "xxa123b451b" "a.*?b")
                 (list "late span"
                       (concatenate 'string (make-string 2048 :initial-element #\x) "abababc")
                       "(ab+c)")))
    (destructuring-bind (label text pattern) workload
      (let* ((program (are-compile-nfa pattern nil))
             (c-time (measure-reference (reference-points text) (reference-points pattern)
                                        span diagnostic iterations))
             (lisp-start (get-internal-run-time)))
        (dotimes (index iterations)
          (are-nfa-extract (are-compile-nfa pattern nil) text span nil origins next-origins))
        (let ((lisp-time (- (get-internal-run-time) lisp-start)))
          (assert (are-nfa-extract program text span nil origins next-origins))
          (format t "~a: one-shot Lisp ~,2f us, one-shot C ~,2f us~%" label
                  (/ (* 1000000.0 lisp-time) iterations internal-time-units-per-second)
                  (/ (* 1000000.0 c-time) iterations internal-time-units-per-second)))))))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (origins (make-array +are-nfa-states+ :element-type 'fixnum))
      (next-origins (make-array +are-nfa-states+ :element-type 'fixnum)))
  (dolist (pattern '("a*(a+)" "a*?(a+)" "(a+)(a+)" "(a+?)(a+)" "(?:b|ab)*(a+)"
                     "a*(a+|b+)b*" "(a|aa)+b" "(a|aa)+?b" "^(a|aa){2,3}b$"
                     "(x)?a" "()?a" "(x)??a" "()??a" "(x)|a" "a|(x)"
                     "(a*?)?b" "^(ab)*b$" "^(ab){0,3}b$" "()*b" "(^)*b"
                     "(x){0}a" "(x){0}(a)" "(x)?(a)" "(a)(a*)"
                     "(?n)^(?:b|(a+))a*$" "\\m(?:b|(a+))a*\\M"))
    (let ((program (are-compile-nfa pattern nil t))
          (reference-pattern (reference-points pattern)))
      (assert (and program (are-nfa-extractable-p program)) () "Expected a capture plan for ~s" pattern)
      (dolist (text (list "" "abc" "aaa" "b" "aaab" "xaa" "abbbz" "xab" "bbb"
                          "aaaaaaa" "abaaaba" "x" "éaaa!" (format nil "~%a~%ab~%")))
        (let ((status (reference-exec (reference-points text) reference-pattern expected diagnostic))
              (matched (are-nfa-extract program text actual nil origins next-origins)))
          (assert (= status (if matched 0 1)) () "Capture status mismatch for ~s on ~s" pattern text)
          (when matched
            (assert (equalp actual expected) () "Capture mismatch for ~s on ~s: ~s vs ~s"
                    pattern text actual expected))))))
  (let* ((program (are-compile-nfa "a*(a+)(a+)" nil t))
         (before (sb-ext:get-bytes-consed)))
    (dotimes (index 10000)
      (assert (are-nfa-extract program "xaaaa" actual #'literal-test-poll origins next-origins))
      (assert (are-nfa-extract program "xaaaa" actual #'literal-test-poll)))
    (assert (= before (sb-ext:get-bytes-consed)) () "Compiled capture dissection allocated")
    (format t "compiled capture dissection: 0 bytes across 20000 calls~%")))

(let ((span (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (iterations 10000))
  (dolist (workload
           (list (list "capture with variable context" "aaaaaaaaaa" "a*(a+?)(a+)")
                 (list "repeated capture" "aaaaab" "(a|aa)+b")
                 (list "late variable capture"
                       (concatenate 'string (make-string 2048 :initial-element #\x) "aaab")
                       "a*(a+)b")))
    (destructuring-bind (label text pattern) workload
      (let* ((c-time (measure-reference (reference-points text) (reference-points pattern)
                                        span diagnostic iterations))
             (lisp-start (get-internal-run-time)))
        (dotimes (index iterations)
          (are-nfa-extract (are-compile-nfa pattern nil t) text span nil))
        (format t "~a: one-shot Lisp ~,2f us, one-shot C ~,2f us~%" label
                (/ (* 1000000.0 (- (get-internal-run-time) lisp-start))
                   iterations internal-time-units-per-second)
                (/ (* 1000000.0 c-time) iterations internal-time-units-per-second))))))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (origins (make-array +are-nfa-states+ :element-type 'fixnum))
      (next-origins (make-array +are-nfa-states+ :element-type 'fixnum))
      (workspace (make-array 16384 :element-type 'bit)))
  (dolist (pattern '("a(?=b)" "a(?!b)" "(?<=a)b" "(?<!a)b"
                     "a(?=b*c)c?" "a(?!b*c)c?" "(?<=a+)b" "(?<!a+)b"
                     "(?<=\\Aab|b+)a" "(?<=a(?=b))b" "(?=(?<=a)b)b"
                     "(?!(?<!a)b)b?" "(?=(a))a" "(?<=(a+))(b)"
                     "(?<=)(?=)" "(?<!)(?!)" "(?n)(?<=^a+)b(?=c*$)"
                     "(?i)(?<=é|a+)[b-z](?!.)" "a*(?<=a)(a+)(?=b)"
                     "a*(?=(a+))a(?<=a)(a+)" "(x)|(a+)(?=b)"))
    (let ((program (are-compile-nfa pattern nil t))
          (reference-pattern (reference-points pattern)))
      (assert (and program (are-nfa-extractable-p program)) () "Expected lookaround for ~s" pattern)
      (dolist (text (list "" "abc" "aaa" "b" "aaab" "xaa" "abbbz" "xab" "bbb"
                          "aaaaaaa" "abaaaba" "x" "éaaa!" "éb" "Ab"
                          (format nil "~%a~%abcc~%")))
        (let* ((input (reference-points text))
               (boolean (sb-sys:with-pinned-objects (input reference-pattern diagnostic)
                          (reference-match
                           (sb-sys:vector-sap reference-pattern) (length reference-pattern)
                           (sb-sys:vector-sap input) (length input)
                           (sb-sys:vector-sap diagnostic) (length diagnostic) (sb-sys:int-sap 0))))
               (status (reference-exec input reference-pattern expected diagnostic))
               (matched (are-nfa-extract program text actual nil origins next-origins workspace)))
          (assert (= boolean (if (are-nfa-match-p program text nil workspace) 0 1)) ()
                  "Boolean lookaround mismatch for ~s on ~s" pattern text)
          (assert (= status (if matched 0 1)) () "Lookaround capture status for ~s on ~s" pattern text)
          (when matched
            (assert (equalp actual expected) () "Lookaround span for ~s on ~s: ~s vs ~s"
                    pattern text actual expected))))))
  (let* ((program (are-compile-nfa "(?<=a+)b(?=c+)" nil t))
         (before (sb-ext:get-bytes-consed)))
    (dotimes (index 10000)
      (assert (are-nfa-match-p program "xaabcc" #'literal-test-poll workspace))
      (assert (are-nfa-extract program "xaabcc" actual #'literal-test-poll
                               origins next-origins workspace)))
    (assert (= before (sb-ext:get-bytes-consed)) () "Compiled lookaround allocated with scratch")
    (let ((before (sb-ext:get-bytes-consed)))
      (dotimes (index 10000)
        (assert (are-nfa-match-p program "xaabcc" #'literal-test-poll))
        (assert (are-nfa-extract program "xaabcc" actual #'literal-test-poll)))
      (assert (= before (sb-ext:get-bytes-consed)) () "Compiled lookaround allocated with stack scratch"))
    (format t "compiled lookaround: 0 bytes across 40000 calls with supplied or stack scratch~%")))

(let ((span (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (iterations 10000))
  (dolist (workload
           (list (list "single-character lookahead" "ab" "a(?=b)")
                 (list "late lookbehind"
                       (concatenate 'string (make-string 2048 :initial-element #\x) "aaab")
                       "(?<=a+)b")
                 (list "variable lookahead miss"
                       (make-string 256 :initial-element #\a)
                       "a(?=a*b)")))
    (destructuring-bind (label text pattern) workload
      (let* ((c-time (measure-reference (reference-points text) (reference-points pattern)
                                        span diagnostic iterations))
             (lisp-start (get-internal-run-time)))
        (dotimes (index iterations)
          (are-nfa-extract (are-compile-nfa pattern nil t) text span nil))
        (format t "~a: one-shot Lisp ~,2f us, one-shot C ~,2f us~%" label
                (/ (* 1000000.0 (- (get-internal-run-time) lisp-start))
                   iterations internal-time-units-per-second)
                (/ (* 1000000.0 c-time) iterations internal-time-units-per-second))))))

(let* ((program (are-compile-nfa "a(?=a*b)" nil))
       (text (make-string 12000 :initial-element #\a))
       (workspace (make-array (are-nfa-lookaround-workspace-size program text) :element-type 'bit))
       (polls 0))
  (assert (null (are-nfa-match-p program text nil workspace)))
  (assert (null (are-nfa-match-p program text nil)))
  (assert (eq :cancelled
              (catch 'cancelled
                (are-nfa-match-p program text
                                 (lambda ()
                                   (when (= (incf polls) 2)
                                     (throw 'cancelled :cancelled)))
                                 workspace)))))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("(.)\\1" "^(.)\\1*$" "(.)\\1\\1" "^(ab)\\1-\\1$" "(a*)\\1\\1"
                     "^(a+)\\1{2}\\1{0,2}b$" "a*?(a+)\\1.?\\1a*" "(?i)([a-z]+) +\\1 +\\1" "b*?(a{1,2})\\1*?(?:a|$)" "((?<=x+)a)\\1" "(a+)\\1(?=b+)"
                     "a*(?=(a+))(a+)\\1" "^(ab+)\\1{2}x$" "^(.+)\\1x$" "^(.+)\\1$" "(a|aa)\\1{1,2}b?"
                     "(a+?)\\1b*" "(a+)\\1+?" "^(?:ab){1}(.)\\1$"
                     "^([ab]+)-\\1{2,3}x?$" "(a*)\\1" "()\\1+"
                     "(a*)\\1{0}" "^(abc) \\1$" "^a(b+)c\\1$"
                     "(?i)([a-z]+)\\1" "(?i)(É|é)\\1"
                     "^x*(.+)\\1$" "(a+)x*\\1" "a*(a+)\\1a*" "a*?(a+)\\1a*"
                     "(?n)^(a*)\\1$" "([🦉x])\\1" "\\m([a-z]+)-\\1\\M"))
    (let ((program (are-compile-backref pattern nil))
          (reference-pattern (reference-points pattern)))
      (assert program () "Expected backref program for ~s" pattern)
      (dolist (text (list "" "abc" "aaa" "aaaa" "b" "aaab" "xaa" "abbbz" "xab" "bbb"
                          "aaaaaaa" "abaaaba" "x" "éaaa!" "éb" "AbAB" "abc abc" "abab-ab" "Aa AA aa"
                          "book" "abxx" "aa-aaaaaax" "abbbcb bb" "Éé" "ÉÉ" "🦉🦉"
                          (format nil "~%a~%aa~%")))
        (let* ((input (reference-points text))
               (status (reference-exec input reference-pattern expected diagnostic)))
          (multiple-value-bind (matched handled) (are-backref-exec program text actual nil)
            (assert handled)
            (assert (= status (if matched 0 1)) ()
                    "Backref status for ~s on ~s" pattern text)
            (assert (eql matched (are-backref-exec program text nil nil)) ()
                    "Backref Boolean status for ~s on ~s" pattern text)
            (when matched
              (assert (equalp actual expected) () "Backref span for ~s on ~s: ~s vs ~s"
                      pattern text actual expected)))))))
  (dolist (pattern '("\\1" "(.)\\10" "(?=(.))\\1" "(.)\\1|a" "(x)?\\1" "(a+)*\\1"
                     "(?<!b)(.*?)a*?\\1(?=a*$)" "(?:a|b)?((?:.|$))\\1{0}(?:a|b)??\\1{2}a*" "(?i)(a)(b)\\3"))
    (assert (null (are-compile-backref pattern nil)) () "Expected fallback for ~s" pattern))
  (dolist (workload '(("(.)\\1" "book") ("^(ab)\\1-\\1$" "abab-ab")
                      ("^(a+)\\1{2}\\1{0,2}b$" "aaaaab")))
    (destructuring-bind (pattern text) workload
      (let* ((program (are-compile-backref pattern nil))
             (before (sb-ext:get-bytes-consed)))
        (dotimes (index 10000)
          (assert (are-backref-exec program text nil #'literal-test-poll))
          (assert (are-backref-exec program text actual #'literal-test-poll)))
        (assert (= before (sb-ext:get-bytes-consed)) ()
                "Compiled backreference allocated for ~s" pattern))))
  (format t "compiled backreferences: 0 bytes across 60000 calls~%"))

(let ((program (are-compile-backref "(.)\\1" nil))
      (text (make-string 5000))
      (polls 0))
  (dotimes (index (length text))
    (setf (char text index) (if (evenp index) #\a #\b)))
  (assert (are-backref-adjacent-state program))
  (assert (eq :cancelled
              (catch 'cancelled
                (are-backref-exec program text nil
                                  (lambda ()
                                    (when (= (incf polls) 2)
                                      (throw 'cancelled :cancelled))))))))

(let* ((program (are-compile-backref "^(a+)\\1+cb$" nil))
       (text (concatenate 'string (make-string 4096 :initial-element #\a) "b"))
       (workspace (make-are-backref-workspace))
       (polls 0))
  (assert (not (nth-value 1 (are-backref-exec program text nil nil nil workspace))))
  (assert (are-backref-exec program "aacb" nil nil nil workspace))
  (assert (eq :cancelled
              (catch 'cancelled
                (are-backref-exec program text nil
                                  (lambda ()
                                    (when (= (incf polls) 2)
                                      (throw 'cancelled :cancelled)))
                                  nil workspace))))
  (assert (are-backref-exec program "aacb" nil nil nil workspace)))

(let ((span (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (iterations 10000))
  (dolist (workload
           (list (list "doubled character" "book" "(.)\\1")
                 (list "folded repeated word" "xx AaBa ABAB!" "(?i)\\m([a-z]+) +\\1\\M")
                 (list "two reference sites" "abab-ab" "^(ab)\\1-\\1$")
                 (list "anchored repeated half"
                       (make-string 512 :initial-element #\a)
                       "^(.+)\\1$")))
    (destructuring-bind (label text pattern) workload
      (let* ((c-time (measure-reference (reference-points text) (reference-points pattern)
                                        span diagnostic iterations))
             (lisp-start (get-internal-run-time)))
        (dotimes (index iterations)
          (are-backref-exec (are-compile-backref pattern nil) text span nil))
        (format t "~a: one-shot Lisp ~,2f us, one-shot C ~,2f us~%" label
                (/ (* 1000000.0 (- (get-internal-run-time) lisp-start))
                   iterations internal-time-units-per-second)
                (/ (* 1000000.0 c-time) iterations internal-time-units-per-second))))))

(let ((span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern (list "(?x) ^ a [ b#] + $ " "(?x) ^ a\\ # trailing comment"
                         (format nil "(?x) a # skip~% b+")
                         (format nil "(?x) a{1 # skip~% 0, 1 1}")
                         "(?x) a { 1 , 2 }? a*" "(?x) (?: a | b )+"
                         "(?x) a\\#b" "(?x) a\\ b" "(?x) a\\x61 b"
                         "(?e)a)+" "(?e)(a))+"
                         "(?ex) a { 2 } " "a(?#inside)*b" "a(?#inside)"
                         "a(?#no closing paren" "(?#only comment"
                         "(?x) { abc }" "a{b}" "(?x) [[:<:]]a[[:>:]]"
                         "[\\D_]+" "[^\\D]+" "(?n)[^\\W]+" "(?i)[^\\WÉ]+"
                         "[[.a.]-[.c.]]+" "(?i)[[=A=]]+" "[[.🦉.]]+"
                         "a\\011b" "\\077+" "(?x) a\\01 1"))
    (let ((program (are-compile-nfa pattern nil t))
          (reference-pattern (reference-points pattern)))
      (assert (and program (are-nfa-extractable-p program)) () "Expected ARE program for ~s" pattern)
      (dolist (text (list "" "a" "aa" "aaaaaaaaaa" "aaaaaaaaaaa" "ab" "abb#" "a b" "a#b" "a)))"
                          "a " "{abc}" "a{b}" "a!" "_a" "éaé" "aab" "??"
                          (format nil "a~cb" #\Tab) (format nil "a~c1" (code-char 1))))
        (let ((status (reference-exec (reference-points text) reference-pattern expected diagnostic))
              (matched (are-nfa-extract program text span nil)))
          (assert (= status (if matched 0 1)) ()
                  "Expanded ARE status mismatch for ~s on ~s" pattern text)
          (when matched
            (assert (equalp span expected) ()
                    "Expanded ARE span mismatch for ~s on ~s" pattern text))))))
  (let* ((pattern "(?x) ^ ( a+ ) [ ]+ \\1 (?#comment) $")
         (program (are-compile-backref pattern nil)))
    (assert program)
    (assert (are-backref-exec program "aaa  aaa" span nil))
    (assert (equalp span #(0 3)))))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("(?b)^\\(a\\{2\\}\\)$" "(?b)\\(a\\)b*" "(?b)\\(^a*$\\)"
                     "(?b)\\(a$\\)" "(?b)\\(a$b\\)" "(?b)a^b" "(?b)aa$b"
                     "(?b)*" "(?b)^*" "(?b)\\(*\\)" "(?b)\\(^*\\)"
                     "(?b)^**$" "(?b)a\\{1,2\\}" "(?b)a\\{1,\\}" "(?b)a\\{0\\}"
                     "(?b)a{1,2}" "(?b)^(a|b)+?$" "(?b)\\|\\+\\?" "(?b)\\d"
                     "(?b)[\\d]+" "(?b)\\<a\\>" "(?b)[[:<:]]a[[:>:]]"
                     "(?bx) ^ a \\{ 2 , 3 \\} $" "(?bn)^a*$"
                     "(?b)^\\(a*\\) \\1$" "(?b)\\(.\\)\\11" "(?bi)\\(a*\\)\\1"
                     "(?b)^\\(a\\)\\1\\{2\\}\\1$"))
    (let ((nfa (are-compile-nfa pattern nil t))
          (backref (are-compile-backref pattern nil))
          (reference-pattern (reference-points pattern)))
      (assert (or (and nfa (are-nfa-extractable-p nfa)) backref) () "Expected BRE program for ~s" pattern)
      (dolist (text (list "" "a" "aa" "aaa" "aaaa" "a " "aa aa" "AaaA" "bb1" "a^b" "aa$b" "ab"
                          "a$b" "*" "***" "a{1,2}" "(a|b)+?" "|+?" "\\dd" "éaé"
                          (format nil "~%a~%aa~%")))
        (let ((status (reference-exec (reference-points text) reference-pattern expected diagnostic))
              (matched (if nfa (are-nfa-extract nfa text actual nil)
                           (are-backref-exec backref text actual nil))))
          (assert (= status (if matched 0 1)) ()
                  "BRE status mismatch for ~s on ~s" pattern text)
          (when matched
            (assert (equalp actual expected) () "BRE span mismatch for ~s on ~s" pattern text))))))
  (dolist (pattern '("(?b)\\(" "(?b)\\)" "(?b)a\\{2}" "(?b)a**" "(?b)\\2"))
    (assert (not (or (are-compile-nfa pattern nil t) (are-compile-backref pattern nil))))))

(let* ((pattern "(?b)^\\(a\\{2\\}\\)\\1$")
       (program (are-compile-backref pattern nil))
       (text "aaaa")
       (span (make-span))
       (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
       (iterations 10000)
       (c-time (measure-reference (reference-points text) (reference-points pattern)
                                  span diagnostic iterations))
       (before (sb-ext:get-bytes-consed)))
  (dotimes (index iterations)
    (assert (are-backref-exec program text span #'literal-test-poll)))
  (assert (= before (sb-ext:get-bytes-consed)) () "Compiled BRE allocated")
  (let ((start (get-internal-run-time)))
    (dotimes (index iterations)
      (are-backref-exec (are-compile-backref pattern nil) text span nil))
    (format t "BRE backreference: one-shot Lisp ~,2f us, one-shot C ~,2f us, 0 compiled Lisp bytes~%"
            (/ (* 1000000.0 (- (get-internal-run-time) start)) iterations
               internal-time-units-per-second)
            (/ (* 1000000.0 c-time) iterations internal-time-units-per-second))))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (workload
           (list (list "\\101+" "zzAAA")
                 (list "(?i)\\101+" "zzAaA")
                 (list "\\400$" " 0")
                 (list "\\777$" "?7")
                 (list "\\18" (format nil "~c8" (code-char 1)))
                 (list "\\08" (format nil "~c8" (code-char 0)))
                 (list "[\\101-\\103]+" "zABC")
                 (list "(.)\\10" (format nil "z~c" #\Backspace))
                 (list "^(?:\\007)+$" (string (code-char 7)))
                 (list "(?b)\\077" "077")
                 (list "^(?=(a)\\10)a." (format nil "a~c" #\Backspace))))
    (destructuring-bind (pattern text) workload
      (let* ((program (are-compile-nfa pattern nil t))
             (status (reference-exec (reference-points text) (reference-points pattern)
                                     expected diagnostic)))
        (assert (and program (are-nfa-extractable-p program)) () "Expected numeric escape for ~s" pattern)
        (assert (and (= status 0)
                     (are-nfa-extract program text actual nil)
                     (equalp actual expected)) () "Numeric span mismatch for ~s" pattern))))
  (dolist (pattern '("\\80"
                     "()()()()()()()()()()[\\10]" "(?=(a)\\1)a"))
    (assert (not (or (are-compile-nfa pattern nil t) (are-compile-backref pattern nil)))
            () "Expected fallback for ~s" pattern)))

(let ((span (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (entry +are-collating-names+)
    (dolist (delimiter '(#\. #\=))
      (let* ((pattern (format nil "^[[~c~a~c]]$" delimiter (car entry) delimiter))
             (program (are-compile-nfa pattern nil))
             (reference-pattern (reference-points pattern)))
        (assert program () "Expected a collating program for ~s" pattern)
        (dolist (code (list (cdr entry) (mod (1+ (cdr entry)) 128)))
          (let* ((input (string (code-char code)))
                 (status (reference-exec (reference-points input) reference-pattern span diagnostic)))
            (assert (= status (if (are-nfa-match-p program input nil) 0 1)) ()
                    "Collating name mismatch for ~s on code ~d" pattern code))))))
  (assert (null (are-compile-nfa "[[.not-a-collating-name.]]" nil))))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("^(a+)(b)\\2\\1$" "(a+?)_(b)-\\2\\1" "(a)(b)(c)\\3\\2\\1"
                     "^(a)(b)\\2*\\1+$" "(?i)([a-z]+)(.)(b)\\3\\2\\1"
                     "^(a+)(b)\\2$" "(a*)(b)\\2\\1" "(a)(b)\\2\\1"
                     "(a+)(b)\\2.?\\1" "a*(a?)(b)\\2\\1a*"
                     "(a)(b{0})\\2\\1" "(?b)^\\(a*\\)\\(b\\)\\2\\1$"
                     "()()()()()()()()()(a)\\10"))
    (let ((program (are-compile-backref pattern nil))
          (reference-pattern (reference-points pattern)))
      (assert program () "Expected a multi-capture program for ~s" pattern)
      (dolist (text '("" "a" "aa" "aaaa" "aaabbaaa" "aaaaabb" "abc" "abccba" "abbaa" "baa"
                      "abb" "abba" "a_b-ba" "baaabbacx" "éabbé" "aXXaaBBx"))
        (let ((status (reference-exec (reference-points text) reference-pattern expected diagnostic)))
          (multiple-value-bind (found handled) (are-backref-exec program text actual nil)
            (assert handled)
            (assert (= status (if found 0 1)) ()
                    "Multi-capture status mismatch for ~s on ~s" pattern text)
            (when found
              (assert (equalp actual expected) ()
                      "Multi-capture span mismatch for ~s on ~s" pattern text)))))))
  (assert (null (are-compile-backref "(a)(b?)\\2\\1" nil)))
  (let* ((program (are-compile-backref "^(a+)(b)\\2\\1$" nil))
         (before (sb-ext:get-bytes-consed)))
    (dotimes (index 10000)
      (assert (are-backref-exec program "aaabbaaa" nil #'literal-test-poll))
      (assert (are-backref-exec program "aaabbaaa" actual #'literal-test-poll)))
    (assert (= before (sb-ext:get-bytes-consed)) () "Multi-capture backreference allocated")))

(let* ((pattern "^(a+)(b)\\2\\1$")
       (text "aaabbaaa")
       (span (make-span))
       (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
       (iterations 10000)
       (c-time (measure-reference (reference-points text) (reference-points pattern)
                                  span diagnostic iterations))
       (start (get-internal-run-time)))
  (dotimes (index iterations)
    (assert (are-backref-exec (are-compile-backref pattern nil) text span nil)))
  (format t "Different captures: one-shot Lisp ~,2f us, one-shot C ~,2f us~%"
          (/ (* 1000000.0 (- (get-internal-run-time) start)) iterations
             internal-time-units-per-second)
          (/ (* 1000000.0 c-time) iterations internal-time-units-per-second)))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("^(a+)(b+)\\2\\1$" "(a+?)(b*)\\2\\1" "(a+) *(b+)\\2\\1"
                     "^(a+)(b+)\\2{1,2}\\1$" "(a+)\\1-(b+)\\2"
                     "(a+)(a+)(a+)\\3\\2\\1" "(a+?)(a+)(a+)\\1\\2\\3"
                     "(?i)([a-z]+) ([a-z]+)-\\2 \\1" "(a*)(b*)\\2\\1"
                     "(a+)(b*)(?:b|c)*\\2\\1" "(?b)^\\(a*\\)\\(b*\\)\\2\\1$"
                     "^((?=a)a+)(b+)\\2\\1$"))
    (let ((program (are-compile-capture-sequence pattern nil))
          (reference-pattern (reference-points pattern)))
      (assert program () "Expected capture sequence for ~s" pattern)
      (dolist (text '("" "a" "aa" "aaa" "aaaa" "aaaaaa" "aaabbaaa" "aaaaabb" "abc"
                      "abccba" "abbaa" "baa" "abb" "abba" "aabbbbaab"
                      "aabb-aa" "aaa-bbbb" "ABC DEF-def abc" "aaabbbbaaa"))
        (let ((status (reference-exec (reference-points text) reference-pattern expected diagnostic)))
          (multiple-value-bind (found handled) (are-capture-sequence-exec program text actual nil)
            (assert handled)
            (assert (= status (if found 0 1)) ()
                    "Capture sequence status mismatch for ~s on ~s" pattern text)
            (assert (eql found (are-capture-sequence-exec program text nil nil)))
            (when found
              (assert (equalp actual expected) ()
                      "Capture sequence span mismatch for ~s on ~s" pattern text)))))))
  (let* ((program (are-compile-capture-sequence "^(a+)(b+)\\2\\1$" nil))
         (before (sb-ext:get-bytes-consed)))
    (dotimes (index 10000)
      (assert (are-capture-sequence-exec program "aaabbbbaaa" nil #'literal-test-poll))
      (assert (are-capture-sequence-exec program "aaabbbbaaa" actual #'literal-test-poll)))
    (assert (= before (sb-ext:get-bytes-consed)) () "Capture sequence allocated")))

(let* ((pattern "^(a+)(b+)\\2\\1$")
       (text "aaabbbbaaa")
       (span (make-span))
       (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
       (iterations 10000)
       (c-time (measure-reference (reference-points text) (reference-points pattern)
                                  span diagnostic iterations))
       (start (get-internal-run-time)))
  (dotimes (index iterations)
    (assert (are-capture-sequence-exec (are-compile-capture-sequence pattern nil) text span nil)))
  (format t "Variable capture sequence: one-shot Lisp ~,2f us, one-shot C ~,2f us~%"
          (/ (* 1000000.0 (- (get-internal-run-time) start)) iterations
             internal-time-units-per-second)
          (/ (* 1000000.0 c-time) iterations internal-time-units-per-second)))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("(a)?\\1" "(a)?\\1*" "(a)?\\1{0}" "(a){0}\\1" "(a){0}\\1{0}"
                     "(a*)?\\1" "(a*?)?\\1" "(a*)??\\1" "(a*?)??\\1"
                     "(a)?(b+)\\2" "(a*)?(b+)\\2" "(a*?)?(b+)\\2"
                     "(a)?(b+)\\2\\1*" "(a)?(b+)\\2\\1{0}"
                     "(a+)(b+)?\\1\\2" "(a+)(b+){0}\\1\\2{0,0}"
                     "(a|aa)+\\1" "(a|aa)+?\\1" "(a+){2,3}\\1" "(a+){2,3}?\\1"
                     "(a+?){2,3}\\1" "(a*)+\\1" "(a*?)+\\1" "(a|aa){2}\\1"
                     "^(ab)*\\1$" "(a){0,3}\\1" "(aa){0,2}?\\1"
                     "(a)+\\1(b+)?\\2" "(ab){2}(a+)+\\2\\1"
                     "(a|aa)*\\1" "(a|aa)*?\\1" "(a*)*\\1" "(a*?)*\\1"
                     "(a|aa){0,3}\\1" "(a+?){0,3}\\1" "(a|aa){0,3}?\\1"
                     "()*\\1" "()*\\1{0}"
                     "(?b)\\(a\\)\\{0,1\\}\\(b*\\)\\2"))
    (let ((program (are-compile-capture-sequence pattern nil))
          (reference-pattern (reference-points pattern)))
      (assert program () "Expected optional capture for ~s" pattern)
      (dolist (text '("" "a" "aa" "aaa" "b" "bb" "bbb" "ab" "abb" "aaaa" "aabb" "aaabbaaa" "ababab" "aaaaaaaa"))
        (let* ((input (reference-points text))
               (boolean (sb-sys:with-pinned-objects (input reference-pattern diagnostic)
                          (reference-match
                           (sb-sys:vector-sap reference-pattern) (length reference-pattern)
                           (sb-sys:vector-sap input) (length input)
                           (sb-sys:vector-sap diagnostic) (length diagnostic) (sb-sys:int-sap 0))))
               (status (reference-exec input reference-pattern expected diagnostic)))
          (multiple-value-bind (found handled) (are-capture-sequence-exec program text actual nil)
            (assert handled)
            (assert (= status (if found 0 1)) ()
                    "Optional capture status mismatch for ~s on ~s" pattern text)
            (assert (= boolean (if (are-capture-sequence-exec program text nil nil) 0 1)) ()
                    "Optional capture Boolean mismatch for ~s on ~s" pattern text)
            (when found
              (assert (equalp actual expected) ()
                      "Optional capture span mismatch for ~s on ~s" pattern text))))))))

(let ((span (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (iterations 10000))
  (dolist (workload '(("Optional capture" "abb" "(a)?(b+)\\2")
                      ("Repeated capture" "aaaa" "(a|aa)*\\1")))
    (destructuring-bind (label text pattern) workload
      (let* ((program (are-compile-capture-sequence pattern nil))
             (c-time (measure-reference (reference-points text) (reference-points pattern)
                                        span diagnostic iterations))
             (before (sb-ext:get-bytes-consed)))
        (dotimes (index iterations)
          (assert (are-capture-sequence-exec program text span #'literal-test-poll)))
        (assert (= before (sb-ext:get-bytes-consed)) () "~a allocated" label)
        (let ((start (get-internal-run-time)))
          (dotimes (index iterations)
            (are-capture-sequence-exec (are-compile-capture-sequence pattern nil) text span nil))
          (format t "~a: one-shot Lisp ~,2f us, one-shot C ~,2f us, 0 compiled Lisp bytes~%"
                  label
                  (/ (* 1000000.0 (- (get-internal-run-time) start)) iterations
                     internal-time-units-per-second)
                  (/ (* 1000000.0 c-time) iterations internal-time-units-per-second)))))))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("(a|aa)*b" "(a|aa)*?b" "(a|aa){0,3}b" "(?e)(a|aa)*b"
                     "(a+?){0,3}b" "(a*?)*b" "(a*)*b" "(a)*b"
                     "(a+){2,3}b" "(a)*?(b+)" "(?b)\\(a*\\)*b"))
    (let ((program (are-compile-reference-pattern pattern nil t))
          (reference-pattern (reference-points pattern)))
      (assert (typep program 'are-capture-sequence))
      (dolist (text '("" "a" "aa" "b" "ab" "bb" "aaaab" "baaaab"))
        (let ((status (reference-exec (reference-points text) reference-pattern expected diagnostic)))
          (multiple-value-bind (found handled) (are-capture-sequence-exec program text actual nil)
            (assert handled)
            (assert (= status (if found 0 1)) ()
                    "Repeated capture status mismatch for ~s on ~s" pattern text)
            (when found
              (assert (equalp actual expected) ()
                      "Repeated capture span mismatch for ~s on ~s" pattern text))))))))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("((a+))\\2" "^((a+)b)\\2$" "^((a)(b))\\3\\2$"
                     "^((a))?(b+)\\3$" "^((a|aa))+\\2$" "^(b((a*)))\\3$"
                     "^(b(a+)b)\\2$" "^((a)){0}(b+)\\3$"
                     "^((a|aa))*b\\2$" "^((a)){0,2}b\\2*$"
                     "^((a+)(a+))\\2$" "((a+?)(a+))\\3\\2" "^((a+)(b+))\\3\\2$"
                     "^(a+(a+))\\2$" "^(b(a+)b+)\\2$" "^((a)(a+)(b))\\4\\3\\2$"
                     "^(((a+)(b+)))?a+\\3*$" "^((a+)(b+)){1,2}\\3$"
                     "^((a+)|(b+))\\2*$" "^((a+)|(b+))\\3$" "^((a+)|(a+))\\3$"
                     "^((a+)b|a(b+))\\3*$" "^((a+)|(b+))+\\2$"
                     "^((a*)|(b*))?(a+)\\4$" "^(b((a)|(b))a)\\4$"
                     "^(((a+)|(b+))a+)\\3$"
                     "^(?:(a+)|(b+))\\2$" "^(?:(a+)|(a+))\\2$"
                     "^(c?)(?:(a+)|(b+))\\3$"
                     "(a+)\\1|(b+)\\2" "b+|(a+)\\1" "(a+)\\1|a+" "a+|(a+)\\1"
                     "(a+?)\\1|a" "(a+?)\\1|aaa" "bb|(a+?)\\1"
                     "(a+)\\1|aa|(a+)(b+)\\3\\2" "^((a+))\\2$|b+"
                     "(a*)\\1|(b*)\\2" "(?i)([a]+)\\1|([b]+)\\2"
                     "(?=a)(a+)\\1|(?=b)(b+)\\2" "|(a*)\\1" "(a*)\\1|"
                     "(a)|b\\1" "(a)|b\\1?" "(a)|b\\1{0}" "(a)|b\\1*"
                     "(a)|b(b)\\1|(b+)\\3" "(a)\\1|(b+)\\1?|a+"))
    (let ((program (are-compile-reference-pattern pattern nil))
          (reference-pattern (reference-points pattern)))
      (assert (typep program 'are-capture-sequence))
      (loop for length from 0 to 8 do
        (dotimes (bits (ash 1 length))
          (let* ((input (make-string length))
                 (reference-text
                   (progn
                     (dotimes (index length)
                       (setf (char input index) (if (logbitp index bits) #\b #\a)))
                     (reference-points input))))
            (let ((boolean
                    (sb-sys:with-pinned-objects (reference-text reference-pattern diagnostic)
                      (reference-match
                       (sb-sys:vector-sap reference-pattern) (length reference-pattern)
                       (sb-sys:vector-sap reference-text) (length reference-text)
                       (sb-sys:vector-sap diagnostic) (length diagnostic) (sb-sys:int-sap 0)))))
              (assert (eql (= 0 boolean) (are-capture-sequence-exec program input nil nil))
                      () "Nested capture match mismatch for ~s on ~s" pattern input))
            (let ((status (reference-exec reference-text reference-pattern expected diagnostic)))
              (multiple-value-bind (found handled)
                  (are-capture-sequence-exec program input actual nil)
                (assert handled)
                (assert (= status (if found 0 1)) ()
                        "Nested capture status mismatch for ~s on ~s" pattern input)
                (when found
                  (assert (equalp actual expected) ()
                          "Nested capture span mismatch for ~s on ~s" pattern input))))))))))

(dolist (case '(("Nested capture" "^((a+)b)\\2$" "aabaa")
                ("Variable-width nested capture" "^((a+)(b+))\\3\\2$" "aaabbbbaaa")
                ("Nested alternation" "^((a+)|(b+))\\3$" "bbbb")
                ("Top-level alternation" "(a+)\\1|(b+)\\2" "aaaa")))
  (destructuring-bind (label pattern input) case
    (let* ((program (are-compile-reference-pattern pattern nil))
           (span (make-span))
           (before (sb-ext:get-bytes-consed)))
      (dotimes (index 10000)
        (assert (are-capture-sequence-exec program input nil #'literal-test-poll))
        (assert (are-capture-sequence-exec program input span #'literal-test-poll)))
      (assert (= before (sb-ext:get-bytes-consed)) () "~a execution allocated" label)
      (let* ((diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
             (iterations 10000)
             (c-time (measure-reference (reference-points input) (reference-points pattern)
                                        span diagnostic iterations))
             (start (get-internal-run-time)))
        (dotimes (index iterations)
          (assert (are-capture-sequence-exec (are-compile-reference-pattern pattern nil)
                                             input span nil)))
        (format t "~a: one-shot Lisp ~,2f us, one-shot C ~,2f us, 0 compiled Lisp bytes~%"
                label
                (/ (* 1000000.0 (- (get-internal-run-time) start)) iterations
                   internal-time-units-per-second)
                (/ (* 1000000.0 c-time) iterations internal-time-units-per-second))))))

;; A rejected approximate batch can keep an empty match at end of text
;; out of the detailed search.
(let ((expected (make-span))
      (actual (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("(a)?(?:$|\\1?)" "(a)?(?:\\1?|$)" "(?<!b)(.*?)a*?\\1(?=a*$)" "($()|^)\\2" "($(.*?)|^){2}\\2"
                     "$(a*)$|a(a*){0}\\2*?" "$(a*)$|a*?(a)*^\\2(?<!b)|$"))
    (let ((pattern-points (reference-points pattern))
          (program (are-compile-reference-pattern pattern nil t)))
      (assert (and (are-capture-sequence-p program) (are-capture-sequence-search program)))
      (dolist (text '("" "a" "aa" "b" "ba" "ab" "bb" "aba" "bba" "aaaa" "aaba"))
        (let ((text-points (reference-points text)))
          (dolist (span (list actual nil))
            (let ((status
                    (if span
                        (reference-exec text-points pattern-points expected diagnostic)
                        (sb-sys:with-pinned-objects (text-points pattern-points diagnostic)
                          (reference-match
                           (sb-sys:vector-sap pattern-points) (length pattern-points)
                           (sb-sys:vector-sap text-points) (length text-points)
                           (sb-sys:vector-sap diagnostic) (length diagnostic) (sb-sys:int-sap 0))))))
              (multiple-value-bind (found handled) (are-capture-sequence-exec program text span nil)
                (assert (and handled (= status (if found 0 1))) () "~s / ~s" pattern text)
                (when (and found span) (assert (equalp expected span)))))))))))

(let* ((program (are-compile-backref "^(a+)\\1+b$" nil))
       (text (make-string 128 :initial-element #\a)))
  (assert (eq :cancelled
              (catch 'cancelled
                (are-backref-exec program text nil
                                  (lambda () (throw 'cancelled :cancelled)))))))

(let ((span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("^(\\w+)( \\1)+$" "^(.+)( \\1)+$" "^(a+)(?:b\\1){2}$"
                     "^(a+)(b\\1){0,3}c$" "^(a*)(b\\1){2}$" "(a+)(b\\1)+?\\1"
                     "^(a+)(b)(c\\2){2}\\1$"
                     "^(a+)(b+\\1)+$" "^(a*)(b+\\1){1,2}$" "(a+)(?:a+\\1)+?"
                     "^(.+)( +\\1)+$" "^(a+)(?:b+\\1){2}$"
                     "^(a+)(b*\\1)+$" "^(a+)(?:b?\\1){2}$"
                     "^(a+)(b)(?:c*\\2)+$" "^(.+)( *\\1)+$"
                     "^(a*)(b*\\1)+$" "^(a*)(b*\\1)*$" "(a*)(?:b*\\1)?c"
                     "^(a+)(\\y-\\y\\1)+$" "^(a+)((?=-)-+\\1)+$"
                     "^(a+)((?<=a)\\1){2}$" "(?n)^(a+)(\\n^\\1)+$"
                     "^(a+)(\\[\\1\\])+$" "^(a+)(b*\\1c){2}$"
                     "^(a*)(b*\\1c){2}$" "(a+)(?:\\1[bc]){0,3}?"
                     "^(a+)(\\1(?<=a)){2}$"
                     "^(a+)(\\1b+){2}$" "^(a+)(b*\\1b+)+$"
                     "^(a*)(b*\\1b*)+$" "(a+)(?:b+\\1c+){0,3}?"
                     "^(a+)(b*\\1(?=c)c+){2}$"
                     "^(a+)(b\\1c\\1)+$" "^(a+)(b)(?:c\\2d+\\1){1,2}$"
                     "^(a+)(?:b*\\1b*\\1c+){2}$" "(a+)(?:\\1\\1){0,3}?"
                     "^(a+)(b\\1(?<=a)c\\1)+$"
                     "^(a*)(b\\1c\\1)+$" "^(a*)(b)(?:\\1\\2){2}$"
                     "^(a+)(b{0})(?:c*\\2\\1){2}$"
                     "^(a*)(?:\\1b*\\1)+$" "^(a*)(?:b*\\1b*\\1b*)?$"
                     "^()(\\1){2}$" "^()(\\1\\1){2}$"
                     "^(a*)(b*\\1){2}$" "^(a*)(?:b*?\\1){3}$"
                     "^(a*)(?:b*\\1b*\\1){2,3}?$"
                     "^(a+)(b\\1{2}c)+$" "^(a+)(b)(?:c\\2{2}d\\1{2}){2}$"
                     "^(a*)(b\\1{2}c)+$" "^(a*)(?:b*\\1{2}?){2}$"
                     "^(a+)(b\\1{1,3}c)+$" "^(a+)(b\\1*c){2}$"
                     "^(a+)(b)(?:c\\2+?d\\1?){2}$" "^(a*)(b\\1{0,2}c)+$"
                     "^(a*)(?:\\1*b*\\1?){2}$" "^(a+)(b\\1{0}c\\1?)+$"
                     "^(a+)(?:b\\1|c\\1)$" "^(a+)(b\\1|c\\1)+$"
                     "^(a+)(?:b\\1|c\\1){2}$" "(a*)(?:b\\1|c\\1)+"
                     "^(a+)(b)(?:c\\2|d\\2){2}\\1$"
                     "^(a+)(?:b(?=a)\\1|c\\1)$"
                     "^(a+)(?:b*\\1|c+\\1){2}$" "(a+)(b*?\\1|cc\\1)"
                     "^(.+)(b\\1|cc\\1)+$"
                     "^(a+)(b\\1{1,2}|c\\1{1,2}){2}$" "(a+)(?:b\\1*?|c\\1*?)"
                     "^(a+)(\\1b|\\1c)+$" "^(a+)(?:\\1b*|\\1cc){2}$"
                     "^(a+)(\\1{1,2}b|\\1{1,2}c){2}$"
                     "^(a+)(\\1b\\1|\\1c\\1)+$"
                     "^(a+)(b)(?:\\2c\\1|\\2d\\1){2}$"))
    (let ((program (are-compile-reference-pattern pattern nil))
          (reference-pattern (reference-points pattern)))
      (assert (typep program 'are-backref) () "Repeated reference unit did not compile: ~s" pattern)
      (dolist (text '("" "a" "aa" "aaaa" "bb" "ab" "abb" "ababa" "aabaaba" "abac"
                      "abcb cbaa" "abcbcba" "abc abc abc" "abc abd abc" "abc abc abd" "abba" "aabbaa" "abbaa" "abc  abc   abc" "abcabc  abc" "abc  abd" "a-a-a" "a--a-a"
                      #.(format nil "a~%a~%a") "aa[aa][aa]" "a[a][b]" "abacbac" "aacabac" "bbcc" "cc" "aababb" "abacbbacc" "aacacc" "abacabaca" "abra" "abcbdacbdda" "aacaaac" "aaaaaaa" "bcbcbc" "abaacbaac" "abcbbdaacbbdaa" "abaacbaab" "abacbaaac" "abcbc" "abcbdbcbda" "abaca" "aca" "aba" "abcbdbbaa" "aabaacaa" "abaccaa" "abacca" "acccabcba" "aabac" "aaabac" "aabaaca" "abbcabda" "bcbc" "bbb" "ababa" "aaa"))
        (let ((status (reference-exec (reference-points text) reference-pattern expected diagnostic)))
          (multiple-value-bind (found handled) (are-backref-exec program text span nil)
            (assert handled)
            (assert (= status (if found 0 1)) () "~s / ~s" pattern text)
            (when found (assert (equalp expected span)))))))))


(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("^(a)(?:\\1{0}b)+$" "^(a)(b\\1{0}){2}$"
                     "^(a)(?:(?=b)\\1{0}b)+$" "(a)(?:\\1{0}b)+|c"
                     "^(a+)(?:\\1{0}a)+b$"))
    (let ((program (are-compile-reference-pattern pattern nil t))
          (pattern-points (reference-points pattern)))
      (assert (typep program 'are-nfa))
      (dolist (input '("" "a" "aa" "ab" "abb" "abc" "c" "aab" "aaabbb"))
        (let ((status (reference-exec (reference-points input) pattern-points expected diagnostic))
              (matched (are-nfa-extract program input actual nil)))
          (assert (= status (if matched 0 1)) () "~s / ~s" pattern input)
          (when matched (assert (equalp actual expected))))))))

(dolist (pattern '("^(a)(?:\\2{0}b)+$" "^((?:\\1{0})+)a$"))
  (assert (null (are-compile-reference-pattern pattern nil))))

(dolist (workload '(("^(a)( +\\1)+$" (129 " a"))
                    ("^(a)( +\\1)+(b+\\1)+$" (65 " a") (64 "ba"))
                    ("^(a)(b\\1c+\\1)+$" (65 "baca"))))
  (destructuring-bind (pattern &rest runs) workload
    (let ((text (with-output-to-string (stream)
                  (write-char #\a stream)
                  (dolist (run runs)
                    (destructuring-bind (count token) run
                      (dotimes (index count) (write-string token stream))))))
          (program (are-compile-reference-pattern pattern nil))
          (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
      (assert (typep program 'are-backref))
      (assert (not (nth-value 1 (are-backref-exec program text nil nil))))
      (assert (zerop (reference-exec (reference-points text) (reference-points pattern)
                                     (make-span) diagnostic))))))

(let* ((pattern "^(a+)(b\\1c\\1){130}$")
       (text (with-output-to-string (stream)
               (write-char #\a stream)
               (dotimes (index 130) (write-string "baca" stream))))
       (program (are-compile-reference-pattern pattern nil))
       (actual (make-span))
       (expected (make-span))
       (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (assert (typep program 'are-backref))
  (assert (= 260 (are-backref-anchored-tail-width program)))
  (assert (= 261 (are-backref-copies program)))
  (assert (are-backref-exec program text actual nil))
  (assert (zerop (reference-exec (reference-points text) (reference-points pattern)
                                 expected diagnostic)))
  (assert (equalp actual expected)))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (workload '(("needle" "neneedle") ("(?:ab|ac)" "aac")
                      ("🦉a+" "🦉x🦉aaa") ("a(?=b)" "xab") ("needle" "nee")
                      ("(?i)needle" "NEEDLEneedle") ("(?i)Éa" "éaÉA")
                      ("(?i)(?:Ab|Ac)" "xAaC") ("(?i)needle" "Nee")
                      ("(?:ab|cd)" "acdababcd") ("(?:ab|cd)" "cabcd")
                      ("(?:🐈a|🦉b)" "🦉a🐈a🦉b") ("(?:ab|cd|ef)" "zefabcd")
                      ("[ab]z" "zbaz") ("[a-b]z" "zbaz") ("[aba]z" "bzaz")
                      ("(?:[ab]c|ad)" "badabc") ("[^a]z" "azbz")
                      ("[a-c]z" "azbz") ("(?i)[ab]z" "azBZ")
                      ("(?i)[AaBb]z" "BZazbz") ("(?i)[A-B]z" "bZAz")
                      ("(?i)(?:Ab|Cd)" "CDab") ("(?i)(?:Ab|Cd)" "aBCd")
                      ("(?i)[Éa]z" "ézÉzAz") ("(?i)[ABC]z" "CZAz")))
    (destructuring-bind (pattern tail) workload
      (let ((program (are-compile-nfa pattern nil t))
            (pattern-points (reference-points pattern)))
        (dolist (prefix-length '(63 64 4094 4095 4096 8192))
          (let* ((input (concatenate 'string (make-string prefix-length :initial-element #\x) tail))
                 (status (reference-exec (reference-points input) pattern-points expected diagnostic)))
            (assert (= status (if (are-nfa-match-p program input nil) 0 1)))
            (assert (= status (if (are-nfa-extract program input actual nil) 0 1)))
            (when (zerop status) (assert (equalp actual expected)))))))))
(let ((program (are-compile-nfa "needle" nil t))
      (text (make-string 12000 :initial-element #\x))
      (span (make-span)))
  (dolist (extract '(nil t))
    (let ((polls 0))
      (flet ((poll ()
               (when (= (incf polls) 2) (throw 'cancelled :cancelled))))
        (assert (eq :cancelled
                    (catch 'cancelled
                      (if extract
                          (are-nfa-extract program text span #'poll)
                          (are-nfa-match-p program text #'poll)))))))))

(let ((span (make-span))
      (expected (make-span))
      (workspace (make-array 300 :element-type '(unsigned-byte 32)))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (workload (list (list "^a{255}$" (make-string 255 :initial-element #\a))
                          (list "^a{130}b{130}$"
                                (concatenate 'string (make-string 130 :initial-element #\a)
                                             (make-string 130 :initial-element #\b)))
                          (list "(?i)^a{64,64}?b$"
                                (concatenate 'string (make-string 64 :initial-element #\A) "b"))
                          (list "(?n)^🦉{3}$" (format nil "x~%🦉🦉🦉~%"))
                          (list "(?e)^a{2,2}$" "aa")
                          (list "^a{0}$" "")
                          (list "^(?:ab){100}$"
                                (with-output-to-string (stream)
                                  (dotimes (index 100) (write-string "ab" stream))))
                          (list "^(?:a(?:bc){2}){2,2}?$" "abcbcabcbc")
                          (list "^(?:(?:){2}){3}$" "")
                          (list "^(?:ab){0}c$" "c")
                          (list "(?i)^(?:a🦉){2}$" "A🦉a🦉")
                          (list "^(ab){100}$"
                                (with-output-to-string (stream)
                                  (dotimes (index 100) (write-string "ab" stream))))
                          (list "^(?:a(b)c){2}$" "abcabc")
                          (list "^(?:a(b){0}c){2}(d)$" "acacd")
                          (list "^(a(b)c){2}$" "abcabc")
                          (list "(?e)^(ab){2,2}$" "abab")
                          (list "^(()){2}$" "")
                          (list "(?b)^\\(ab\\)\\{100\\}$"
                                (with-output-to-string (stream)
                                  (dotimes (index 100) (write-string "ab" stream))))
                          (list "(?b)^\\(.\\)\\{2,2\\}$" "ab")
                          (list "(?b)^\\(ab\\)\\{0\\}c$" "c")
                          (list "(?b)^(ab){2}+?$" "(ab){2}+?")
                          (list "(?bi)^\\(a\\n\\)\\{2\\}$" "ANAN")
                          (list (format nil "(?x) # comment~% ^ ( ab ) { 1 0 , 1 0 } $ # end")
                                (with-output-to-string (stream)
                                  (dotimes (index 10) (write-string "ab" stream))))
                          (list "(?x) ^ ( a\\#\\ b ) {2} \\Z # comment" "a# ba# b")
                          (list "(?ex) ^ ( a b ) { 2 } $" "abab")
                          (list "(?bx) ^ \\( a b \\) \\{ 2 \\} $" "abab")
                          (list "(?#leading)^ (?#comment)" " ")
                          (list "^(a(?#inside)b)(?#before bound){2}$(?#after)" "abab")
                          (list "\\A(?#inside)(ab){2}\\Z(?#trailing" "abab")
                          (list (format nil "(?x) ^ (?#inline) a # line~% ( b ) {2} $") "abb")
                          (list "^([a-z]){100}$" (make-string 100 :initial-element #\b))
                          (list "(?i)^([A-Z]){2}$" "aB")
                          (list "(?i)^[aZ]{2}$" "Az")
                          (list "(?n)^[^az]{2}$" (format nil "b~%"))
                          (list "^([^a-z]){2}$" (format nil "b~%"))
                          (list "(?x)^([# ]){2}$" "# ")
                          (list "(?b)^\\([x-z]\\)\\{2\\}$" "yz")
                          (list "^([[:digit:]]){100}$" (make-string 100 :initial-element #\7))
                          (list "(?i)^([[:upper:]]){2}$" "aB")
                          (list "(?n)^[^[:digit:]]{2}$" (format nil "b~%"))
                          (list "(?n)^[[:space:]]{2}$" (format nil " ~%"))
                          (list "^([[:cntrl:]])$" (string (code-char 159)))
                          (list "(?x) ^ ( [[:xdigit:]] ) { 2 } $" "Ff")
                          (list "^([[:digit:]A-F_]){100}$" (make-string 100 :initial-element #\F))
                          (list "^(?:[[:lower:]0-9][A-F_X]){2}$" "aF9X")
                          (list "(?i)^([[:digit:]A-F_]){2}$" "7f")
                          (list "(?n)^[^[:digit:]A-F_]{2}$" (format nil "z~%"))
                          (list "^(?:[[:alpha:][:cntrl:]]){2}$" (string (code-char 159)))
                          (list "^([\\x41-\\x43_]){100}$" (make-string 100 :initial-element #\B))
                          (list "^([[.tab.]x]){2}$" (format nil "~Cx" #\Tab))
                          (list "^(?:(?:[[=a=]z]){2})$" "za")
                          (list "^([]a-]){2}$" "]-")
                          (list "^([\\dA-F_]){100}$" (make-string 100 :initial-element #\B))
                          (list "^([\\D_]){2}$" "🦉é")
                          (list "^(?:(?:[^\\D]){2})$" "23")
                          (list "(?n)^[\\W0]{2}$" (format nil "🦉~%"))
                          (list "(?n)^[^\\w0]{2}$" (format nil "🦉~%"))
                          (list "(?i)^([\\S\\s]){2}$" "🦉a")
                          (list "^([α-ω🦉]){100}$" (make-string 100 :initial-element #\λ))
                          (list "(?i)^([A-α]){2}$" "aλ")
                          (list "^[\\u009f-\\u00a1]{2}$" (map 'string #'code-char '(159 161)))
                          (list "^([[.🦉.][=é=]]){2}$" "🦉é")
                          (list "^[[:digit:]α-ω]{2}$" "7λ")
                          (list "^[^\\W🦉]{2}$" "a🦉")
                          (list "^[\\U0010ffff]$" (string (code-char #x10ffff)))))
    (destructuring-bind (pattern input) workload
      (dolist (text (list input (concatenate 'string input "x")))
        (let ((status (reference-exec (reference-points text) (reference-points pattern)
                                      expected diagnostic)))
          (multiple-value-bind (found handled) (are-fixed-exec text pattern span nil nil workspace)
            (assert handled)
            (assert (= status (if found 0 1)))
            (when found (assert (equalp expected span))))))))
  (assert (not (nth-value 1 (are-fixed-exec "" "a{255}b{2}" span nil nil))))
  (assert (not (nth-value 1 (are-fixed-exec "" "[abc]" span nil nil
                                            (make-array 5 :element-type '(unsigned-byte 32))))))
  (assert (are-fixed-exec "b" "[abc]" span nil nil
                          (make-array 6 :element-type '(unsigned-byte 32))))
  (let ((buffer (make-array 9 :element-type '(unsigned-byte 32)
                              :initial-element #xffffffff)))
    (assert (are-fixed-exec "λ" "[aα-ω]" span nil nil buffer))
    (multiple-value-bind (found handled) (are-fixed-exec "λ" "[aβ-κ]" span nil nil buffer)
      (assert handled)
      (assert (not found))))
  (assert (not (nth-value 1 (are-fixed-exec "λ" "[aα-ω]" span nil nil
                                            (make-array 8 :element-type '(unsigned-byte 32))))))
  (dolist (pattern '("a{256}" "a{2,3}" "a{2,}" "(?e)a{2}?" "a{2}??"
                     "(?:a|b){2}" "(?:^a){2}" "(?e)(?:a){2}" "(?:ab"
                     "(?:ab){2,3}" "(?:a)(?:b)?" "^(?:(?:){255}){255}$"
                     "(?b)\\(a\\)\\1" "(?b)a\\{1,2\\}" "(?b)a\\{256\\}"
                     "(?b)\\(a"))
    (assert (not (nth-value 1 (are-fixed-exec "" pattern span nil nil workspace)))))
  (let* ((pattern "^([α-ω🦉]){100}$")
         (text (make-string 100 :initial-element #\λ))
         (iterations 10000)
         (c-time (measure-reference (reference-points text) (reference-points pattern)
                                    expected diagnostic iterations))
         (start (get-internal-run-time))
         (bytes (sb-ext:get-bytes-consed)))
    (dotimes (index iterations)
      (assert (are-fixed-exec text pattern span nil nil workspace)))
    (assert (= bytes (sb-ext:get-bytes-consed)) () "Fixed bounds allocated")
    (format t "Unicode bracket exact repeat: one-shot Lisp ~,3f us / C ~,3f us, 0 Lisp bytes~%"
            (/ (* 1000000.0d0 (- (get-internal-run-time) start)) iterations internal-time-units-per-second)
            (/ (* 1000000.0d0 c-time) iterations internal-time-units-per-second))))

(let* ((pattern (with-output-to-string (stream)
                  (write-char #\^ stream)
                  (dotimes (index 20) (write-string "a{255}" stream))
                  (write-char #\$ stream)))
       (text (make-string 5100 :initial-element #\a))
       (workspace (make-array (length text) :element-type '(unsigned-byte 32)))
       (polls 0))
  (assert (are-fixed-exec text pattern nil nil nil workspace))
  (assert (eq :cancelled
              (catch 'cancelled
                (are-fixed-exec text pattern nil nil
                                (lambda ()
                                  (when (= (incf polls) 3) (throw 'cancelled :cancelled)))
                                workspace)))))

(defun benchmark-compiled-regex (pattern text span)
  (let ((program (or (let ((nfa (are-compile-nfa pattern nil (not (null span)))))
                       (when (and nfa (or (null span) (are-nfa-extractable-p nfa))) nfa))
                     (are-compile-reference-pattern pattern nil (not (null span))))))
    (etypecase program
      (are-nfa
       (if span
           (lambda () (values (are-nfa-extract program text span nil) t))
           (lambda () (values (are-nfa-match-p program text nil) t))))
      (are-wide-nfa
       (let ((scratch
               (make-array (if span (are-wide-nfa-extract-workspace-size program)
                               (are-wide-nfa-workspace-size program))
                           :element-type 'fixnum))
             (assertions (make-array (are-nfa-lookaround-workspace-size program text)
                                     :element-type 'bit))
             (frontier (make-array (are-lookaround-frontier-size program) :element-type 'fixnum))
             (capture-bits (make-array (are-wide-nfa-capture-workspace-size program text)
                                       :element-type 'bit)))
         (if span
             (lambda () (values (are-wide-nfa-extract program text span nil scratch assertions
                                                      frontier capture-bits)
                                t))
             (lambda () (values (are-wide-nfa-match-p program text nil scratch assertions frontier)
                                t)))))
      (are-backref (lambda () (are-backref-exec program text span nil)))
      (are-capture-sequence
       (let* ((context (are-capture-sequence-assertion-context program))
              (assertions (when context
                            (make-array (are-nfa-lookaround-workspace-size context text)
                                        :element-type 'bit)))
              (workspace (make-are-backref-workspace
                          (are-capture-sequence-frontier-size program)
                          (if (are-capture-sequence-wide-variable-p program)
                              (are-backref-endpoint-workspace-size text)
                              0)
                          (max 1 (are-capture-sequence-capture-count program)))))
         (lambda () (are-capture-sequence-exec program text span nil assertions workspace)))))))

(let* ((ignored (make-string (+ +are-pattern-length-limit+ 100) :initial-element #\x))
       (comment (concatenate 'string "(?#" ignored ")"))
       (line (format nil "#~a~%" ignored))
       (spaces (make-string (length ignored) :initial-element #\Space))
       (span (make-span))
       (expected (make-span))
       (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (workload (list (list (concatenate 'string comment "^(a|b)+$") "abab")
                          (list (concatenate 'string "(?x)" line "^(a)(?:\\1b)+$") "aab")
                          (list (concatenate 'string "(?x)" spaces "^(a|b)+$") "abab")
                          (list (concatenate 'string "^(a|b)+" comment "$") "abab")
                          (list (concatenate 'string "^(a)" comment "(?:\\1b)+$") "aab")
                          (list (concatenate 'string "(?x)^(a){1," line "2}$") "aa")))
    (destructuring-bind (pattern text) workload
      (assert (zerop (reference-exec (reference-points text) (reference-points pattern)
                                     expected diagnostic)))
      (multiple-value-bind (found handled) (funcall (benchmark-compiled-regex pattern text span))
        (assert (and handled found (equalp expected span))))))
  (let ((invalid (concatenate 'string "(?x)a{2," line "256")))
    (assert (> (reference-exec (reference-points "") (reference-points invalid)
                               expected diagnostic) 1))
    (assert (equal (are-regex-syntax-diagnostic invalid nil)
                   (sb-ext:octets-to-string diagnostic :end (position 0 diagnostic))))))


(let* ((size (+ +are-pattern-length-limit+ 100))
       (letters (make-string size :initial-element #\a))
       (interleaved (with-output-to-string (stream)
                      (dotimes (index size) (write-string "aλ" stream))))
       (ranges (with-output-to-string (stream)
                 (dotimes (index size) (write-string "a-cλ-ν" stream))))
       (classes (with-output-to-string (stream)
                  (dotimes (index size) (write-string "[:digit:][.a.]" stream))))
       (covered-ranges
         (with-output-to-string (stream)
           (write-char (code-char #x4e00) stream)
           (write-char #\- stream)
           (write-char (code-char (+ #x4e00 size 1)) stream)
           (dotimes (index size)
             (write-char (code-char (+ #x4e00 index)) stream)
             (write-char #\- stream)
             (write-char (code-char (+ #x4e00 index 1)) stream))))
       (joined-ranges
         (with-output-to-string (stream)
           (flet ((write-range (low high)
                    (write-char (code-char (+ #x4e00 low)) stream)
                    (write-char #\- stream)
                    (write-char (code-char (+ #x4e00 high)) stream)))
             (write-range 0 (1- size))
             (write-range size (* 2 size))
             (dotimes (index size) (write-range index (+ size index))))))
       (zeroes (make-string size :initial-element #\0))
       (span (make-span))
       (expected (make-span))
       (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (workload (list (list (concatenate 'string "^([" letters "-c]+)$") "cab")
                          (list (concatenate 'string "^([" letters "]+)\\1$") "aaaa")
                          (list (concatenate 'string "^[^" letters "]+$") "bbb")
                          (list (concatenate 'string "^([" interleaved "]+)\\1$") "aλaλ")
                          (list (concatenate 'string "^([" interleaved "a-c]+)$") "cλb")
                          (list (concatenate 'string "^([" ranges "]+)\\1$") "cλcλ")
                          (list (concatenate 'string "^([" classes "]+)$") "1a2")
                          (list (concatenate 'string "^([" covered-ranges "]+)\\1$") "一一")
                          (list (concatenate 'string "^([" joined-ranges "]+)\\1$") "一一")
                          (list (concatenate 'string "^[^a-fh-z" letters "]+$") "g")
                          (list (concatenate 'string "^(a){" zeroes "1,2}$") "aa")))
    (destructuring-bind (pattern text) workload
      (assert (zerop (reference-exec (reference-points text) (reference-points pattern)
                                     expected diagnostic)))
      (multiple-value-bind (found handled) (funcall (benchmark-compiled-regex pattern text span))
        (assert (and handled found (equalp expected span)))))))


(let ((span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (workload '(("a|b|" "abx" nil) ("λ|β|" "λλ" t) ("\\x61|b|" "aa" t)
                      ("ab|bc|" "abbcx" nil 950) ("λλ|ββ|" "λλλλ" t 950)
                      ("\\u0061b|bca|" "abab" t 950)
                      ("[ab]|[bc]|" "abcx" nil 600) ("(?:ab)|(?:bc)|" "abbcx" nil 600)
                      ("(?:a[bc])|(?:b[cd])|" "acac" t 600) ("a{2}|b{2}|" "aax" nil 600)
                      ("(?:ab|ac)z|(?:ab|bd)y|" "aby" nil 450)))
    (destructuring-bind (alternatives text reference-p &optional (copies 5000)) workload
      (let ((pattern (with-output-to-string (stream)
                       (write-string "^(" stream)
                       (dotimes (index copies) (write-string alternatives stream))
                       (write-string (if reference-p "x)\\1$" "x)+$") stream))))
        (assert (zerop (reference-exec (reference-points text) (reference-points pattern)
                                       expected diagnostic)))
        (multiple-value-bind (found handled) (funcall (benchmark-compiled-regex pattern text span))
          (assert (and handled found (equalp expected span))))))))


(let ((span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (workload '(("\\A([a-c]+?)\\Z" "abc")
                      ("\\A\\Z([a-c]+)" "abc")
                      ("([a-c]+)\\A\\Z" "abc")
                      ("(?n)^([a-c]+)$" "z
abc")
                      ("(?i)^([^d]{2,3})$" "ABC")
                      ("^([a-z]*)$" "")))
    (destructuring-bind (pattern text) workload
      (let ((status (reference-exec (reference-points text) (reference-points pattern)
                                    expected diagnostic)))
        (multiple-value-bind (found handled) (funcall (benchmark-compiled-regex pattern text span))
          (assert (and handled (= status (if found 0 1))))
          (when found (assert (equalp expected span))))))))


(let ((span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (workspace (make-are-backref-workspace)))
  (dolist (workload
           '(("^(a)(?:^\\1?|$\\1?){1}$" "a" "" "aa" "ab")
             ("^(a)(?:b\\1|c\\1){1}d$" "abad" "acad" "ad")
             ("^(a)(?:(?=b)b\\1|$\\1?){1}$" "aba" "a" "aa")
             ("(?i)^(a)(?:b\\1|c){1}$" "AbA" "ac" "acA")
             ("^(a)(?:b\\1|c)z$" "abaz" "acz" "az")))
    (destructuring-bind (pattern &rest inputs) workload
      (let ((program (are-compile-capture-sequence pattern nil))
            (points (reference-points pattern)))
        (assert program () "Reference alternation declined ~s" pattern)
        (dolist (text inputs)
          (let ((status (reference-exec (reference-points text) points expected diagnostic)))
            (multiple-value-bind (found handled)
                (are-capture-sequence-exec program text span nil nil workspace)
              (assert handled)
              (assert (= status (if found 0 1)) () "~s on ~s" pattern text)
              (assert (eq found (are-capture-sequence-exec program text nil nil nil workspace)))
              (when found (assert (equalp expected span))))))
        (let ((text (first inputs))
              (bytes (sb-ext:get-bytes-consed)))
          (dotimes (index 5000)
            (assert (are-capture-sequence-exec program text span nil nil workspace)))
          (assert (= bytes (sb-ext:get-bytes-consed))))))))


(let ((span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("((){1,1}?)*" "((){1,1}?)??" "(?:((){1,1}?){2}?)*"
                     "(?:(?:(){0,2}?){1,1}?)*" "^((){1,1}?)*a$" "(?:(){1,1}?a{0})*"))
    (dolist (text '("" "a" "aa"))
      (let* ((status (reference-exec (reference-points text) (reference-points pattern)
                                     expected diagnostic))
             (execute (benchmark-compiled-regex pattern text span)))
        (multiple-value-bind (found handled) (funcall execute)
          (assert handled)
          (assert (= status (if found 0 1)) () "~s on ~s" pattern text)
          (when found (assert (equalp expected span))))))))


(let ((span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("^(?:.*){1,1}?(b.*){1,1}(?:.*)$"
                     "^(?:.*){1,1}?(b)$"
                     "^(?:([xy])?)$"
                     "^(?:(?:a*|x*)){1,1}?(a+){1,1}(?:.*)$"
                     "^(?:.*){1,1}?(λ.*){1,1}(?:.*)$"))
    (dolist (text '("" "a" "bbb" "abbb" "aaax" "baab" "xλβλ"))
      (let* ((expected-status (reference-exec (reference-points text) (reference-points pattern)
                                              expected diagnostic))
             (execute (benchmark-compiled-regex pattern text span)))
        (multiple-value-bind (found handled) (funcall execute)
          (assert handled)
          (assert (= expected-status (if found 0 1)) () "~s on ~s" pattern text)
          (when found (assert (equalp expected span) () "Span ~s on ~s" pattern text)))))))


(let ((span (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("(*)" "a(b" "(?b)a\\(b" "a)b" "(?b)a\\)b" "^*" "a**"
                     "a{1,0}" "a{1,2,3}" "a{257}" "a{1" "(?b)a\\{0,1"
                     "a{256" "a{999" "a{2550" "a{0,256" "a{256," "a{256}"
                     "(?e)a{256" "(?b)a\\{256" "(?x)a{ 2 5 6 # comment"
                     "a[0-[=x=]]" "a[[:woopsie:]]" "a[[..]]b" "a[[.a"
                     "a[" "a[b-" "a[c-b]" "a[a-b-c]" "a[\\Z]b"
                     "a\\" "a\\u008x" "a\\xq" "a\\7b" "a((b)\\1)"
                     "(?b)a\\12b" "x(\\w)(?=(\\1))" "(?z)ab" "[a-\\d" "[z-a\\" "[[::]"))
    (let ((status (reference-exec (reference-points "") (reference-points pattern)
                                  span diagnostic)))
      (assert (> status 1) () "C accepted invalid pattern ~s" pattern)
      (assert (equal (are-regex-syntax-diagnostic pattern nil)
                     (sb-ext:octets-to-string diagnostic :end (position 0 diagnostic)
                                                         :external-format :utf-8))
              () "Diagnostic mismatch for ~s" pattern)))
  (dolist (pattern '("a(b)\\1" "(?b)a\\(b\\)\\1" "(?e)a)b" "(?b)^*" "(?q)["
                     "[---]" "[[:<:]]" "(?=(a))a" "((a)\\2)" "(?x)a{ 2 , 3 }" "(?b)a\\{\\}" "[---D]"))
    (assert (null (are-regex-syntax-diagnostic pattern nil)) () "Invalid diagnostic for ~s" pattern)))


(let ((span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (workspace (make-are-backref-workspace)))
  (dolist (workload
           '(("^((.)\\2|..)\\2$" "aaa" "aba" "bbb" "abadef")
             ("^(..|(.)\\2)\\2$" "aaa" "aba" "bbb" "")
             ("^((.)\\2|..)\\1$" "aaaa" "abab" "abba" "bbbb")
             ("^((.)\\2|(ab))\\3$" "abab" "aaaa" "abaa")
             ("^(a)(\\1b|(ba))\\2$" "aabab" "ababa" "ababb")
             ("(?i)^((.)\\2|..)\\2$" "aAa" "abA" "AAA")))
    (destructuring-bind (pattern &rest inputs) workload
      (let ((program (are-compile-capture-sequence pattern nil))
            (points (reference-points pattern)))
        (assert program () "Captured alternatives declined ~s" pattern)
        (dolist (text (cons "" inputs))
          (let ((status (reference-exec (reference-points text) points expected diagnostic)))
            (multiple-value-bind (found handled)
                (are-capture-sequence-exec program text span nil nil workspace)
              (assert handled)
              (assert (= status (if found 0 1)) () "~s on ~s" pattern text)
              (assert (eq found (are-capture-sequence-exec program text nil nil nil workspace)))
              (when found (assert (equalp expected span))))))
        (let ((text (first inputs))
              (bytes (sb-ext:get-bytes-consed)))
          (dotimes (index 5000)
            (are-capture-sequence-exec program text span nil nil workspace))
          (assert (= bytes (sb-ext:get-bytes-consed))))))))


(let ((span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (workload
           '(("^(.+?)(?:/(.+?))(?:/(.+?)\\3)?$" "foo/bar/baz/quux" "foo/bar/abab" "foo/bar")
             ("^(?:(a+)\\1)?z$" "z" "aaz" "aaaaz" "aa")
             ("^x(?:(a+?)\\1)??yz$" "xyz" "xaaaayz" "xaayz")
             ("^(a+)(?:/(b+))\\2\\1$" "aa/bbaa" "aa/bba" "ab")
             ("^(a+)/(?:z(b+)\\1)?$" "aa/" "aa/zbaa" "aa/zbba")))
    (destructuring-bind (pattern &rest inputs) workload
      (let ((program (are-compile-capture-sequence pattern nil))
            (workspace (make-are-backref-workspace))
            (points (reference-points pattern)))
        (assert program () "Optional group declined ~s" pattern)
        (dolist (text inputs)
          (let ((status (reference-exec (reference-points text) points expected diagnostic)))
            (multiple-value-bind (found handled)
                (are-capture-sequence-exec program text span nil nil workspace)
              (assert handled)
              (assert (= status (if found 0 1)) () "~s on ~s" pattern text)
              (when found (assert (equalp expected span))))))
        (let ((text (first inputs))
              (bytes (sb-ext:get-bytes-consed)))
          (dotimes (index 5000)
            (assert (are-capture-sequence-exec program text nil nil nil workspace)))
          (assert (= bytes (sb-ext:get-bytes-consed))))))))


(let ((span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("a[---]b" "(?b)a[---]b" "(?e)a[+--]b" "a[+--]+b"))
    (dolist (text '("a-b" "a+b" "a,b" "a--b" "a/b" "a0b"))
      (let ((status (reference-exec (reference-points text) (reference-points pattern)
                                    expected diagnostic)))
        (multiple-value-bind (found handled) (are-fixed-exec text pattern span nil nil)
          (unless handled
            (let ((program (are-compile-nfa pattern nil t)))
              (assert program)
              (setf found (are-nfa-extract program text span nil))))
          (assert (= status (if found 0 1)))
          (when found (assert (equalp expected span)))))))
  (dolist (pattern '("a([bc])(\\1*)" "((.))(\\2)" "((.))(\\2){0}"
                     "(a)(\\1{0})\\2" "(a)|b(\\1{0})" "(a)(\\1+)\\2"))
    (dolist (text '("" "a" "aa" "aaaa" "ab" "abb" "accc" "b" "xy" "xyy"))
      (let* ((expected-status (reference-exec (reference-points text) (reference-points pattern)
                                              expected diagnostic))
             (extract (benchmark-compiled-regex pattern text span)))
        (multiple-value-bind (found handled) (funcall extract)
          (assert handled)
          (assert (= expected-status (if found 0 1)) () "~s on ~s" pattern text)
          (when found (assert (equalp expected span))))))))


(let ((span (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8)))
      (a (make-string 72 :initial-element #\a))
      (b (make-string 80 :initial-element #\b)))
  (dolist (workload
           (list (list "^(a)(?:\\1{0}b){65,80}$" (concatenate 'string "a" b))
                 (list "^a{65,80}(b)(?:\\1{0}c)+$" (concatenate 'string a "bcc"))
                 (list "^(a)(?:(?=b{80})\\1{0}b){1,2}b{78,79}$"
                       (concatenate 'string "a" b))
                 (list "^(a)(?:\\1{0}b){65,80}$|c" "c")))
    (destructuring-bind (pattern input) workload
      (assert (are-wide-nfa-p (are-compile-reference-pattern pattern nil t)))
      (dolist (text (list "" input (concatenate 'string input "x")))
        (let* ((status (reference-exec (reference-points text) (reference-points pattern)
                                       expected diagnostic))
               (extract (benchmark-compiled-regex pattern text span))
               (match-p (benchmark-compiled-regex pattern text nil)))
          (assert (= status (if (funcall extract) 0 1)) () "~s on ~s" pattern text)
          (when (zerop status)
            (assert (equalp expected span))
            (assert (funcall match-p))
            (let ((bytes (sb-ext:get-bytes-consed)))
              (dotimes (index 5000) (assert (funcall extract)))
              (assert (= bytes (sb-ext:get-bytes-consed))))))))))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("a*(a*)(\\1{0}a*\\1{0}a*){2,3}?\\1"
                     "(?in)a*(a*)(\\1{0}a*\\1{0}a*){2,3}?\\1"
                     "a*?(a?b)(a*\\1{0}[ab]{0,2}\\1{0}){2,3}?$"
                     "(?w)(a*)b(b)a?(?:(?:a|)\\2{0}(?:a|)\\2{0}){2}\\1"))
    (dolist (input '("" "a" "aa" "b" "aab" "abbab"))
      (let ((execute (benchmark-compiled-regex pattern input actual))
            (status (reference-exec (reference-points input) (reference-points pattern)
                                    expected diagnostic)))
        (multiple-value-bind (found handled) (funcall execute)
          (assert handled)
          (assert (= status (if found 0 1)) () "~s / ~s" pattern input)
          (when found (assert (equalp actual expected))))))))

(dolist (pattern '("^(a)(?:\\1{0}b)+$" "^(a)(b\\1{0}){2}$"
                   "^(a)(?:(?=b)\\1{0}b)+$" "(a)(?:\\1{0}b)+|c"
                   "a*?(a?b)(a*\\1{0}[ab]{0,2}\\1{0}){2,3}?$"))
  (let ((program (are-compile-reference-pattern pattern nil))
        (pattern-points (reference-points pattern))
        (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
    (assert (typep program 'are-nfa))
    (dolist (input '("" "a" "aa" "ab" "abb" "ac" "b" "c" "aab" "abbb"))
      (let ((text-points (reference-points input)))
        (sb-sys:with-pinned-objects (pattern-points text-points diagnostic)
          (assert (= (reference-match
                      (sb-sys:vector-sap pattern-points) (length pattern-points)
                      (sb-sys:vector-sap text-points) (length text-points)
                      (sb-sys:vector-sap diagnostic) (length diagnostic) (sb-sys:int-sap 0))
                     (if (are-nfa-match-p program input nil) 0 1))))))))

(let ((actual (make-span))
      (expected (make-span))
      (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (workload '(("(ab+)\\1" "aabbbabbb") ("(?i)(ab+)\\1" "ABBBabbb")
                      ("n(ab+)\\1" "nabbbabbb") ("(a+)(b+)\\2\\1" "aaabbbbaaa")
                      ("(n)?(a+)\\2" "aaaa") ("(?<=x)(ab+)\\1" "abbbabbb")))
    (destructuring-bind (pattern tail) workload
      (dolist (prefix-length '(63 64 4095 8192))
        (let* ((input (concatenate 'string (make-string prefix-length :initial-element #\x) tail))
               (points (reference-points input))
               (reference-pattern (reference-points pattern))
               (status (reference-exec points reference-pattern expected diagnostic)))
          (multiple-value-bind (found handled)
              (funcall (benchmark-compiled-regex pattern input actual))
            (assert handled)
            (assert (= status (if found 0 1)))
            (when found (assert (equalp actual expected))))
          (sb-sys:with-pinned-objects (points reference-pattern diagnostic)
            (assert (eql
                     (zerop (reference-match
                             (sb-sys:vector-sap reference-pattern) (length reference-pattern)
                             (sb-sys:vector-sap points) (length points)
                             (sb-sys:vector-sap diagnostic) (length diagnostic) (sb-sys:int-sap 0)))
                     (funcall (benchmark-compiled-regex pattern input nil))))))))))

(let ((text (make-string 12000 :initial-element #\x)))
  (dolist (pattern '("(?i)(ab+)\\1" "(?i)(a+)(b+)\\2\\1"))
    (let ((program (are-compile-reference-pattern pattern nil))
          (polls 0))
      (flet ((poll ()
               (when (= (incf polls) 2) (throw 'cancelled :cancelled))))
        (assert (eq :cancelled
                    (catch 'cancelled
                      (etypecase program
                        (are-backref (are-backref-exec program text nil #'poll))
                        (are-capture-sequence (are-capture-sequence-exec program text nil #'poll))))))))))

(let ((haystack (make-string 2048 :initial-element #\x))
      (iterations 10000))
  (format t "~%Cached execution on prepared inputs (Lisp / C)~%")
  (dolist (workload
           (list (list "literal hit" "^abcdef$" "abcdef" nil)
                 (list "late literal hit" "needle" (concatenate 'string haystack "needle") nil)
                 (list "late literal span" "needle" (concatenate 'string haystack "needle") t)
                 (list "folded late literal hit" "(?i)needle"
                       (concatenate 'string haystack "NEEDLEneedle") nil)
                 (list "folded late literal span" "(?i)needle"
                       (concatenate 'string haystack "NEEDLEneedle") t)
                 (list "two possible leading literals" "(?:needle|thread)"
                       (concatenate 'string haystack "threadneedle") t)
                 (list "two-character leading class" "[ab]z"
                       (concatenate 'string haystack "bzaz") t)
                 (list "folded two-character leading class" "(?i)[AaBb]z"
                       (concatenate 'string haystack "BZaz") t)
                 (list "literal miss" "needle" haystack nil)
                 (list "late class hit" "[a-f]" (concatenate 'string haystack "b") nil)
                 (list "class repetition miss" "[a-f]+z" haystack nil)
                 (list "alternating repetition" "^(?:abc|def)+$" "abcdefabc" nil)
                 (list "lazy span" "a.*?b" "xxa123b451b" t)
                 (list "variable capture" "a+(b+)c" "xxaaabbc" t)
                 (list "lookahead" "a(?=b)" "ab" t)
                 (list "late lookbehind" "(?<=a+)b" (concatenate 'string haystack "aaab") t)
                 (list "backreference" "(.)\\1" "book" nil)
                 (list "backreference with missing suffix" "(a+)\\1z"
                       (make-string 128 :initial-element #\a) nil)
                 (list "literal backreference miss" "^(a+)(b+)\\2\\1$"
                       (concatenate 'string (make-string 128 :initial-element #\a) "bb") nil)
                 (list "repeated reference unit" "^(\\w+)( \\1)+$" "abc abc abc" t)
                 (list "variable reference unit" "^(.+)( +\\1)+$" "abc  abc   abc" t)
                 (list "optional separator" "^(.+)( *\\1)+$" "abcabc  abc" t)
                 (list "quantified inner capture in a backreference repeat"
                       "^((a+)*\\2b)+$" "aabaab" t)
                 (list "variable-width captured alternation with backreferences"
                       "^((a+)\\2|b+)\\1$" "aaaa" t)
                 (list "noncapturing sequence with backreferences"
                       "(?:((a)+\\2){1,2}\\2)" "aaaa" t)
                 (list "noncapturing alternation followed by a capture and backreference"
                       "^(?:(a+)\\1|b+)(a*)\\2$" "aaaa" t)
                 (list "repeat with a backreference to an earlier branch"
                       "^(a)$|^b(?:\\1c|d)+$" "bddd" nil)
                 (list "mixed greedy and reluctant prefix before a backreference"
                       "^a*?a*(a+)\\1$" "aaaa" t)
                 (list "mixed quantifier preferences inside a noncapturing group"
                       "^(?:a*?a*)(a+)\\1$" "aaaa" t)
                 (list "mixed quantifier preferences before a nested capture"
                       "^(a*?a*(a+))\\2$" "aaaa" t)
                 (list "wide approximate search for a nullable backreference"
                       "(a*)(?:^|(\\1))\\2|b{70,80}" "aaaa" t)
                 (list "129 captures with a high-numbered backreference"
                       (concatenate 'string (many-capture-pattern 129) "|^z$")
                       (make-string 130 :initial-element #\a) t)
                 (list "optional capture inside a bounded regular repeat"
                       "(?:(a)?b){0,3}" "bbab" t)
                 (list "zero-count group keeps later capture numbering"
                       "^(?:(a?)|b){0}(b)\\2$" "bb" nil)
                 (list "backreference inside a cancelled repeat"
                       "^(a)(?:(b*)\\1){0}(b)\\3$" "abb" t)
                 (list "empty nested repeat with a reluctant exact-count child"
                       "^(?:(?:(){1,1}?))*\\1$" "" t)
                 (list "direct nullable capture with a reluctant exact-count body"
                       "^((?:){1,1}?)*\\1$" "" nil)
                 (list "empty repeated sequence with a leading reluctant atom"
                       "^((){1,1}?())*\\1$" "" nil)
                 (list "empty repeated sequence with a trailing reluctant exact atom"
                       "^(()(){1,1}?)*\\2\\3$" "" nil)
                 (list "wrapped reluctant exact-count capture between empty siblings"
                       "^(()(?:(){1,1}?)())*\\2\\3\\4$" "" nil)
                 (list "multiple wrapped reluctant exact-count captures"
                       "^((?:(){1,1}?)()(?:(){1,1}?))*\\2\\3\\4$" "" nil)
                 (list "direct reluctant exact-count capture between empty siblings"
                       "^(()(){1,1}?())*\\2\\3\\4$" "" nil)
                 (list "reluctant exact-count capture after a zero-count literal"
                       "^(a{0}(){1,1}?)*\\1\\2$" "" nil)
                 (list "reluctant exact-count capture after a cancelled alternation"
                       "^((?:ab|c+){0}(){1,1}?)*\\1\\2$" "" nil)
                 (list "reluctant exact-count capture after a cancelled capture"
                       "^((a){0}(){1,1}?)*\\1\\3$" "" nil)
                 (list "reluctant exact-count capture after a cancelled assertion"
                       "^b((?:(?=a)){0,0}?(){1,1}?)*\\2$" "b" nil)
                 (list "reluctant exact-count capture after a cancelled backreference"
                       "^(a)((?:\\1a){0}(){1,1}?)*\\3$" "a" t)
                 (list "reluctant exact-count capture after a live assertion"
                       "^((?=a)(){1,1}?)*a\\2$" "a" t)
                 (list "reluctant exact-count capture after a live empty backreference"
                       "^()(\\1(){1,1}?)*\\3$" "" nil)
                 (list "reluctant exact-count capture after quantified empty backreference"
                       "^()(\\1{2}(){1,1}?)*\\3$" "" nil)
                 (list "variable-count backreference to an empty capture"
                       "^()(\\1{1,3}(){1,1}?\\1{1,3})*\\3$" "" nil)
                 (list "reluctant variable-count backreference to an empty capture"
                       "^()((){1,1}?\\1{1,3}?)*\\3$" "" nil)
                 (list "reluctant equal-bound backreference to an empty capture"
                       "^()((){1,1}?\\1{1,1}?)*\\3$" "" nil)
                 (list "zero-width repeat with a captured backreference"
                       "^()((\\1)(){1,1}?)*\\3\\4$" "" nil)
                 (list "zero-width proof through a captured backreference"
                       "^()((\\1)\\3(){1,1}?)*\\4$" "" nil)
                 (list "fixed nonzero width through a captured backreference"
                       "^(a)((\\1)\\3b)+$" "aaabaab" t)
                 (list "repeat with a known minimum backreference width"
                       "^(abcd)((\\1)\\3{1,2}x)+$" "abcdabcdabcdxabcdabcdabcdx" t)
                 (list "variable repeat before a multi-step suffix"
                       "^(a)((\\1)\\3{1,2}b)+c?(d{8})\\4$" "aaabdddddddddddddddd" t)
                 (list "reluctant variable repeat reaching its full minimum width"
                       "^(a)((\\1)\\3{1,2}b)+?c?(d{8})\\4"
                       (concatenate 'string "aaabdddddddddddddddd"
                                    (make-string 256 :initial-element #\x)) t)
                 (list "bounded variable repeat before a long suffix"
                       "^(a)((\\1)\\3{1,2}b){1,2}"
                       (concatenate 'string "aaabaab" (make-string 256 :initial-element #\x)) t)
                 (list "bounded regular atom inside a backreference repeat"
                       "^(a)((\\1)\\3b{1,2}){1,2}"
                       (concatenate 'string "aaabaab" (make-string 256 :initial-element #\x)) t)
                 (list "bounded alternation inside a backreference repeat"
                       "^(a)((\\1)\\3b|\\1c){1,2}"
                       (concatenate 'string "aaabaab" (make-string 256 :initial-element #\x)) t)
                 (list "exact-end repeat before a bounded suffix"
                       "^(a)(((\\1)\\4b{1,2})+?c?(d{8})\\5)$"
                       "aaabaabaabaabdddddddddddddddd" t)
                 (list "nullable repeat with a one-character iteration bound"
                       "^()((\\1)\\3b?)+c$"
                       (concatenate 'string (make-string 32 :initial-element #\b) "c") t)
                 (list "backreference repeat ending at an absolute anchor"
                       "^(a)(((\\1)\\4b{1,32}?){1,2}?c)$"
                       (with-output-to-string (stream)
                         (write-char #\a stream)
                         (dotimes (index 2)
                           (write-string "aa" stream)
                           (write-string (make-string 32 :initial-element #\b) stream))
                         (write-char #\c stream))
                       t)
                 (list "absolute end anchor inside an alternative"
                       "^(a)(((\\1)\\4b{1,32}?){1,2}?c)$|b+"
                       (with-output-to-string (stream)
                         (write-char #\a stream)
                         (dotimes (index 2)
                           (write-string "aa" stream)
                           (write-string (make-string 32 :initial-element #\b) stream))
                         (write-char #\c stream))
                       t)
                 (list "backreference repeat with a nested absolute end anchor"
                       "^(a)(((\\1)\\4b{1,32}?){1,2}?c\\Z)"
                       (with-output-to-string (stream)
                         (write-char #\a stream)
                         (dotimes (index 2)
                           (write-string "aa" stream)
                           (write-string (make-string 32 :initial-element #\b) stream))
                         (write-char #\c stream))
                       t)
                 (list "failed search with a nested absolute start anchor"
                       "(^a)((\\1)\\3b)+$"
                       (concatenate 'string (make-string 2048 :initial-element #\a) "b") t)
                 (list "fixed-width repeat exceeding its maximum"
                       "(^a)((\\1)\\3b){1,255}$"
                       (with-output-to-string (stream)
                         (write-char #\a stream)
                         (dotimes (index 256) (write-string "aab" stream)))
                       t)
                 (list "optional capture beside a nested backreference repeat"
                       "^(a)(?:(?:\\1b)*(?:b(b))?b){1,2}\\2$" "aabbbbb" t)
                 (list "ambiguous staged repeat before a final newline"
                       "(?n)^(ab??)(?:\\1(?:b|ab)*){1,5}b*$"
                       (with-output-to-string (stream)
                         (dotimes (index 130) (write-string "ab" stream))
                         (terpri stream))
                       t 1000)
                 (list "ambiguous staged repeat with an absolute end"
                       "^(ab??)(?:\\1(?:b|ab)*){1,5}b*$"
                       (with-output-to-string (stream)
                         (dotimes (index 130) (write-string "ab" stream)))
                       t 1000)
                 (list "oversized bracket with repeated ranges"
                       (with-output-to-string (stream)
                         (write-string "^([" stream)
                         (dotimes (index 1500) (write-string "a-cλ-ν" stream))
                         (write-string "]+)$" stream))
                       (make-string 128 :initial-element #\λ) t 3000)
                 (list "oversized bracket with repeated ranges, Boolean"
                       (with-output-to-string (stream)
                         (write-string "^([" stream)
                         (dotimes (index 1500) (write-string "a-cλ-ν" stream))
                         (write-string "]+)$" stream))
                       (make-string 128 :initial-element #\λ) nil 3000)
                 (list "oversized alternation with repeated group branches"
                       (with-output-to-string (stream)
                         (write-string "^(" stream)
                         (dotimes (index 450) (write-string "(?:ab|ac)z|(?:ab|bd)y|" stream))
                         (write-string "x)+$" stream))
                       "abzabyx" t 3000)
                 (list "oversized alternation in a repeated capture"
                       (with-output-to-string (stream)
                         (write-string "^(" stream)
                         (dotimes (index 600) (write-string "(?:a[bc])|(?:b[cd])|" stream))
                         (write-string "x)\\1$" stream))
                       "acac" t 3000)
                 (list "512 staged iterations with a variable-width tail"
                       "^(a)(?:\\1b+)+c$"
                       (with-output-to-string (stream)
                         (write-char #\a stream)
                         (dotimes (index 512) (write-string "ab" stream))
                         (write-char #\c stream))
                       t 3000)
                 (list "120 variable-width backreference iterations"
                       "^(a)(?:(\\1)\\2b|ab)+c$"
                       (with-output-to-string (stream)
                         (write-char #\a stream)
                         (dotimes (index 120) (write-string "aab" stream))
                         (write-char #\c stream))
                       t 1000)
                 (list "optional backreference group in a repeat"
                       "^((a)(?:(b)\\2)?c)+$" "abacac" t)
                 (list "nested alternation in a repeated sequence"
                       "^(a)(?:(?:\\1b|c\\1)d)+$" "aabdcad" t)
                 (list "nested backreference repeats"
                       "^((.)(?:\\2b)+)+\\2$" "aabccbc" t)
                 (list "quantified backreference in a repeated capture"
                       "^((a)?\\2?b)+$" "aabaab" t)
                 (list "optional capture in a repeated reference"
                       "^(a+)(?:(b)?\\1)+$" "abaa" t)
                 (list "repeated alternatives with an empty iteration"
                       "^((a*)\\2|b)*\\2$" "" t)
                 (list "repeated alternatives with variable-width branches"
                       "^((a+)\\2|b+){1,2}\\2$" "baaa" t)
                 (list "repeated alternatives with different branch widths"
                       "^((a)\\2|b){1,2}\\2$" "baaa" t)
                 (list "competing variable regions in a repeated reference"
                       "((a+)a*\\2)+\\2" "aaaaaa" t)
                 (list "variable repeated capture and reference"
                       "^((a+)\\2)+\\2$" "aaaaa" t)
                 (list "repeated unit with local capture and reference"
                       "^((.)\\2)+\\1$" "aabbbb" t)
                 (list "nullable zero-minimum nested capture" "^((a*)*b)\\2$" "b" t)
                 (list "ambiguous mandatory nested capture" "((a+)+b)\\2" "aaba" t)
                 (list "delimited nested capture" "^((a+b){2,3}a) \\2$" "abaaba aab" t)
                 (list "nested optional capture in a repeat" "^((a)?b){2}\\2$" "ababa" t)
                 (list "empty reference unit" "^(a*)(b*\\1)+$" "bbbb" t)
                 (list "long empty reference unit" "^(a*)(b*\\1)+$"
                       (make-string 256 :initial-element #\b) t 1000)
                 (list "separator with assertion" "^(a+)((?=-)-+\\1)+$" "a--a-a" t)
                 (list "bracketed reference unit" "^(a+)(\\[\\1\\])+$" "aa[aa][aa]" t)
                 (list "variable suffix in reference unit" "^(a+)(\\1b+){2}$" "aababb" t)
                 (list "multiple references per iteration" "^(a+)(b\\1c\\1)+$" "abacabaca" t)
                 (list "empty captures in a consuming iteration" "^(a*)(b\\1c\\1)+$" "bcbcbc" t)
                 (list "empty multi-reference iteration" "^(a*)(?:\\1b*\\1)+$" "" t)
                 (list "empty padding before final character" "^(a*)(?:b*\\1){2}$" "b" t)
                 (list "130 fixed-width multi-reference iterations" "^(a+)(b\\1c\\1){130}$"
                       (with-output-to-string (stream)
                         (write-char #\a stream)
                         (dotimes (index 130) (write-string "baca" stream)))
                       t 1000)
                 (list "quantified reference inside a repeat" "^(a+)(b\\1{2}c){2}$" "abaacbaac" t)
                 (list "variable count inside a repeat" "^(a+)(b\\1{1,3}c){2}$" "abacbaaac" t)
                 (list "regular repeat after zero-count removal" "^(a)(?:\\1{0}b)+$" "abbb" nil)
                 (list "substring after zero-count removal" "^(a+)(?:\\1{0}a)+b$" "aaab" t)
                 (list "cross-branch zero-count reference" "(a)|b\\1{0}" "b" nil)
                 (list "common reference in nested alternatives" "^(a+)(b\\1|c\\1)+$" "abaca" t)
                 (list "shared leading reference in nested alternatives" "^(a+)(\\1b|\\1c)+$" "aabac" t)
                 (list "late backreference" "(ab+)\\1" (concatenate 'string haystack "abbbabbb") t)
                 (list "late capture sequence" "(a+)(b+)\\2\\1"
                       (concatenate 'string haystack "aaabbbbaaa") t)
                 (list "multiple backreferences" "^(a+)(b+)\\2\\1$" "aaabbbbaaa" t)
                 (list "nested backreference" "^((a+)(b+))\\3\\2$" "aaabbbbaaa" t)
                 (list "alternating backreference" "(a+)\\1|(b+)\\2" "aaaa" t)))
    (destructuring-bind (label pattern text capture &optional sample-count) workload
      (let* ((iterations (or sample-count iterations))
             (expected (make-span))
             (actual (when capture (make-span)))
             (pattern-points (reference-points pattern))
             (text-points (reference-points text))
             (execute (benchmark-compiled-regex pattern text actual))
             (reference-time 0)
             (reference-status nil))
        (sb-sys:with-pinned-objects (pattern-points text-points expected)
          (let ((start (get-internal-run-time)))
            (setf reference-status
                  (reference-repeat (sb-sys:vector-sap pattern-points) (length pattern-points)
                                    (sb-sys:vector-sap text-points) (length text-points)
                                    (if capture (sb-sys:vector-sap expected) (sb-sys:int-sap 0))
                                    iterations)
                  reference-time (- (get-internal-run-time) start))))
        (multiple-value-bind (found handled) (funcall execute)
          (assert handled)
          (assert (= reference-status (if found 0 1)))
          (when (and found capture) (assert (equalp expected actual))))
        (let ((bytes (sb-ext:get-bytes-consed))
              (start (get-internal-run-time)))
          (dotimes (index iterations) (funcall execute))
          (let* ((lisp-time (- (get-internal-run-time) start))
                 (lisp-bytes (- (sb-ext:get-bytes-consed) bytes))
                 (scale (/ 1000000.0d0 iterations internal-time-units-per-second)))
            (assert (zerop lisp-bytes) () "~a allocated ~d bytes" label lisp-bytes)
            (when (plusp reference-time)
              (format t "~a: ~,3f us / ~,3f us (~,2fx), ~d Lisp bytes~%"
                      label (* scale lisp-time) (* scale reference-time)
                      (/ (float lisp-time 1d0) reference-time) lisp-bytes))))))))

(let* ((workspace (make-are-backref-workspace))
       (assertion-bits (make-array 32 :element-type 'bit))
       (span (make-span))
       (fixed (are-compile-reference-pattern "(?=a)(a+)\\1" nil))
       (nested (are-compile-reference-pattern "^((a+)(b+))\\3\\2$" nil))
       (alternate (are-compile-reference-pattern "(a+)\\1|(b+)\\2" nil))
       (search (are-compile-reference-pattern "(?<!b)(.*?)a*?\\1(?=a*$)" nil t)))
  (assert (typep fixed 'are-backref))
  (assert (typep nested 'are-capture-sequence))
  (assert (typep alternate 'are-capture-sequence))
  (let ((bytes (sb-ext:get-bytes-consed)))
    (dotimes (index 5000)
      (setf (aref (are-backref-workspace-budget workspace) 0) -1)
      (assert (are-backref-exec fixed "aaaa" span #'literal-test-poll assertion-bits workspace))
      (assert (are-capture-sequence-exec nested "aaabbbbaaa" span #'literal-test-poll nil workspace))
      (assert (= 5 (aref span 1)))
      (assert (are-capture-sequence-exec alternate "bbbb" nil #'literal-test-poll nil workspace))
      (multiple-value-bind (found handled)
          (are-capture-sequence-exec alternate "bbbb" span #'literal-test-poll nil workspace)
        (assert (and handled (not found))))
      (assert (= 5 (aref span 1)))
      (multiple-value-bind (found handled)
          (are-capture-sequence-exec search "ba" span #'literal-test-poll assertion-bits workspace)
        (assert (and handled (not found)))))
    (assert (= bytes (sb-ext:get-bytes-consed)) () "Caller-owned backreference scratch allocated"))
  (let* ((text (concatenate 'string "aa" (make-string 9000 :initial-element #\x)))
         (context (are-backref-prefix fixed))
         (bits (make-array (are-nfa-lookaround-workspace-size context text) :element-type 'bit))
         (bytes (sb-ext:get-bytes-consed)))
    (dotimes (index 500)
      (assert (are-backref-exec fixed text span #'literal-test-poll bits workspace))
      (assert (and (= 0 (aref span 0)) (= 1 (aref span 1)))))
    (assert (= bytes (sb-ext:get-bytes-consed)) () "Large caller-owned lookaround scratch allocated")))

(let* ((workspace (make-are-backref-workspace 0 0 +are-capture-slots+ 0 4096))
       (text (with-output-to-string (stream)
               (write-char #\a stream)
               (dotimes (index 512) (write-string "aab" stream))
               (write-char #\c stream)))
       (program (are-compile-reference-pattern "^(a)(?:(\\1)\\2b|ab)+c$" nil t))
       (span (make-span)))
  (assert (are-capture-sequence-repeat-stack-p program))
  (assert (are-capture-sequence-exec program text span nil nil workspace))
  (let ((stack (are-backref-workspace-repeat-stack workspace))
        (bytes (sb-ext:get-bytes-consed)))
    (dotimes (index 500)
      (assert (are-capture-sequence-exec program text span nil nil workspace)))
    (assert (= bytes (sb-ext:get-bytes-consed)))
    (assert (<= 512 (length stack) 4096))
    (assert (eq stack (are-backref-workspace-repeat-stack workspace)))
    (assert (and (= 0 (aref span 0)) (= 1 (aref span 1))))))

(let* ((workspace (make-are-backref-workspace 0 0 +are-capture-slots+ 4096))
       (text (with-output-to-string (stream)
               (write-char #\a stream)
               (dotimes (index 512) (write-string "ab" stream))
               (write-char #\c stream)))
       (span (make-span))
       (expected (make-span))
       (diagnostic (make-array 256 :element-type '(unsigned-byte 8))))
  (dolist (pattern '("^(a)(?:\\1b+)+c$" "^(a)(?:\\1b*)+c$"))
    (let ((program (are-compile-capture-sequence pattern nil t)))
      (assert (zerop (reference-exec (reference-points text) (reference-points pattern)
                                     expected diagnostic)))
      (assert (are-capture-sequence-exec program text span nil nil workspace))
      (assert (equalp expected span))
      (let ((bytes (sb-ext:get-bytes-consed)))
        (dotimes (index 2000)
          (assert (are-capture-sequence-exec program text span nil nil workspace)))
        (assert (= bytes (sb-ext:get-bytes-consed)))))))
