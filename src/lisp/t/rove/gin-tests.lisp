;;;; GIN jsonb_ops extraction and query recheck requirements.

(in-package #:pg)

(defun gin-test-candidate-p (jsonb query)
  "Interpret a query against one token set, independently of posting storage."
  (let ((tokens (jsonb-gin-tokens jsonb)))
    (flet ((found (token) (member token tokens :test #'equalp)))
      (and query
           (ecase (gin-query-mode query)
             (:and (every #'found (gin-query-tokens query)))
             (:or (some #'found (gin-query-tokens query))))))))

(cl-spec:defproperty gin-jsonb-containment-keeps-numeric-witnesses
    ((n (range integer -50000 50000)) (scale (range integer 0 15))
                                      (width (range integer 1 158)))
  (:about jsonb-gin-tokens)
  (:trials (:normal 512))
  (let* ((key (make-string width :initial-element #\é))
         (value (make-sql-decimal (* n (expt 10 scale)) scale))
         (doc (make-sql-jsonb (list :object (cons key (vector n n :json-null)))))
         (needle (make-sql-jsonb (list :object (cons key (vector value)))))
         (query (jsonb-gin-query "@>" needle)))
    (and (sql-jsonb-contains-p doc needle)
         query (= 2 (length (gin-query-tokens query)))
         (= 3 (length (jsonb-gin-tokens doc)))
         (gin-test-candidate-p doc query))))

(rove:deftest gin-jsonb-candidate-completeness
    (unit-check-property 'gin-jsonb-containment-keeps-numeric-witnesses
                         :seed 1902 :profile :normal :expected-trials 512)
  (let ((docs (mapcar #'sql-jsonb-input
                      '("null" "false" "true" "0" "-0.00" "25" "25.000" "\"x\"" "\"X\""
                        "[]" "[null]" "{}" "[\"x\",\"x\",1]" "[[\"x\"],\"z\"]" "{\"x\":{}}"
                        "{\"x\":null}" "{\"y\":{\"x\":\"z\"}}" "{\"x\":[{\"x\":25.0}]}"
                        "{\"x\":[\"x\",\"X\"],\"wait\":false}" "{\"x\":[\"x\"]}"))))
    (dolist (right docs)
      (let ((query (jsonb-gin-query "@>" right)))
        (if (member (sql-jsonb-output right) '("[]" "{}") :test #'equal)
            (rove:ok (null query))
            (progn
              (rove:ok query)
              (dolist (left docs)
                (when (sql-jsonb-contains-p left right)
                  (rove:ok (gin-test-candidate-p left query))))))))
    (dolist (doc docs)
      (loop for key in '("x" "wait" "z" "y" "absent")
            when (sql-jsonb-exists-p doc key)
              do (rove:ok (gin-test-candidate-p doc (jsonb-gin-query "?" key))))
      (dolist (keys (list #() (vector +null+) (vector "x" +null+ "x") #("absent" "z") #("x" "wait")))
        (loop for op in '("?|" "?&") for all-p in '(nil t)
              for query = (jsonb-gin-query op keys)
              if (every (lambda (item) (eq item +null+)) keys)
                do (rove:ok (null query))
              else when (sql-jsonb-exists-keys-p doc keys all-p)
                     do (rove:ok (gin-test-candidate-p doc query)))))))

(rove:deftest gin-jsonb-typed-tokens-and-collisions
    (flet ((tokens (text) (jsonb-gin-tokens (sql-jsonb-input text))))
      (rove:ok (null (jsonb-gin-tokens +null+)))
      (rove:ok (equalp (tokens "null") '(#(2))))
      (rove:ok (equalp (tokens "\"x\"") (tokens "[\"x\",\"x\"]")))
      (rove:ok (equalp (tokens "{\"x\":\"x\"}") '(#(1 120) #(5 120))))
      (rove:ok (equalp (tokens "[false,true,0.0,0]") '(#(3 102) #(3 116) #(4 48))))
      (rove:ok (not (equalp (tokens "\"x\"") (tokens "\"X\""))))
      (rove:ok (null (jsonb-gin-query "@>" (sql-jsonb-input "{}"))))
      (rove:ok (null (jsonb-gin-query "@>" (sql-jsonb-input "[]"))))
      (rove:ok (null (jsonb-gin-query "?&" (vector +null+))))
      (rove:ok (null (jsonb-gin-query "?|" #())))
      (rove:ok (null (jsonb-gin-query "?" +null+)))
      (rove:ok (eq :or (gin-query-mode (jsonb-gin-query "?|" #("x" "y")))))
      (rove:ok (eq :and (gin-query-mode (jsonb-gin-query "?&" #("x" "y")))))
      (rove:ok (not (gin-test-candidate-p (sql-jsonb-input "[\"x\"]")
                                          (jsonb-gin-query "?&" #("x" "y"))))))
  (let* ((prefix (make-string 128 :initial-element #\x))
         (left (concatenate 'string prefix "125467"))
         (right (concatenate 'string prefix "156173"))
         (doc (make-sql-jsonb (vector left)))
         (query (jsonb-gin-query "?" right)))
    ;; These two distinct strings collide under PostgreSQL's hash_any.
    (rove:ok (= (postgres-hash-octets (string->bytes left))
                (postgres-hash-octets (string->bytes right)) 1485417715))
    (rove:ok (not (sql-jsonb-exists-p doc right)))
    (rove:ok (and query (gin-test-candidate-p doc query)))
    (rove:ok (= 126 (length (jsonb-gin-text-token 1 (subseq prefix 0 125)))))
    (rove:ok (= 5 (length (jsonb-gin-text-token 1 (make-string 63 :initial-element #\é))))))
  (let ((nested (sql-jsonb-input "{\"y\":{\"x\":1}}")))
    (rove:ok (gin-test-candidate-p nested (jsonb-gin-query "?" "x")))
    (rove:ok (not (sql-jsonb-exists-p nested "x")))))
