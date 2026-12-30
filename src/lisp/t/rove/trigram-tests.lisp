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

(cl-spec:defproperty trigram-keys-keep-sorted-unique-codes
    ((seed (range integer 1 65536)) (width (range integer 0 192)))
  (:about sort-unique-trigrams)
  (:trials (:normal 512))
  (let* ((value (trigram-test-word seed width))
         (scratch (make-array +short-trigram-count+ :element-type '(unsigned-byte 32) :fill-pointer 0))
         (expected (sort (map 'list (lambda (word)
                                      (trigram-code (char-code (char word 0))
                                                    (char-code (char word 1))
                                                    (char-code (char word 2))))
                              (trigram-test-reference value)) #'<))
         (actual (trigram-set value nil scratch)))
    (and (eq (eq actual scratch) (< width +short-trigram-count+))
         (equalp actual (coerce expected 'vector))
         (eql (sql-similarity "sample" value) (sql-similarity "sample" value actual)))))

(rove:deftest trigram-scratch-covers-prefix-and-fallback
    (unit-check-property 'trigram-keys-keep-sorted-unique-codes
                         :seed 2804 :profile :normal :expected-trials 512)
  ;; Exercise the cutoff with the maximum possible count before deduplication.
  (loop for n from (1- +short-trigram-count+) to (1+ +short-trigram-count+)
        for text = (make-string (1- n) :initial-element #\a)
        do (rove:ok (equalp (trigram-set text) #(#x202061 #x206161 #x616120 #x616161)))
           (rove:ok (eql 1f0 (sql-similarity text "aaa")))))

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

(cl-spec:defproperty trigram-infix-span-matches-scalar
    ((seed (range integer 1 65536)) (width (range integer 0 96)))
  (:about make-like-infix-span-test)
  (:trials (:normal 512))
  (let* ((word (substitute #\X #\_ (trigram-test-word seed width)))
         (pattern (concatenate 'string "%" word "%")))
    (loop for fold in '(nil t)
          for operator = (if fold "~~*" "~~")
          for key = (like-infix-literal pattern fold)
          for test = (when key (make-like-infix-span-test key fold))
          always (and test
                      (loop for text in (list word (sql-lower-c word) (trigram-test-word (+ seed 5) width)
                                              (concatenate 'string "λ%" word "é!"))
                            for bytes = (string->bytes (concatenate 'string word "?" text "?" word))
                            for start = (1+ (length (string->bytes word)))
                            always (multiple-value-bind (found handled)
                                       (funcall (text-span-comparison-compare test) bytes start (- (length bytes) start))
                                     (and handled
                                          (eql found (sql-like-operator operator text pattern key))
                                          (eql found (sql-like-operator operator text pattern)))))))))

(rove:deftest trigram-infix-validates-heap-text
    (unit-check-property 'trigram-infix-span-matches-scalar :seed 2506 :profile :normal :expected-trials 512)
  (dolist (pattern '("%" "x%" "%x" "%x_%" "%x\\%%" "%x%y%"))
    (rove:ok (null (like-infix-literal pattern nil)) pattern))
  (let* ((compare (text-span-comparison-compare (make-like-infix-span-test "foo" t)))
         (bytes (string->bytes "aFoob")))
    (rove:ok (equal '(t t) (multiple-value-list (funcall compare bytes 0 5))))
    (setf (aref bytes 4) #xff)
    (rove:ok (null (nth-value 1 (funcall compare bytes 0 5))))))

(defun trigram-test-posting (tids)
  "Use the normal inline TID encoding without opening a relation."
  (let* ((token (index-key-buffer 1 nil))
         (item (gin-leaf-entry token tids nil)))
    (make-gin-posting-cursor :page item :position (+ 2 (length token)) :end (length item))))

(cl-spec:defproperty gin-posting-cutoff-matches-direct-count
    ((seed (range integer 1 65536)) (count (range integer 1 12))
                                    (percent (range integer 1 100)) (after (range integer 0 16)))
  (:about gin-next-tid)
  (:trials (:normal 1024))
  (let* ((threshold (/ percent 100d0))
         (minimum (trigram-minimum-matches count threshold))
         (counts (make-array 34 :initial-element 0))
         (postings
           (loop repeat count
                 for keys = (loop for i from 1 to 33
                                  do (setf seed (mod (+ (* seed 1103515245) 12345) #x80000000))
                                  when (or (= i 1) (logbitp 18 seed))
                                    collect i and do (incf (aref counts i)))
                 collect (trigram-test-posting keys)))
         (scan (make-gin-scan :cursors postings :minimum minimum :after after))
         (expected (loop for i from (1+ after) to 33
                         when (>= (/ (float (aref counts i) 1f0) (float count 1f0)) threshold)
                           collect i)))
    (unwind-protect
         (equal expected (loop repeat 34 for tid = (gin-next-tid scan) while tid collect tid))
      (gin-close-scan scan))))

(rove:deftest gin-trigram-posting-merge
    (unit-check-property 'gin-posting-cutoff-matches-direct-count
                         :seed 2504 :profile :normal :expected-trials 1024)
  (rove:ok (= 1 (trigram-minimum-matches 3 0.33333334d0)))
  (rove:ok (= 2 (trigram-minimum-matches 3 0.33333335d0)))
  (rove:ok (= 0 (trigram-minimum-matches 12 0d0)))
  (rove:ok (null (trigram-gin-query "%ab%" nil)))
  (rove:ok (null (trigram-gin-query "" t)))
  (rove:ok (null (trigram-gin-tokens +null+)))
  (let ((query (trigram-gin-query "abcabcabc" t)))
    (rove:ok (= 6 (length (gin-query-tokens query))))
    (rove:ok (= 2 (gin-query-minimum query))))
  (dolist (collation '(100 950 951))
    (dolist (type '(:text :varchar))
      (let ((column (make-pg-column :type type :collation-oid collation)))
        (rove:ok (= +gin-trigram-opclass+ (lossy-index-class :gin column "gin_trgm_ops")))
        (rove:ok (signals-sqlstate-p "42704" (lossy-index-class :gin column))))))
  (rove:ok (signals-sqlstate-p "0A000"
                               (lossy-index-class :gin (make-pg-column :type :text :collation-oid 962) "gin_trgm_ops"))))

(rove:deftest trigram-catalog-support-links
    (let* ((class (find +gin-trigram-opclass+ (sql-operator-class-rows)
                        :key (lambda (row) (svref row 0))))
           (family (find 16018 (sql-operator-family-rows)
                         :key (lambda (row) (svref row 0))))
           (amprocs (sql-access-method-procedure-rows))
           (routines (sql-native-procedure-rows nil)))
      (rove:ok (and class (= +sql-gin-access-method-oid+ (svref class 1))
                    (= 16018 (svref class 5)) (= (type-oid :text) (svref class 6))
                    (not (svref class 7))))
      (rove:ok (and family (= +sql-gin-access-method-oid+ (svref family 1))
                    (string= "gin_trgm_ops" (svref family 2))))
      (loop for (number procedure oid name) in
            '((1 351 nil nil)
              (2 16022 16022 "gin_extract_value_trgm")
              (3 16023 16023 "gin_extract_query_trgm")
              (4 16024 16024 "gin_trgm_consistent")
              (6 16025 16025 "gin_trgm_triconsistent"))
            for link = (find-if (lambda (row) (and (= 16018 (svref row 1))
                                                   (= procedure (svref row 5))))
                                amprocs)
            do (rove:ok (and link (= 16018 (svref link 1))
                             (= (type-oid :text) (svref link 2) (svref link 3))
                             (= number (svref link 4))))
               (when oid
                 (let ((routine (find oid routines :key (lambda (row) (svref row 0)))))
                   (rove:ok (and routine (string= name (svref routine 1))
                                 (= 11 (svref routine 2)))))))))
