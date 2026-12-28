;;;; PostgreSQL-generated JsonbContainer payload fixtures.
(in-package #:pg)

(defun jsonb-test-unhex (text)
  (let ((bytes (make-array (/ (length text) 2) :element-type '(unsigned-byte 8))))
    (dotimes (i (length bytes) bytes)
      (setf (aref bytes i) (parse-integer text :start (* 2 i) :end (+ (* 2 i) 2) :radix 16)))))

(rove:deftest test-jsonb-binary-postgresql-fixtures
    (dolist (fixture '(("null" "01000050000000c0")
                       ("true" "01000050000000b0")
                       ("1.23" "010000500a0000902800000000810100fc08")
                       ("\"abc\"" "0100005003000080616263")
                       ("[]" "00000040")
                       ("{}" "00000020")
                       ("[\"x\",1.23,false,null]"
                        "04000040010000800d0000100000002000000040780000002800000000810100fc08")
                       ("{\"b\":[1,2],\"aa\":{\"q\":true}}"
                        "0200002001000080020000001d0000500d000050626161000200004008000090080000102000000000800100200000000080020001000020010000800000003071")))
      (let* ((value (sql-jsonb-input (first fixture)))
             (expected (jsonb-test-unhex (second fixture)))
             (encoded (sql-jsonb-to-octets value)))
        (rove:ok (equalp expected encoded))
        (rove:ok (string= (sql-jsonb-output value)
                          (sql-jsonb-output (sql-jsonb-from-octets expected)))))))

(rove:deftest test-jsonb-concat-storage-spill-and-logical
    (dolist (fixture '(("{\"z\":0,\"a\":{\"x\":1},\"é\":null}"
                        "{\"a\":{\"y\":2.00},\"é\":\"雪\"}"
                        "{\"a\": {\"y\": 2.00}, \"z\": 0, \"é\": \"雪\"}"
                        "{\"a\": {\"x\": 1}, \"z\": 0, \"é\": null}"
                        "{\"a\": {\"y\": 2.00}, \"é\": \"雪\"}")
                       ("[null,\"雪\",1.20]" "{\"a\":false}"
                        "[null, \"雪\", 1.20, {\"a\": false}]"
                        "[null, \"雪\", 1.20]" "{\"a\": false}")
                       ("null" "1.00" "[null, 1.00]" "null" "1.00")))
      (destructuring-bind (left-text right-text expected left-expected right-expected) fixture
        (let* ((left (sql-jsonb-input left-text))
               (right (sql-jsonb-input right-text))
               (value (sql-jsonb-concat left right))
               (stored (sql-jsonb-from-octets (sql-jsonb-to-octets value)))
               (spill (with-output-to-string (out) (query-spill-write-value out value)))
               (spilled (let ((*read-eval* nil)) (query-spill-decode (read-from-string spill))))
               (event (logical-test-change :insert 7 701 :new-values (vector 1 2 value))))
          (setf (getf (third (logical-change-columns event)) :type) :jsonb
                (getf (third (logical-change-columns event)) :typmod) -1)
          (let* ((encoded (logical-encode-change event))
                 (streamed (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
                 (decoded (logical-decode-change encoded)))
            (logical-encode-change event
                                   (lambda (part)
                                     (if (integerp part) (vector-push-extend part streamed)
                                         (loop for byte across part do (vector-push-extend byte streamed)))))
            (rove:ok (equalp encoded streamed))
            (dolist (actual (list value stored spilled (aref (logical-change-new-values decoded) 2)))
              (rove:ok (string= expected (sql-jsonb-output actual)) expected))
            (let* ((directory (merge-pathnames
                               (format nil "pg-jsonb-spill-~d-~d/" (sb-posix:getpid) (random 1000000))
                               (uiop:temporary-directory)))
                   (*query-temp-directory* directory))
              (ensure-directories-exist directory)
              (unwind-protect
                   (with-query-temp-files
                     (with-query-temp-output (pathname out)
                       (query-spill-write-record out value)
                       (finish-output out)
                       (with-query-temp-input (in pathname)
                         (rove:ok (string= expected (sql-jsonb-output (query-spill-read-record in)))))))
                (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))
            (rove:ok (string= left-expected (sql-jsonb-output left)))
            (rove:ok (string= right-expected (sql-jsonb-output right))))))))

(rove:deftest test-jsonb-binary-corrupt-framing
    (dolist (hex '("" "00000000" "01000050000000d0" "0100004001000080"
                   "01000050010000b0" "0100004001000090ff"
                   "010000500100008000" "0100005001000080ff"))
      (rove:ok (handler-case
                   (progn (sql-jsonb-from-octets (jsonb-test-unhex hex)) nil)
                 (error () t)))))

(rove:deftest test-jsonb-binary-offset-stride
    (let* ((json (format nil "[~{~a~^,~}]" (loop for i below 40 collect i)))
           (value (sql-jsonb-input json))
           (bytes (sql-jsonb-to-octets value)))
      ;; These entries match jsonb_agg(generate_series(0,39)) in PostgreSQL.
      (rove:ok (= (page-u32 bytes 4) #x90000006))
      (rove:ok (= (page-u32 bytes (+ 4 (* 32 4))) #x90000108))
      (rove:ok (string= (sql-jsonb-output value)
                        (sql-jsonb-output (sql-jsonb-from-octets bytes))))
      ;; Readers accept offset entries at other indices too.
      (page-set-u32 bytes 8 #x90000010)
      (rove:ok (string= (sql-jsonb-output value)
                        (sql-jsonb-output (sql-jsonb-from-octets bytes))))))

(rove:deftest test-jsonb-binary-depth-limit
    (let ((value :json-null))
      (dotimes (i 512) (setf value (vector value)))
      (let ((bytes (sql-jsonb-to-octets (make-sql-jsonb value))))
        (rove:ok (sql-jsonb-p (sql-jsonb-from-octets bytes))))
      (setf value (vector value))
      (let ((bytes (sql-jsonb-to-octets (make-sql-jsonb value))))
        (rove:ok (handler-case (progn (sql-jsonb-from-octets bytes) nil)
                   (error () t))))))

(cl-spec:defproperty jsonb-span-agrees-with-tree
    ((n (range integer -50000 50000)) (scale (range integer 0 15))
                                      (offset (range integer 0 7)) (size (range integer 0 130)))
  (:about make-jsonb-span-test)
  (:trials (:normal 512))
  (let* ((key (make-string size :initial-element #\é))
         (number (make-sql-decimal (* n (expt 10 scale)) scale))
         (doc (make-sql-jsonb (list :object (cons key (vector n n (vector :json-null) :json-true)))))
         (payload (sql-jsonb-to-octets doc))
         (limit (+ offset (length payload)))
         (page (make-array (+ limit 5) :element-type '(unsigned-byte 8) :initial-element 255)))
    (replace page payload :start1 offset)
    (flet ((same (op rhs)
             (let ((test (make-jsonb-span-test op rhs)))
               (and test (eq (not (null (sql-jsonb-predicate op doc rhs)))
                             (not (null (funcall test page offset limit))))))))
      (and (zerop (sql-jsonb-compare doc (sql-jsonb-from-octets page offset limit)))
           (same "?" key)
           (same "?|" (vector "untouched" key))
           (same "?&" (vector key +null+ key))
           (same "?&" (vector key "missing"))
           (loop for array in (list (vector number) (vector (1+ n)) (vector :json-true)
                                    (vector :json-null) (vector (vector :json-null)))
                 always (same "@>" (make-sql-jsonb (list :object (cons key array)))))))))

(rove:deftest jsonb-span-rechecks-structure-and-scalar-roots
    (unit-check-property 'jsonb-span-agrees-with-tree :seed 1907 :profile :normal :expected-trials 512)
  (let ((docs (mapcar #'sql-jsonb-input
                      '("null" "false" "true" "0" "0.00" "25" "25.000" "\"x\"" "\"X\"" "\"雪\""
                        "[]" "[null]" "{}" "[\"x\",\"x\",1]" "[[\"x\"],\"z\"]" "{\"x\":{}}"
                        "{\"x\":null}" "{\"y\":{\"x\":\"z\"}}" "{\"x\":[{\"x\":25.0}]}"))))
    (loop for left in docs
          for bytes = (sql-jsonb-to-octets left)
          do (flet ((agrees (op right)
                      (let ((test (make-jsonb-span-test op right)))
                        (and test (eq (not (null (funcall test bytes 0 (length bytes))))
                                      (not (null (sql-jsonb-predicate op left right))))))))
               (rove:ok (agrees "?" "x"))
               (rove:ok (agrees "?" "雪"))
               (rove:ok (agrees "?|" (vector +null+ "x" "雪")))
               (rove:ok (agrees "?|" #()))
               (rove:ok (agrees "?&" (vector +null+ "x" "x")))
               (rove:ok (agrees "?&" #()))
               (rove:ok (loop for right in docs
                              always (or (not (make-jsonb-span-test "@>" right)) (agrees "@>" right)))))))
  (rove:ok (null (make-jsonb-span-test "@>" (sql-jsonb-input "{\"x\":[1,2]}"))))
  (rove:ok (null (make-jsonb-span-test "?&" (make-array 80 :initial-element "x")))))

(rove:deftest jsonb-span-validates-unmatched-fields
    (let ((test (make-jsonb-span-test "?" "a")))
      (flet ((rejects (bytes)
               (handler-case
                   (progn (funcall test bytes 0 (length bytes)) nil)
                 (pg-error (e) (string= "XX001" (pg-error-sqlstate e))))))
        (let ((bytes (sql-jsonb-to-octets (sql-jsonb-input "{\"a\":true,\"b\":[1]}"))))
          (rove:ok (funcall test bytes 0 (length bytes)))
          (page-set-u16 bytes (- (length bytes) 2) 10000)
          (rove:ok (rejects bytes)))
        (let ((bytes (sql-jsonb-to-octets (sql-jsonb-input "{\"a\":true,\"b\":\"ok\"}"))))
          (dolist (byte '(0 255))
            (setf (aref bytes (1- (length bytes))) byte)
            (rove:ok (rejects bytes)))
          (setf (aref bytes (1- (length bytes))) (char-code #\k)
                (aref bytes 21) (char-code #\a))
          (rove:ok (rejects bytes))))))

(rove:deftest jsonb-span-integer-groups
    (loop for n in '(0 1 -9999 10000 -10001 100000000 1000000000000
                     -1000000020010 9999999999999999 -10000000000000000)
          for number = (sql-numeric-to-packed-octets n)
          for result = (jsonb-packed-number number 0 (length number))
          do (rove:ok (zerop (sql-numeric-compare result n)))
             (rove:ok (equalp number (sql-numeric-to-packed-octets result)))
             (when (>= (length number) 8)
               (page-set-u16 number (- (length number) 2) 10000)
               (rove:ok (signals-sqlstate-p "XX001" (jsonb-packed-number number 0 (length number)))))))
