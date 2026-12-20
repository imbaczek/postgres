(in-package #:pg-interop-tests)

(deftest initial-copy-scalar-expressions
    (dolist (case '(("SELECT CASE WHEN true THEN 7 ELSE 1/0 END" 7)
                    ("SELECT CASE WHEN NULL THEN 1 WHEN true THEN 2 ELSE 3 END" 2)
                    ("SELECT CASE WHEN false THEN 1 END" :sql-null)
                    ("SELECT CASE WHEN true THEN NULL ELSE 3 END" :sql-null)
                    ("SELECT 32767::int2 + 0::int2" 32767)
                    ("SELECT (-32768)::int2" -32768)
                    ("SELECT 2::int2 IN (1,2,3)" t)
                    ("SELECT 'b' = ANY(ARRAY['a','b'])" t)
                    ("SELECT 'b' = ANY(ARRAY['a',NULL])" :sql-null)
                    ("SELECT 'b' = ANY(ARRAY[]::text[])" nil)
                    ("SELECT NULL = ANY(ARRAY[]::text[])" nil)
                    ("SELECT 'b' = ANY(NULL::text[])" :sql-null)
                    ("SELECT array_length(ARRAY['a',NULL],1)" 2)
                    ("SELECT array_length(ARRAY[]::text[],1)" :sql-null)
                    ("SELECT array_length(ARRAY['a'],2)" :sql-null)))
      (ok (equalp (second case) (scalar-sql-value (first case))) (first case)))
  (dolist (case '(("SELECT 32768::int2" "22003")
                  ("SELECT 32767::int2 + 1::int2" "22003")
                  ("SELECT CASE WHEN 1 THEN 2 END" "42804")
                  ("SELECT ARRAY[]" "42P18")
                  ("SELECT 2::int2 = ANY(ARRAY['2'])" "42883")))
    (ok (equal (second case) (sqlstate-of (scalar-sql-value (first case)))) (first case))))

(deftest native-tablesync-catalog-expressions
    (call-with-publication-srf-fixture
     (lambda (database)
       (declare (ignore database))
       (ok (equalp '(#(201 :sql-null))
                   (derived-query-rows
                    "SELECT gpt.relid, CASE WHEN array_length(gpt.attrs,1)=c.relnatts THEN NULL ELSE gpt.attrs END FROM pg_get_publication_tables(ARRAY['p'],201) gpt, pg_class c WHERE c.oid=gpt.relid")))
       (ok (equalp '(#(1 "id" 23 :sql-null nil) #(2 "label" 1043 :sql-null nil))
                   (derived-query-rows
                    "SELECT a.attnum,a.attname,a.atttypid,a.attnum=ANY(i.indkey),a.attgenerated!='' FROM pg_catalog.pg_attribute a LEFT JOIN pg_catalog.pg_index i ON i.indexrelid=pg_get_replica_identity_index(201) WHERE a.attnum>0::pg_catalog.int2 AND NOT a.attisdropped AND a.attrelid=201 ORDER BY a.attnum")))
       (ok (null (derived-query-rows
                  "SELECT gpt.relid FROM pg_get_publication_tables(ARRAY['missing'],201) gpt")))
       (ok (equalp '(#(:sql-null))
                   (derived-query-rows
                    "SELECT DISTINCT pg_get_expr(gpt.qual,gpt.relid) FROM pg_get_publication_tables(ARRAY['p'],201) gpt"))))))

(deftest copy-text-output-escaping
    ;; Compare the escaping table in C copyto.c CopyAttributeOutText.
    (flet ((encode (text)
             (let ((output (pg::make-payload)))
               (pg::copy-text-field text output)
               output))
           (octets (codes)
             (make-array (length codes) :element-type '(unsigned-byte 8)
                                        :initial-contents codes)))
      (ok (equalp (pg::string->bytes "\\N") (encode nil)))
      (ok (equalp (pg::string->bytes "\\\\N") (encode "\\N")))
      (ok (equalp (pg::string->bytes "\\b\\t\\n\\v\\f\\r\\\\")
                  (encode (coerce (mapcar #'code-char '(8 9 10 11 12 13 92)) 'string))))
      (ok (equalp (pg::string->bytes "żółw") (encode "żółw")))
      (ok (equalp (octets '(104 255 128)) (encode (octets '(104 255 128)))))
      (ok (equalp (octets '(255 92 116 128 92 92 92 110))
                  (encode (octets '(255 9 128 92 10)))))
      (ok (equalp (octets '(255 128 9 92 78 10))
                  (pg::copy-text-row (vector (octets '(255 128)) pg::+null+)
                                     (list (list :type :text) (list :type :text)) (pg::make-payload))))
      (ok (equal "22021" (sqlstate-of (encode (string (code-char 0))))))
      (ok (equal "22021" (sqlstate-of (encode (octets '(255 0 128))))))))

(cl-spec:defproperty copy-row-reuse-preserves-text
    ((number (range integer -9223372036854775808 9223372036854775807))
     (size (range integer 0 128)))
  (:about pg::copy-text-row)
  (:trials (:normal 100))
  (let* ((output (pg::make-payload))
         (targets '((:type :int8) (:type :varchar)))
         (text (coerce (loop for index below size collect (char "aλ🙂é" (mod index 4))) 'string)))
    (loop for field in (list text (coerce (mapcar #'code-char '(8 9 10 11 12 13 92)) 'string)
                             (format nil "~a~c\\" text #\Tab) text "")
          for row = (vector number field)
          for reference = (pg::make-payload)
          always (progn
                   (pg::copy-text-field (pg::value->text number :int8) reference)
                   (pg::payload-push-byte reference 9)
                   (pg::copy-text-field field reference)
                   (pg::payload-push-byte reference 10)
                   (and (equalp reference (pg::copy-text-row row targets output))
                        (equalp reference (pg::copy-text-row (vector number (pg::string->bytes field))
                                                             targets output)))))))

(deftest copy-text-row-reuse
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'copy-row-reuse-preserves-text :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data)))
  (let ((output (pg::make-payload)) (targets '((:type :text))))
    (pg::copy-text-row (vector "first row") targets output)
    (ok (equal "22021" (sqlstate-of (pg::copy-text-row (vector (string (code-char 0))) targets output))))
    (ok (equalp #(92 78 10) (pg::copy-text-row (vector pg::+null+) targets output)))))
