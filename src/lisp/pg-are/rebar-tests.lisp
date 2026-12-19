;;;; Reduced upstream rebar workloads for the PostgreSQL ARE scanner.
(in-package #:pg-are-tests)

(defun test-rebar-collation-and-escapes ()
  ;; The Russian count mismatches use Unicode folding or Unicode word classes.
  ;; The equivalent expectations below use PostgreSQL's C collation.
  (let ((scanner (create-scanner "Шерлок|Холмс" :case-insensitive-mode t)))
    (assert (= 1 (scan scanner " Шерлок ")))
    (assert (null (scan scanner " шерлок "))))
  (assert (null (scan "\\y\\w+\\y" " Шерлок ")))
  (let ((scanner (create-scanner "\\y[0-9A-Za-z_]+\\y")))
    (assert (equal '(1 4) (subseq (multiple-value-list (scan scanner "!foo?bar")) 0 2)))
    (assert (equal '(5 8) (subseq (multiple-value-list (scan scanner "!foo?bar" :start 4)) 0 2))))
  (assert (null (scan "\\bcat\\b" " cat ")))
  (assert (= 0 (scan "\\b" (string (code-char 8)))))
  (dolist (pattern '("\\p{L}{8,13}" "(?i:alpha)|beta" "alpha|(?i)beta"))
    (assert (handler-case (progn (create-scanner pattern) nil)
              (invalid-pattern () t)))))

(defun test-rebar-large-alternations ()
  ;; Model the generated date and dictionary alternatives with tiny haystacks.
  (let ((pattern (format nil "(~{~A~^|~}){1,1}"
                         (loop for year from 2000 below 2090
                               collect (format nil "~D~A" year "[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]")))))
    (assert (> (length pattern) pg-are::+are-pattern-length-limit+))
    (let ((scanner (create-scanner pattern)))
      (assert (equalp '(1 14 #(1) #(14))
                      (multiple-value-list (scan scanner "_2086123456789!"))))
      (assert (null (scan scanner "_2090123456789!")))))
  (assert (equalp '(2 10 #() #())
                  (multiple-value-list (scan "(?:alpha)|(?:alphabet)|beta" "xxalphabet!"))))
  (assert (equalp '(2 7 #() #())
                  (multiple-value-list
                   (scan "alpha|alphabet" (make-array 11 :element-type 'character
                                                         :adjustable t :initial-contents "xxalphabet!")
                         :start 2 :end 7))))
  (let* ((words (loop for code from #x400 below #x490 collect (code-char code)))
         (pattern (format nil "~{~A~^|~}" words))
         (scanner (create-scanner pattern)))
    (assert (null (pg-are::build-literal-choices pattern 0 nil)))
    (assert (= 1 (scan scanner (concatenate 'string " " (string (car (last words))))))))
  (let* ((words (loop for n below 160 collect (format nil "dictionary-entry-number-~3,'0D" n)))
         (pattern (format nil "~{(?:~A)~^|~}" words))
         (scanner (create-scanner pattern))
         (last (car (last words))))
    (assert (> (length pattern) pg-are::+are-pattern-length-limit+))
    (assert (string= last (scan-to-strings scanner (concatenate 'string "!" last "!"))))
    (assert (null (scan scanner "dictionary-entry-number-160")))))

(defun test-rebar-capture-workloads ()
  ;; Veryl assigns a capture to each token family. Use overlapping branches
  ;; so that both longest-match selection and ties affect the capture vector.
  (let* ((pattern (format nil "([A-Za-z_][A-Za-z_0-9]*)|(word)|([0-9]{2,6})|(->)|(-->)|(~A)|(.)"
                          (make-string 64 :initial-element #\z)))
         (scanner (create-scanner pattern)))
    (assert (equalp '(2 6 #(2 nil nil nil nil nil nil) #(6 nil nil nil nil nil nil))
                    (multiple-value-list (scan scanner "__word!" :start 2))))
    (assert (equalp '(2 5 #(nil nil nil nil 2 nil nil) #(nil nil nil nil 5 nil nil))
                    (multiple-value-list
                     (scan scanner (make-array 6 :element-type 'character
                                                 :adjustable t :initial-contents "!@-->!")
                           :start 2))))
    (assert (equalp '(2 3 #(nil nil nil nil nil nil 2) #(nil nil nil nil nil nil 3))
                    (multiple-value-list (scan scanner "!@-->!" :start 2 :end 3)))))
  (let* ((pattern (format nil "((?:short|~A)([0-9]{2,3}))" (make-string 64 :initial-element #\y)))
         (scanner (create-scanner pattern)))
    (assert (equalp '(2 10 #(2 7) #(10 10))
                    (multiple-value-list (scan scanner "xxshort1234!" :start 2)))))
  ;; Use quoted runs of ordinary letters to model the AWS grep pattern. The
  ;; start anchor is relative to the bounded scan, as in line-at-a-time grep.
  (let* ((pattern "(?n)^((')[A-Z]{16}(').*?(\\n^.*?){0,2}(')[a-z]{40}('))")
         (scanner (create-scanner pattern))
         (line (format nil "xxxx'~A' + '~A'!" (make-string 16 :initial-element #\A)
                       (make-string 40 :initial-element #\z))))
    (assert (null (scan scanner line)))
    (assert (null (scan scanner line :start 4 :end 30)))
    (assert (equalp '(4 67 #(4 4 21 nil 25 66) #(67 5 22 nil 26 67))
                    (multiple-value-list (scan scanner line :start 4))))
    (let (#+sbcl (before (sb-ext:get-bytes-consed)))
      (dotimes (trial 4096)
        (assert (null (scan scanner line :start 4 :end 30)))
        (assert (null (scan scanner line :start 5))))
      #+sbcl (assert (< (- (sb-ext:get-bytes-consed) before) 65536)))))

(defun test-rebar-word-suffix-allocation ()
  ;; The repeated prose produces many false single-byte candidates.  Check
  ;; allocation for both a complete miss and a match near the end.
  (let* ((pattern (pg-are:compile-pattern "[A-Za-z]+ing" :capture nil))
         (filler "The fog rolled slowly over the quiet street of London. ")
         (suffix " running")
         (size (+ (* 20000 (length filler)) (length suffix)))
         (text (make-string size :element-type 'base-char :initial-element #\Space))
         (workspace (pg-are:make-workspace pattern size)))
    (loop for start from 0 below (- size (length suffix)) by (length filler)
          do (replace text filler :start1 start))
    (flet ((check (expected)
             (pg-are:match-p pattern text :workspace workspace)
             (let (#+sbcl (before (sb-ext:get-bytes-consed)))
               (dotimes (trial 8)
                 (assert (eq expected
                             (not (null (pg-are:match-p pattern text :workspace workspace))))))
               #+sbcl (assert (< (- (sb-ext:get-bytes-consed) before) 65536)))))
      (check nil)
      (replace text suffix :start1 (- size (length suffix)))
      (check t))))

(defun test-rebar-scan-allocation ()
  ;; Use a wide NFA that cannot take the pure-literal shortcut. Repeated
  ;; bounded scans must not copy the subject, even when it contains Unicode.
  (let* ((words '("Sherlock Holmes" "John Watson" "Inspector Lestrade"
                  "Professor Moriarty" "Mycroft Holmes" "Mrs Hudson" "Irene Adler"))
         (pattern (format nil "\\y(?:~{~A~^|~})\\y" words))
         (needle (first words))
         (width (length needle))
         (scanner (create-scanner pattern))
         (text (make-string 65536 :initial-element #\x))
         (start 4200)
         (end (+ start width)))
    (replace text needle :start1 start)
    (setf (char text 64000) #\λ)
    (assert (null (scan scanner text)))
    (assert (null (scan scanner text :start start :end (1- end))))
    (flet ((scan-bounded ()
             (multiple-value-bind (first last) (scan scanner text :start start :end end)
               (assert (eql first start))
               (assert (eql last end)))))
      (scan-bounded)
      (let (#+sbcl (before (sb-ext:get-bytes-consed)))
        (dotimes (trial 128) (scan-bounded))
        ;; Each fallback copy is modest here so exercise a larger slice below.
        #+sbcl (assert (< (- (sb-ext:get-bytes-consed) before) 65536))))
    (setf (char text end) #\Space)
    (let (#+sbcl (before (sb-ext:get-bytes-consed)))
      (dotimes (trial 32)
        (multiple-value-bind (first last) (scan scanner text :start start)
          (assert (eql first start))
          (assert (eql last end))))
      #+sbcl (assert (< (- (sb-ext:get-bytes-consed) before) 65536)))
    (let ((lookbehind (create-scanner (format nil "(?<=x)(?:~{~A~^|~})" words))))
      (assert (= start (scan lookbehind text)))
      (assert (null (scan lookbehind text :start start :end end))))))

(defun test-rebar-optimization-edge-cases ()
  ;; 1. Unbounded range-repeat {min,} matching at offset >= 1 (no fixnum overflow).
  (let ((sc (create-scanner "[a-z]{2,}")))
    (assert (equalp '(1 4 #() #()) (multiple-value-list (scan sc "!aaa"))))
    (assert (equalp '(1 4 #() #()) (multiple-value-list (scan sc "!aaa" :start 1)))))
  ;; 2. Direct-VM capture fallback when backtrack depth exceeds 32.
  (let* ((sc (create-scanner "([a-z]{1,40})([a-z])"))
         (s (make-string 40 :initial-element #\a)))
    (assert (equalp '(0 40 #(0 39) #(39 40)) (multiple-value-list (scan sc s)))))
  ;; 3. Lazy-until delimiter mismatches must not backtrack past non-matching atom.
  (assert (null (scan "^\\D*?5b$" "5a5b")))
  (assert (null (scan (format nil "^.*?~Cb$" #\Newline) (format nil "~Cb~Cb" #\Newline #\Newline))))
  (assert (null (scan (format nil "^.*?~Cab$" #\Newline) (format nil "~Ca~Cab" #\Newline #\Newline))))
  ;; 4. Nested/grouped opposite-preference quantifiers must preserve PostgreSQL ARE dissection.
  (assert (equalp '(0 3 #(0 2) #(2 3)) (multiple-value-list (scan "^([a-z]+?)?([a-z]+)$" "abc"))))
  (assert (equalp '(0 4 #(0 1) #(1 4)) (multiple-value-list (scan "^([a-z]+){1,2}?([a-z]+)$" "abcd"))))
  (assert (equalp '(0 3 #(0 1) #(1 3)) (multiple-value-list (scan "^((?:a+)+?)(a+)$" "aaa"))))
  (assert (equalp '(0 4 #(0) #(2)) (multiple-value-list (scan "^((?:[a-z]+?)[a-z]+)[a-z]+$" "abcd"))))
  (assert (equalp '(0 4 #(0 0 1 2) #(2 1 2 4)) (multiple-value-list (scan "^(([a-z]+?)([a-z]+))([a-z]+)$" "abcd"))))
  (assert (equalp '(0 6 #(0 4) #(4 6)) (multiple-value-list (scan "^(\\[[^\\]]*?\\][a-z]+)([a-z]+)$" "[x]abc"))))
  ;; 5. Wide NFA req-window must not break assertions or overlapping/adjacent REQ occurrences.
  (let ((sc (create-scanner "\\yNEEDLE(?:aa|bb){35}"))
        (s (concatenate 'string (make-string 260 :initial-element #\x) "NEEDLE"
                        (make-string 70 :initial-element #\a))))
    (assert (null (scan sc s))))
  (let ((sc (create-scanner "\\d*000(?:aa|bb|cc|dd|ee|ff|gg|hh|ii|jj|kk|ll|mm|nn|oo|pp|qq|rr|ss|tt|uu|vv)"))
        (s (concatenate 'string (make-string 250 :initial-element #\x) "00000aa")))
    (assert (equalp '(250 257 #() #()) (multiple-value-list (scan sc s)))))
  ;; 6. Branch-capture scanner on empty slice start == end with a nullable branch.
  (let ((sc (create-scanner (format nil "(a*)|(~A)" (make-string 64 :initial-element #\b)))))
    (assert (equalp '(0 0 #(0 nil) #(0 nil)) (multiple-value-list (scan sc ""))))
    (assert (equalp '(2 2 #(2 nil) #(2 nil)) (multiple-value-list (scan sc "xx" :start 2 :end 2)))))
  ;; 7. Wide-NFA multi-capture with non-capture-plan capture falls back eagerly and extracts accurately.
  (let* ((sc (create-scanner "(?:a|b){70}(a)(?:(c+)){0,2}"))
         (s (concatenate 'string (make-string 70 :initial-element #\a) "acc")))
    (assert (equalp '(0 73 #(70 71) #(71 73)) (multiple-value-list (scan sc s)))))
  ;; 8. Negative-delta rarest-pair literal find on base and wide strings > 64 chars.
  (let ((base (concatenate 'string (make-string 100 :initial-element #\a) "ezt!"))
        (wide (concatenate 'string (make-string 100 :initial-element #\a) "éa!" (string #\λ))))
    (assert (equalp '(100 103 #() #()) (multiple-value-list (scan "ezt" base))))
    (assert (equalp '(100 102 #() #()) (multiple-value-list (scan "éa" wide))))))

(defun test-short-record-plans ()
  (let* ((pattern (pg-are:compile-pattern "^[ ]*@[A-Za-z]+" :capture nil))
         (scratch (pg-are:make-workspace pattern 256)))
    (dolist (text '("@a" "  @abc" " x @abc" "  " "@"))
      (assert (eql (not (null (pg-are:match-p pattern text :workspace scratch)))
                   (not (null (member text '("@a" "  @abc") :test #'string=)))))))
  ;; A leading repeat can give back a character when its next atom consumes it.
  (assert (pg-are:match-p (pg-are:compile-pattern "^[ab]*ab") "aaab"))
  (assert (pg-are:match-p (pg-are:compile-pattern "^[ ]*(?:test)?done") "  testdone"))
  (assert (not (pg-are:match-p (pg-are:compile-pattern "^[ ]*(?:test)?done") "  tentdone")))
  (let ((scanner (create-scanner "^[ ]*(?:long )?name=([a-z]+),([^)]*)\\)")))
    (assert (equalp '(2 18 #(13 17) #(16 17))
                    (multiple-value-list (scan scanner "xx long name=abc,)tail" :start 2))))
    (assert (equalp '(0 8 #(5 7) #(6 7))
                    (multiple-value-list (scan scanner "name=a,)")))))
  (let ((pattern (pg-are:compile-pattern "(?:[Ff]'[^']*[{][^}]+})" :capture nil)))
    (assert (pg-are:match-p pattern "f'abc{test}"))
    (assert (not (pg-are:match-p pattern "f'abc{test"))))
  (let ((scanner (create-scanner "^([A-Z]+);([^;]+);([^;]*);([0-9]*);([YN]);([^;]*)$"
                                 :single-line-mode t)))
    (dolist (width '(1 18 19 20 21 49 50 51 84))
      (let* ((field (make-string width :element-type 'base-char :initial-element #\x))
             (text (concatenate 'simple-base-string "zzA;" field ";;12;Y;end"))
             (end (length text)))
        (assert (equalp (list 2 end
                              (vector 2 4 (+ width 5) (+ width 6) (+ width 9) (+ width 11))
                              (vector 3 (+ width 4) (+ width 5) (+ width 8) (+ width 10) end))
                        (multiple-value-list (scan scanner text :start 2))))
        (assert (null (scan scanner (concatenate 'simple-base-string text ";") :start 2)))
        (assert (null (scan scanner (concatenate 'simple-base-string "zzA;" field ";;12;YY;end")
                            :start 2)))))
    (assert (null (scan scanner "A;x;;１２;Y;abc")))
    (assert (equalp '(0 13 #(0 2 4 5 8 10) #(1 3 4 7 9 13))
                    (multiple-value-list (scan scanner "A;λ;;12;Y;end")))))
  (let* ((scanner (create-scanner "^(.*?ab)([ab]*)$" :single-line-mode t))
         (text (concatenate 'simple-base-string
                            (make-string 32 :element-type 'base-char :initial-element #\c)
                            "abab")))
    (assert (equalp '(0 34 #(0 34) #(34 34))
                    (multiple-value-list (scan scanner text :end 34))))))

(defun test-anchored-lazy-tail ()
  (let ((scanner (create-scanner "^(.*?) \\{([^}]+)\\}$" :single-line-mode t)))
    (assert (equalp '(0 18 #(0 14) #(12 17))
                    (multiple-value-list (scan scanner "x {old} rest {new}"))))
    (assert (equalp '(2 7 #(2 5) #(3 6))
                    (multiple-value-list (scan scanner "zzx {a}junk" :start 2 :end 7))))
    (assert (null (scan scanner "x {old} rest {}")))
    (assert (null (scan scanner "x {a}junk")))))

(defun test-vector-probe-edge-cases ()
  ;; Exercise fixed-prefix matching across 8-byte SWAR and 32-byte AVX2 word boundaries.
  (dolist (width '(4 8 9 15 16 17 24 31 32))
    (let* ((pat (format nil "^~A" (make-string width :initial-element #\a)))
           (compiled (pg-are:compile-pattern pat :capture nil))
           (good (concatenate 'simple-base-string
                              (make-string width :element-type 'base-char :initial-element #\a)
                              (make-string 32 :element-type 'base-char :initial-element #\b)))
           (bad (copy-seq good)))
      (setf (char bad (1- width)) #\b)
      (assert (pg-are:match-p compiled good))
      (assert (not (pg-are:match-p compiled bad)))))
  ;; Exercise fixed-range batching with hits in every lane 0..7 and at tail boundary.
  (let ((compiled (pg-are:compile-pattern "[a-z]{5}[0-9][a-z]{2}[0-9]" :capture nil)))
    (dolist (pad '(0 1 2 3 4 5 6 7 8 15 31 32 63 64))
      (let ((hit (concatenate 'simple-base-string
                              (make-string (+ 64 pad) :element-type 'base-char :initial-element #\!)
                              "abcde1fg2"
                              "!!!!")))
        (assert (pg-are:match-p compiled hit)))))
  ;; Exercise range-run probing for min-len < 8 and >= 8, mixed words, and ASCII folding.
  (dolist (spec '(("[a-z]{3,}" "!!!abc!!!" 3 6)
                  ("[a-z]{6,}" "12345678abcdefgh12" 8 16)
                  ("[a-z]{10,}" "1234567890abcdefghij12" 10 20)
                  ("[A-Za-z]{4,}" "12345678AbCd12345678" 8 12)))
    (destructuring-bind (pat text s e) spec
      (assert (equalp (list s e #() #())
                      (multiple-value-list (scan pat (coerce text 'simple-base-string)))))))
  ;; Exercise collect-char edge cases: empty, < 8, 8, 15, 16, 20, 31, 32, 33, limit=0/exact/overflow.
  (let ((collect pg-are::*are-vector-collect-char*))
    (when collect
      (let ((offsets (make-array 32 :element-type 'fixnum)))
        (assert (eql 0 (funcall collect (coerce "" 'simple-base-string) 0 0 (char-code #\;) offsets 0)))
        (assert (null (funcall collect (coerce ";" 'simple-base-string) 0 1 (char-code #\;) offsets 0)))
        (dolist (len '(1 7 8 9 15 16 20 31 32 33 64))
          (let ((s (make-string len :element-type 'base-char :initial-element #\a)))
            (setf (char s 0) #\;)
            (when (> len 1) (setf (char s (1- len)) #\;))
            (let ((expected (if (= len 1) 1 2)))
              (assert (eql expected (funcall collect s 0 len (char-code #\;) offsets expected)))
              (assert (= 0 (aref offsets 0)))
              (when (= expected 2) (assert (= (1- len) (aref offsets 1))))
              (assert (null (funcall collect s 0 len (char-code #\;) offsets (1- expected)))))))))))

(defun test-probe-char-sliced-tails ()
  (let ((probe pg-are::*are-vector-probe-char*)
        (collect pg-are::*are-vector-collect-char*))
    (dolist (width '(0 1 7 8 9 15 16 17 31 32 33 47 63 64 65))
      (let* ((start 3)
             (end (+ start width))
             (text (make-string (+ end 2) :element-type 'base-char :initial-element #\x))
             (code (char-code #\;)))
        (setf (char text (1- start)) #\; (char text end) #\;)
        (when probe
          (assert (null (funcall probe text start end code)))
          (loop for index from start below end
                do (setf (char text index) #\;)
                   (assert (eql index (funcall probe text start end code)))
                   (setf (char text index) #\x)))
        (when collect
          ;; Adjacent hits around the overlapping load must be reported once.
          (let ((offsets (make-array width :element-type 'fixnum)))
            (fill text #\; :start start :end end)
            (assert (eql width (funcall collect text start end code offsets width)))
            (loop for index from start below end
                  for offset across offsets
                  do (assert (= index offset)))))))))

(defun test-c-source-fast-paths ()
  (let ((pattern (pg-are:compile-pattern "(?:elog|ereport)\\([A-Z]+," :capture nil)))
    (dolist (text '("    elog(ERROR, \"boom\");"
                    "    if (foo(x)) ereport(WARNING, (errcode(1)));"
                    "    get(FOO) + ereport(WARNING, (errcode(1)));"))
      (dolist (pad '(0 8 31 32 127 128 255 256))
        (let ((subject (concatenate 'simple-base-string
                                    (make-string pad :element-type 'base-char :initial-element #\Space)
                                    text)))
          (assert (pg-are:match-p pattern subject)))))
    (dolist (text '("    if (foo(x) && bar(y)) return 0;"
                    "    get(FOO) + set(BAR);"
                    "    eog(ERROR, \"boom\");"
                    "    elog(lowercase, 42);"))
      (assert (not (pg-are:match-p pattern (coerce text 'simple-base-string))))))
  (let ((scanner (create-scanner "^[ ]*(?:static )?void ([A-Za-z_][A-Za-z_0-9]*)\\(([^()]*)\\)[ ]*[;{]"
                                 :single-line-mode t)))
    (assert (equalp '(0 23 #(12 16) #(15 21))
                    (multiple-value-list (scan scanner "static void foo(int x);"))))
    (assert (equalp '(2 13 #(7 11) #(10 11))
                    (multiple-value-list
                     (scan scanner (coerce "xxvoid foo();more" 'simple-base-string)
                           :start 2 :end 13))))
    (dolist (text '("static int foo(int x);"
                    "struct void_s { int x; };"
                    "volatile int v = 0;"))
      (assert (null (scan scanner (coerce text 'simple-base-string)))))))

(defun test-swar-sliced-fingerprints ()
  (when pg-are::*are-swar-probe-pair*
    (let ((text (make-string 86 :element-type 'base-char :initial-element #\x)))
      (loop for index from 4 below 80 by 7 do (setf (char text index) #\A))
      (setf (char text 80) #\! (char text 81) #\A)
      (assert (eql 81 (pg-are::are-seek-literal-pair
                       text 4 82 (char-code #\a) (char-code #\!) -1 t nil nil)))
      (assert (null (pg-are::are-seek-literal-pair
                     text 4 81 (char-code #\a) (char-code #\!) -1 t nil nil)))))
  (when pg-are::*are-swar-probe-teddy2*
    (let ((pattern (pg-are:compile-pattern "(?i)Amber|Brown|Clear|Dark" :capture nil)))
      (dolist (width '(16 17 31 32 63 64 127 128 255 256 271))
        (let ((text (make-string width :element-type 'base-char :initial-element #\x)))
          (replace text "BxCl" :start1 0)
          (assert (null (pg-are:match-p pattern text)))
          (replace text "dARk" :start1 (- width 4))
          (assert (pg-are:match-p pattern text)))))))

(defun run-rebar-tests ()
  (test-rebar-collation-and-escapes)
  (test-rebar-large-alternations)
  (test-rebar-word-suffix-allocation)
  (test-rebar-capture-workloads)
  (test-rebar-scan-allocation)
  (test-rebar-optimization-edge-cases)
  (test-short-record-plans)
  (test-anchored-lazy-tail)
  (test-vector-probe-edge-cases)
  (test-c-source-fast-paths)
  (test-probe-char-sliced-tails)
  (test-swar-sliced-fingerprints)
  t)
