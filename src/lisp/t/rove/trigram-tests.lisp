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
  (dolist (sql '("select similarity(null,'x')" "select similarity('x'::varchar,null::text)"))
    (let* ((raw (getf (first (getf (first (parse-statements sql)) :targets)) :expr))
           (expr (analyze-expr raw nil)))
      (rove:ok (eq :float4 (expr-type expr)))
      (rove:ok (eq +null+ (eval-expr expr nil))))))

(rove:deftest trigram-multibyte-compact-c-differential
    ;; C.UTF-8 reference values exercise compact_trigram separately. Under
    ;; LC_CTYPE=C these characters split words before compaction.
    (dolist (item '(("  é" #xe69b54) ("  猫" #x336c3f) (" 猫 " #x2c4429)
                    ("汉字中" #x2f4cde) ("élè" #xf3d46e) ("a猫b" #x286242)))
      (let ((text (first item)))
        (rove:ok (= (second item) (apply #'trigram-code (map 'list #'char-code text)))))))
