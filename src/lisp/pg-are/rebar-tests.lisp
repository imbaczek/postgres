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
    (let ((before (sb-ext:get-bytes-consed)))
      (dotimes (trial 4096)
        (assert (null (scan scanner line :start 4 :end 30)))
        (assert (null (scan scanner line :start 5))))
      (assert (< (- (sb-ext:get-bytes-consed) before) 65536)))))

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
      (let ((before (sb-ext:get-bytes-consed)))
        (dotimes (trial 128) (scan-bounded))
        ;; Each fallback copy is modest here so exercise a larger slice below.
        (assert (< (- (sb-ext:get-bytes-consed) before) 65536))))
    (setf (char text end) #\Space)
    (let ((before (sb-ext:get-bytes-consed)))
      (dotimes (trial 32)
        (multiple-value-bind (first last) (scan scanner text :start start)
          (assert (eql first start))
          (assert (eql last end))))
      (assert (< (- (sb-ext:get-bytes-consed) before) 65536)))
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

(defun run-rebar-tests ()
  (test-rebar-collation-and-escapes)
  (test-rebar-large-alternations)
  (test-rebar-capture-workloads)
  (test-rebar-scan-allocation)
  (test-rebar-optimization-edge-cases)
  t)
