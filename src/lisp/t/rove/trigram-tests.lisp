;;;; pg_trgm's C-locale set semantics and packed token representation.
(in-package #:pg)

(defun trigram-test-word (seed width)
  (let ((alphabet "yYtT_3é !Z9猫λ?"))
    (coerce (loop repeat width
                  do (setf seed (mod (+ (* seed 1103515245) 12345) #x80000000))
                  collect (char alphabet (mod (ash seed -8) (length alphabet))))
            'string)))

(defun trigram-test-reference (input)
  "Use substrings of padded words, independently of the packed implementation."
  (let ((text (sql-lower-c input))
        (words nil))
    (flet ((letter (c) (find c "abcdefghijklmnopqrstuvwxyz0123456789")))
      (loop for start = (position-if #'letter text) then (position-if #'letter text :start end)
            while start
            for end = (or (position-if-not #'letter text :start start) (length text))
            for padded = (concatenate 'string "  " (subseq text start end) " ")
            do (loop for i from 0 to (- (length padded) 3)
                     do (pushnew (subseq padded i (+ i 3)) words :test #'equal))))
    words))

(cl-spec:defproperty trigram-similarity-matches-unique-words
    ((seed (range integer 1 65536)) (width (range integer 0 96)))
  (:about sql-similarity)
  (:trials (:normal 512))
  (let* ((a (trigram-test-word seed width))
         (b (trigram-test-word (logxor seed 42) (- 96 width)))
         (left (trigram-test-reference a))
         (right (trigram-test-reference b))
         (common (length (intersection left right :test #'equal)))
         (total (length (union left right :test #'equal)))
         (expected (if (zerop total) 0f0 (/ (float common 1f0) total))))
    (and (eql expected (sql-similarity a b))
         (eql expected (sql-similarity b a))
         (= (length left) (length (trigram-set a))))))

(rove:deftest trigram-scalar-c-differential
    (unit-check-property 'trigram-similarity-matches-unique-words
                         :seed 2501 :profile :normal :expected-trials 512)
  (loop for (left right score) in
        '(("" "" 0f0) ("---" "####---" 0f0) ("a" "aa" 0.25f0)
          ("wow" "WOWa " 0.5f0) ("aAaaa" "aaa" 1f0) ("wow" " WOW " 1f0)
          ("a😀b" "a b" 1f0) ("İßÉΩ" "É" 0f0) ("Été" "TE" 0.25f0)
          ("café" "cafe" 0.5f0) ("alpha_b" "alpha_b2" 0.7f0)
          ("postgres" "postgress" 0.72727275f0))
        do (rove:ok (eql score (sql-similarity left right))))
  (rove:ok (equalp (trigram-set "ab_ab") #(#x202061 #x206162 #x616220)))
  (rove:ok (eql 1f0 (sql-similarity "aaa" (make-string 65536 :initial-element #\A))))
  (loop for (sql expected) in '(("select similarity(null,'x')" :null)
                                ("select similarity('x'::varchar,null::text)" :null)
                                ("select similarity('wow','WOWa ')" 0.5f0))
        for raw = (getf (first (getf (first (parse-statements sql)) :targets)) :expr)
        for expr = (analyze-expr raw nil)
        do (rove:ok (eq :float4 (expr-type expr)))
           (rove:ok (eql (if (eq expected :null) +null+ expected) (eval-expr expr nil)))))

(rove:deftest trigram-multibyte-compact-c-differential
    ;; C.UTF-8 reference values exercise compact_trigram separately. Under
    ;; LC_CTYPE=C these characters split words before compaction.
    (dolist (item '(("  é" #xe69b54) ("  猫" #x336c3f) (" 猫 " #x2c4429)
                    ("汉字中" #x2f4cde) ("élè" #xf3d46e) ("a猫b" #x286242)))
      (let ((text (first item)))
        (rove:ok (= (second item) (apply #'trigram-code (map 'list #'char-code text)))))))

(rove:deftest trigram-percent-resolution
    (flet ((analyze (sql)
             (analyze-expr (getf (first (getf (first (parse-statements sql)) :targets)) :expr) nil)))
      (let ((expression (analyze "SELECT 'wow' % 'WOWa'")))
        (rove:ok (eq :bool (expr-type expression)))
        (rove:ok (not (immutable-literal-expression-p expression)))
        (rove:ok (eval-expr expression nil)))
      (dolist (sql '("SELECT $1 % $2" "SELECT $2 % $1"))
        (let ((*query-parameter-types* (vector nil nil)))
          (rove:ok (eq :bool (expr-type (analyze sql))))
          (rove:ok (equalp #(:text :text) *query-parameter-types*))))
      (let ((*query-parameter-types* (vector nil)))
        (rove:ok (eq :int4 (expr-type (analyze "SELECT 5 % $1"))))
        (rove:ok (equalp #(:int4) *query-parameter-types*)))))

(defun trigram-like-witness (seed width)
  "Construct a matching value for every generated pattern. Include an
uninterrupted interior literal so a missing extractor fails every trial."
  (let ((text (make-string-output-stream))
        (pattern (make-string-output-stream)))
    (dotimes (index width)
      (setf seed (mod (+ (* seed 1103515245) 12345) #x80000000))
      (when (= index (floor width 2))
        (write-string "aBcD" pattern)
        (write-string "aBcD" text))
      (let ((ch (char "Z_yX!%\\猫3aÉ " (mod (ash seed -8) 12))))
        (case (mod (ash seed -16) 8)
          (0 (write-char #\% pattern)
           (when (oddp seed) (write-string "_qY" text)))
          (1 (write-char #\_ pattern)
           (write-char ch text))
          (t (when (or (find ch "%_\\") (oddp seed)) (write-char #\\ pattern))
           (write-char ch pattern)
           (write-char ch text)))))
    (values (get-output-stream-string text) (get-output-stream-string pattern))))

(cl-spec:defproperty trigram-like-requirements-are-necessary
    ((seed (range integer 1 65536)) (width (range integer 1 56)))
  (:about trigram-set)
  (:trials (:normal 1024))
  (multiple-value-bind (text pattern) (trigram-like-witness seed width)
    (let ((required (trigram-set pattern t))
          (tokens (trigram-set text)))
      (and (sql-like-operator "~~" text pattern)
           (sql-like-operator "~~*" (sql-lower-c text) pattern)
           (>= (length required) 2)
           (every (lambda (term) (find term tokens)) required)))))

(rove:deftest trigram-wildcard-requirements
    (unit-check-property 'trigram-like-requirements-are-necessary
                         :seed 2503 :profile :normal :expected-trials 1024)
  (dolist (pattern '("" "%" "_" "%ab%" "_ab_" "%a" "%__%" "%猫%"))
    (rove:ok (zerop (length (trigram-set pattern t))) pattern))
  (dolist (example '(("a%bcd%" #(#x202061 #x626364))
                     ("%ab" #(#x616220))
                     ("a%" #(#x202061))
                     ("a_ab%" #(#x202061))
                     ("%_a!bc%" #(#x202062 #x206263))
                     ("%ABC_D%" #(#x616263))
                     ("%\\a\\b\\c%" #(#x616263))))
    (rove:ok (equalp (trigram-set (first example) t) (second example)) (first example)))
  (dolist (pattern '("A\\%b" "a\\_B" "a\\\\b" "a!B" "a猫b"))
    (rove:ok (equalp (trigram-set pattern t) (trigram-set "a b")) pattern))
  (rove:ok (null (trigram-set "abc\\" t))))
