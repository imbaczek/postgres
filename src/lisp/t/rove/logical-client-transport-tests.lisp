;;;; logical-client-transport-tests.lisp -- COPY, DataRow, and bounded client transport.

(in-package #:pg)

(rove:deftest test-empty-copy-row-description-validation
    (let ((columns (list (make-pg-client-column :name "b" :type-oid 17)))
          (*logical-copy-binary-bytea* t))
      (rove:ok (handler-case (progn (logical-copy-validate-description columns nil) nil) (error () t)))
      (rove:ok (handler-case (progn (logical-copy-validate-description columns (list (make-pg-client-column :name "b" :type-oid 17))) nil) (error () t)))
      (rove:ok (not (handler-case (progn (logical-copy-validate-description columns (list (make-pg-client-column :name "b" :type-oid 17 :format 1))) nil) (error () t))))))

(rove:deftest test-empty-copy-validates-returned-description
    (let ((old (symbol-function 'pg-client-query))
          (columns (list (make-pg-client-column :name "b" :type-oid 17)))
          (*logical-copy-binary-bytea* t))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg-client-query)
                   (lambda (client query &key on-row-with-owner field-budget)
                     (declare (ignore client query on-row-with-owner field-budget))
                     (values nil (list (make-pg-client-column :name "b" :type-oid 17)))))
             (rove:ok
              (handler-case
                  (progn (logical-copy-source-table nil nil "t"
                                                    (lambda (source target table)
                                                      (declare (ignore source target table))
                                                      columns))
                         nil)
                (error () t))))
        (setf (symbol-function 'pg-client-query) old))))

(rove:deftest copied-client-metadata-keeps-the-wire-contract
    (let* ((column (make-pg-client-column :name "body" :type-oid 17 :format 1))
           (copy (copy-pg-client-column column))
           (query (make-pg-client-select-query "SELECT body FROM t" '(1)))
           (options (make-logical-subscription-options :binary-copy-p t))
           (second (copy-logical-subscription-options options)))
      (setf (pg-client-column-format column) 0
            (logical-subscription-options-binary-copy-p options) nil)
      (rove:ok (= 1 (pg-client-column-format copy)))
      (rove:ok (logical-subscription-options-binary-copy-p second))
      (rove:ok (not (logical-subscription-options-binary-bytea-p second)))
      (dolist (q (list query (make-pg-client-select-query "SELECT 1" nil)))
        (let ((duplicate (copy-pg-client-bound-query q)))
          (rove:ok (pg-client-bound-query-describe-p duplicate))
          (rove:ok (equal (pg-client-bound-query-result-formats q)
                          (pg-client-bound-query-result-formats duplicate)))))))

(cl-spec:defproperty client-row-formats-and-ownership
    ((width (range integer 1 32)) (rotation (range integer 0 3)))
  (:about pg-client-read-data-row)
  (:trials (:normal 64))
  (let ((payload (make-payload)) (columns nil))
    (payload-push-u16 payload width)
    (dotimes (i width)
      (let ((kind (mod (+ i rotation) 4)))
        (push (if (= kind 1)
                  (make-pg-client-column :type-oid 17 :format 1)
                  (make-pg-client-column :type-oid 25))
              columns)
        (payload-push payload (ecase kind
                                (0 #(0 0 0 2 206 187))
                                (1 #(0 0 0 3 0 128 255))
                                (2 #(255 255 255 255))
                                (3 #(0 0 0 0))))))
    (let ((row (pg-client-read-data-row payload (nreverse columns))))
      (fill payload 0)
      (and (= width (length row))
           (loop for i from 0 for value across row
                 always (ecase (mod (+ i rotation) 4)
                          (0 (equal value "λ"))
                          (1 (equalp (logical-binary-bytea-data value) #(0 128 255)))
                          (2 (null value))
                          (3 (equal value ""))))))))

(rove:deftest client-data-and-description-frame-boundaries
    (unit-check-property 'client-row-formats-and-ownership)
  (let* ((description (coerce #(0 1 98 0 0 0 0 4 0 2 0 0 0 17 255 255 255 255 255 255 0 1)
                              '(simple-array (unsigned-byte 8) (*))))
         (columns (pg-client-read-column-description description))
         (row #(0 1 0 0 0 1 254)))
    (rove:ok (= -1 (pg-client-column-typmod (first columns))))
    (rove:ok (equalp #(254) (logical-binary-bytea-data (aref (pg-client-read-data-row row columns) 0))))
    (loop for end below (length description)
          do (rove:ok (rove:signals (pg-client-read-column-description (subseq description 0 end))
                                    'simple-error)))
    (loop for end below (length row)
          do (rove:ok (rove:signals (pg-client-read-data-row (subseq row 0 end) columns)
                                    'simple-error)))
    (dolist (bad '(#(0 1 255 255 255 254) #(0 0) #(0 1 0 0 0 1 254 0)))
      (rove:ok (rove:signals (pg-client-read-data-row bad columns) 'simple-error)))
    (rove:ok (rove:signals (pg-client-read-column-description (concatenate '(vector (unsigned-byte 8)) description #(0)))
                           'simple-error))))

(rove:deftest test-client-mixed-binary-bytea-datarow
    (let* ((path (merge-pathnames (format nil "pg-client-binary-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory)))
           (columns (list (make-pg-client-column :name "i" :type-oid 23)
                          (make-pg-client-column :name "b" :type-oid 17 :format 1)
                          (make-pg-client-column :name "t" :type-oid 25)))
           (owner (make-logical-wire-field-owner)) (*logical-wire-field-spill-threshold* 2))
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (write-message out #\D #(0 3 0 0 0 2 52 50 0 0 0 3 0 128 255 255 255 255 255)))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (multiple-value-bind (type row decoded) (pg-client-streamed-query-frame (make-pg-client :stream in) columns owner)
                 (rove:ok (and (char= type #\D) decoded (string= (aref row 0) "42") (null (aref row 2))))
                 (let ((value (aref row 1)) (actual (make-payload)))
                   (rove:ok (logical-wire-binary-field-p (logical-binary-bytea-data value)))
                   (logical-binary-bytea-visit value (lambda (part) (payload-push actual part)))
                   (rove:ok (equalp actual #(0 128 255)))))))
        (close-logical-wire-field-owner owner)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-select-streamed-datarow-preflight-and-partial-failure
    (let* ((path (merge-pathnames (format nil "pg-select-fault-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (original (symbol-function 'select-row-field-writer))
           (original-write (symbol-function 'select-row-utf8-write))
           (stream nil))
      (unwind-protect
           (progn
             (setf stream (open path :direction :output :element-type '(unsigned-byte 8)
                                     :if-exists :supersede))
             (setf (symbol-function 'select-row-field-writer)
                   (lambda (value type)
                     (if (eq type :bad) (error "late preflight error")
                         (funcall original value type))))
             (rove:ok (handler-case
                          (progn (send-select-data-row stream #(1 2) '((:type :int4) (:type :bad))) nil)
                        (error () t)))
             (rove:ok (and (open-stream-p stream) (zerop (file-position stream))))
             (setf (symbol-function 'select-row-field-writer)
                   (lambda (value type)
                     (declare (ignore value type))
                     (let ((calls 0))
                       (lambda (out) (incf calls)
                         (write-string (if (= calls 1) "abc" "xyz") out)))))
             (setf (symbol-function 'select-row-utf8-write)
                   (lambda (writer sink &optional (limit #x7fffffff))
                     (funcall original-write writer
                              (and sink (lambda (bytes) (funcall sink bytes) (force-output stream)))
                              limit)))
             (rove:ok (handler-case
                          (progn (send-select-data-row stream #(1) '((:type :int4))) nil)
                        (error (condition) (search "changed during output" (princ-to-string condition)))))
             (rove:ok (not (open-stream-p stream)))
             (when (probe-file path)
               (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
                 (rove:ok (< (file-length in) 14)))))
        (setf (symbol-function 'select-row-field-writer) original
              (symbol-function 'select-row-utf8-write) original-write)
        (when (and stream (open-stream-p stream)) (close stream :abort t))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-select-datarow-rejects-signed-frame-overflow
    (let* ((path (merge-pathnames (format nil "pg-row-limit-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (original (symbol-function 'select-row-utf8-write)))
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                     :if-exists :supersede)
             (setf (symbol-function 'select-row-utf8-write)
                   (lambda (&rest args) (declare (ignore args)) (values #x40000000 0)))
             (rove:ok (handler-case
                          (progn (send-select-data-row out #(nil nil) '((:type :jsonb) (:type :jsonb))) nil)
                        (error (condition) (search "frame too large" (princ-to-string condition)))))
             (rove:ok (and (open-stream-p out) (zerop (file-position out)))))
        (setf (symbol-function 'select-row-utf8-write) original)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-select-datarow-growing-field-closes-before-overrun
    (let* ((path (merge-pathnames (format nil "pg-row-overrun-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (original (symbol-function 'select-row-field-writer))
           (original-write (symbol-function 'select-row-utf8-write))
           (stream nil))
      (unwind-protect
           (progn
             (setf stream (open path :direction :output :element-type '(unsigned-byte 8)
                                     :if-exists :supersede))
             (setf (symbol-function 'select-row-field-writer)
                   (lambda (value type)
                     (declare (ignore value type))
                     (let ((calls 0))
                       (lambda (out)
                         (incf calls)
                         (write-string (if (= calls 1) "abc" (make-string 5000 :initial-element #\x)) out)))))
             (setf (symbol-function 'select-row-utf8-write)
                   (lambda (writer sink &optional (limit #x7fffffff))
                     (when sink (force-output stream))
                     (funcall original-write writer
                              (and sink (lambda (bytes) (funcall sink bytes) (force-output stream)))
                              limit)))
             (rove:ok (handler-case
                          (progn (send-select-data-row stream #(1) '((:type :int4))) nil)
                        (error () t)))
             (rove:ok (not (open-stream-p stream)))
             (when (probe-file path)
               (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
                 (rove:ok (< (file-length in) 14)))))
        (setf (symbol-function 'select-row-field-writer) original
              (symbol-function 'select-row-utf8-write) original-write)
        (when (and stream (open-stream-p stream)) (close stream :abort t))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-client-streamed-query-frame
    (let* ((path (merge-pathnames (format nil "pg-query-frame-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (query (concatenate 'string (make-string 4095 :initial-element #\a) "🙂ż'\\"))
           (encoded (string->bytes query))
           (expected (make-payload)))
      (unwind-protect
           (progn
             (payload-push-byte expected (char-code #\Q))
             (payload-push expected (u32-to-bytes (+ 5 (length encoded))))
             (payload-push expected encoded)
             (payload-push-byte expected 0)
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (pg-client-send-query (make-pg-client :stream stream) query))
             (with-open-file (stream path :element-type '(unsigned-byte 8))
               (let ((actual (make-array (file-length stream) :element-type '(unsigned-byte 8))))
                 (rove:ok (= (read-sequence actual stream) (length actual)))
                 (rove:ok (equalp actual expected)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-client-query-plan-frame-and-preflight
    (let* ((path (merge-pathnames (format nil "pg-plan-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (value (concatenate 'string (make-string 4095 :initial-element #\a) "🙂'\\"))
           (expected (format nil "SELECT ~a" (logical-sql-literal value)))
           (plan (make-pg-client-query-plan
                  :writer (lambda (stream) (write-string "SELECT " stream)
                            (logical-write-value-literal stream 25 value)))))
      (unwind-protect
           (progn
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (let ((client (make-pg-client :stream stream)))
                 (rove:ok (handler-case
                              (progn (pg-client-send-query-plan
                                      client (make-pg-client-query-plan
                                              :writer (lambda (out) (write-char (code-char 0) out)))) nil)
                            (error () t)))
                 (rove:ok (and (open-stream-p stream) (zerop (file-position stream))))
                 (pg-client-send-query-plan client plan)))
             (with-open-file (stream path :element-type '(unsigned-byte 8))
               (multiple-value-bind (type length payload) (read-message-frame stream)
                 (declare (ignore length))
                 (rove:ok (= type (char-code #\Q)))
                 (rove:ok (equalp payload (concatenate '(vector (unsigned-byte 8))
                                                       (string->bytes expected) #(0)))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-client-query-plan-partial-frame-closes-client
    (let ((path (merge-pathnames (format nil "pg-plan-fail-~d-~d" (sb-posix:getpid) (random 1000000))
                                 (uiop:temporary-directory))))
      (unwind-protect
           (dolist (short '(t nil))
             (let ((pass 0)
                   (stream (open path :direction :output :element-type '(unsigned-byte 8)
                                      :if-exists :supersede :if-does-not-exist :create)))
               (unwind-protect
                    (progn
                      (rove:ok (handler-case
                                   (progn
                                     (pg-client-send-query-plan
                                      (make-pg-client :stream stream)
                                      (make-pg-client-query-plan
                                       :writer (lambda (out)
                                                 (incf pass)
                                                 (write-string (if (= pass 1) "abc"
                                                                   (if short "ab" "abcd")) out))))
                                     nil)
                                 (error () t)))
                      (rove:ok (not (open-stream-p stream))))
                 (when (open-stream-p stream) (close stream :abort t)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-client-query-plan-rejects-late-invalid-before-header
    (let ((path (merge-pathnames (format nil "pg-plan-invalid-~d-~d" (sb-posix:getpid) (random 1000000))
                                 (uiop:temporary-directory))))
      (unwind-protect
           (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                        :if-exists :supersede :if-does-not-exist :create)
             (let ((client (make-pg-client :stream stream)))
               (dolist (type '(23 999999))
                 (rove:ok (handler-case
                              (progn
                                (pg-client-send-query-plan
                                 client (make-pg-client-query-plan
                                         :writer (lambda (out)
                                                   (write-string "SELECT 'valid', " out)
                                                   (logical-write-value-literal out type "bad"))))
                                nil)
                            (error () t)))
                 (rove:ok (and (open-stream-p stream) (zerop (file-position stream)))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest subscriber-sql-uses-every-supported-field-type
    (dolist (type +logical-replication-types+)
      (let* ((oid (pgoutput-type-oid type))
             (integer-p (member type '(:int2 :int4 :int8)))
             (value (if integer-p "-42" "v'λ"))
             (row (vector value))
             (column (make-pgoutput-column :name "v" :type-oid oid))
             (relation (make-pgoutput-relation :name "t" :columns (list column)))
             (query (logical-bound-query (lambda (out) (logical-write-insert out relation row)))))
        (rove:ok (string= (if integer-p "INSERT INTO t (v) VALUES (-42)"
                              "INSERT INTO t (v) VALUES ('v''λ')")
                          (with-output-to-string (out) (logical-write-insert out relation row))))
        (rove:ok (string= "INSERT INTO t (v) VALUES ($1)" (pg-client-bound-query-sql query)))
        (destructuring-bind ((actual . writer)) (pg-client-bound-query-parameters query)
          (rove:ok (= actual oid))
          (rove:ok (string= value (with-output-to-string (out) (funcall writer out)))))))
  (let ((key (make-pgoutput-column :name "i" :type-oid 23 :key-p t))
        (other (make-pgoutput-column :name "b" :type-oid 25))
        (tail (make-pgoutput-column :name "k" :type-oid 25 :key-p t)))
    (let ((relation (make-pgoutput-relation :name "t" :columns (list key other tail))))
      (rove:ok (string= "DELETE FROM t WHERE i = 3 AND k IS NULL"
                        (with-output-to-string (out)
                          (logical-write-delete out relation #("3" "unused" nil)))))
      (rove:ok (rove:signals (logical-bound-query
                              (lambda (out)
                                (logical-write-update out relation nil #("3" "v" :unchanged-toast))))
                             'simple-error))
      (rove:ok (rove:signals (with-output-to-string (out)
                               (logical-write-copy-insert out "t" (list key) #("3" "4")))
                             'simple-error)))))

(rove:deftest test-streamed-row-sql-identity-and-quoting
    (let* ((id (make-pgoutput-column :name "id" :type-oid 25 :key-p t))
           (n (make-pgoutput-column :name "n" :type-oid 23))
           (body (make-pgoutput-column :name "body" :type-oid 17))
           (relation (make-pgoutput-relation :name "t" :columns (list id n body)))
           (old (vector "a'\\🙂" "1" nil))
           (new (vector :unchanged-toast "-2" "\\x00ff"))
           (insert (vector "a'\\🙂" "1" "\\x00ff")))
      (rove:ok (string= "INSERT INTO t (id, n, body) VALUES ('a''\\🙂', 1, '\\x00ff')"
                        (with-output-to-string (out) (logical-write-insert out relation insert))))
      (rove:ok (string= "UPDATE t SET n = -2, body = '\\x00ff' WHERE id = 'a''\\🙂'"
                        (with-output-to-string (out) (logical-write-update out relation old new))))
      (rove:ok (string= "DELETE FROM t WHERE id = 'a''\\🙂'"
                        (with-output-to-string (out) (logical-write-delete out relation old))))
      (let ((null-old (vector nil "1" nil))
            (all-unchanged (vector :unchanged-toast :unchanged-toast :unchanged-toast)))
        (setf (pgoutput-column-type-oid n) 25)
        (rove:ok (logical-validate-pgoutput-tuple relation all-unchanged t))
        (rove:ok (string= "UPDATE t SET id = id WHERE id IS NULL"
                          (with-output-to-string (out)
                            (logical-write-update out relation null-old all-unchanged)))))))

(rove:deftest admission-field-lengths-match-bind-payloads
    (dolist (entry (list (list :int4 23 -42)
                         (list :text 25 "ž🙂'\\")
                         (list :bytea 17 (make-array 4 :element-type '(unsigned-byte 8)
                                                       :initial-contents '(0 39 128 255)))
                         (list :json 114 "{\"a\":\"'ž\"}")
                         (list :jsonb 3802 (sql-jsonb-input "{\"b\":\"'🙂\",\"a\":1}"))))
      (destructuring-bind (type oid value) entry
        (let* ((text (pgoutput-value-text value type))
               (size (logical-admission-measure-value value type))
               (writer (logical-parameter-writer oid text)))
          (rove:ok (= size (length (string->bytes text)) (pg-client-bound-parameter-write writer nil)))
          (when (eq type :bytea)
            (let* ((*pgoutput-binary-bytea* t)
                   (binary (logical-parameter-writer oid (make-logical-binary-bytea :data value))))
              (rove:ok (= (length value) (logical-admission-measure-value value type)
                          (pg-client-bound-parameter-write binary nil))))))))
  (let ((text (make-string 4097 :initial-element #\x)))
    (setf (char text 4096) (code-char 0))
    (rove:ok (rove:signals (logical-admission-measure-value text :text) 'simple-error))))

(rove:deftest admission-checks-cancellation-before-each-text-block
    (let* ((*backend* (make-backend))
           (text (make-string 8193 :initial-element #\x))
           (original (symbol-function 'check-for-interrupts))
           (polls 0))
      (setf (char text 8192) (code-char 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'check-for-interrupts)
                   (lambda ()
                     (when (= 2 (incf polls))
                       (setf (backend-cancel-pending *backend*) t))
                     (funcall original)))
             (rove:ok (signals-sqlstate-p "57014" (logical-admission-measure-value text :text)))
             (rove:ok (= 2 polls)))
        (setf (symbol-function 'check-for-interrupts) original))
      (rove:ok (rove:signals (logical-admission-measure-value text :text) 'simple-error))))

(rove:deftest test-large-row-admission-validates-identity-and-copy
    (let* ((old (vector 1 9 "old'🙂"))
           (new (vector 2 10 "new'ž"))
           (insert (logical-test-change :insert 1 10 :new-values new))
           (update (logical-test-change :update 1 10 :old-values old :new-values new))
           (delete (logical-test-change :delete 1 10 :old-values old)))
      (rove:ok (not (handler-case
                        (progn (logical-validate-large-row-change insert new) nil)
                      (error () t))))
      (rove:ok (not (handler-case
                        (progn (logical-validate-large-row-change update new) nil)
                      (error () t))))
      (rove:ok (not (handler-case
                        (progn (logical-validate-large-row-change delete nil) nil)
                      (error () t))))
      (setf (logical-change-key-attnums update) nil)
      (rove:ok (handler-case
                   (progn (logical-validate-large-row-change update new) nil)
                 (error () t)))))

(rove:deftest admission-preserves-null-empty-and-unchanged-fields
    (let ((columns (logical-test-columns)))
      (rove:ok (equalp #(1 nil 0)
                       (logical-admission-row columns (vector 7 +null+ ""))))
      (rove:ok (equalp #(1 2 :unchanged-toast)
                       (logical-admission-row columns (vector 7 11 +logical-unchanged-toast+))))
      (rove:ok (rove:signals (logical-admission-row columns #(7)) 'simple-error))
      (let ((relation (make-pgoutput-relation
                       :name "t" :columns (list (make-pgoutput-column :name "v" :type-oid 25)))))
        (flet ((size (field)
                 (logical-admission-bound-query-size
                  (lambda (out) (logical-write-insert out relation (vector field))))))
          (rove:ok (= (size nil) 12))
          (rove:ok (= (size 0) 16))))))

(rove:deftest test-large-row-admission-update-new-key-predicate
    (let* ((columns (logical-test-columns))
           (subscriber-columns
             (mapcar (lambda (column)
                       (make-pgoutput-column :name (getf column :name)
                                             :type-oid (pgoutput-type-oid (getf column :type))
                                             :key-p (= (getf column :attnum) 1)))
                     columns))
           (relation (make-pgoutput-relation :name "logical_rows" :columns subscriber-columns))
           (proxy (logical-admission-row columns (vector 2 10 "quoted'")))
           (value (vector "2" "10" "quoted'")))
      ;; The new key appears twice, once in SET and again in WHERE.
      (let ((query (logical-bound-query (lambda (out) (logical-write-update out relation nil value)))))
        (rove:ok (string= (pg-client-bound-query-sql query)
                          "UPDATE logical_rows SET id = $1, amount = $2, label = $3 WHERE id = $4"))
        (rove:ok (equal '(23 20 1043 23) (mapcar #'car (pg-client-bound-query-parameters query))))
        (rove:ok (= (+ 12 (* 4 4) 1 2 7 1)
                    (logical-admission-bound-query-size
                     (lambda (out) (logical-write-update out relation nil proxy))))))))

(rove:deftest admission-rejects-one-too-many-parameters
    (flet ((measure (count)
             (logical-admission-bound-query-size
              (lambda (out)
                (loop repeat count do (logical-write-value-literal out 25 0))))))
      (rove:ok (= (+ 12 (* 4 #xffff)) (measure #xffff)))
      (rove:ok (rove:signals (measure #x10000) 'logical-transport-frame-overflow))))

(rove:deftest test-large-row-admission-bind-boundary
    (dolist (*pgoutput-binary-bytea* '(nil t))
      (let ((at-limit (- +max-query-message-size+ (if *pgoutput-binary-bytea* 18 16))))
        (flet ((measure (bytes)
                 (logical-admission-bound-query-size
                  (lambda (out) (logical-write-value-literal out 17 bytes)))))
          (rove:ok (= +max-query-message-size+ (measure at-limit)))
          (rove:ok (rove:signals (measure (1+ at-limit)) 'logical-transport-frame-overflow))))))

(rove:deftest test-large-row-admission-matches-bind-wire-lengths
    (let* ((columns (logical-test-columns))
           (subscriber-columns
             (mapcar (lambda (column)
                       (make-pgoutput-column :name (getf column :name)
                                             :type-oid (pgoutput-type-oid (getf column :type))
                                             :key-p (= (getf column :attnum) 1)))
                     columns))
           (relation (make-pgoutput-relation :name "t" :columns subscriber-columns))
           (client-columns (mapcar (lambda (column)
                                     (make-pg-client-column :name (pgoutput-column-name column)
                                                            :type-oid (pgoutput-column-type-oid column)))
                                   subscriber-columns))
           (proxy (logical-admission-row columns (vector 7 2 "🙂'x")))
           (text (vector "7" "2" "🙂'x"))
           (old-proxy (logical-admission-row columns (vector 6 +null+ +null+)))
           (old-text (vector "6" nil nil))
           (null-key-proxy (logical-admission-row columns (vector +null+ +null+ +null+)))
           (null-key-text (vector nil nil nil))
           (unchanged-proxy (logical-admission-row columns (vector 7 +null+ +logical-unchanged-toast+)))
           (unchanged-text (vector "7" nil :unchanged-toast))
           (cases (list (list (lambda (s) (logical-write-insert s relation proxy))
                              (lambda (s) (logical-write-insert s relation text)))
                        (list (lambda (s) (logical-write-update s relation old-proxy proxy))
                              (lambda (s) (logical-write-update s relation old-text text)))
                        (list (lambda (s) (logical-write-update s relation nil proxy))
                              (lambda (s) (logical-write-update s relation nil text)))
                        (list (lambda (s) (logical-write-delete s relation old-proxy))
                              (lambda (s) (logical-write-delete s relation old-text)))
                        (list (lambda (s) (logical-write-update s relation null-key-proxy unchanged-proxy))
                              (lambda (s) (logical-write-update s relation null-key-text unchanged-text)))
                        (list (lambda (s) (logical-write-copy-insert s "t" client-columns proxy))
                              (lambda (s) (logical-write-copy-insert s "t" client-columns text)))))
           (path (merge-pathnames (format nil "pg-admission-bind-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory))))
      (unwind-protect
           (dolist (case cases)
             (let ((expected (logical-admission-bound-query-size (first case)))
                   (query (logical-bound-query (second case))))
               (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                         :if-exists :supersede)
                 (pg-client-send-bound-query (make-pg-client :stream out) query))
               (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
                 (multiple-value-bind (type length payload) (read-message-frame in)
                   (declare (ignore length payload))
                   (rove:ok (= type (char-code #\P))))
                 (multiple-value-bind (type length payload) (read-message-frame in)
                   (declare (ignore payload))
                   (rove:ok (= type (char-code #\B)))
                   (rove:ok (= expected (bytes-to-u32 length 0)))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-bytea-hex-binary-bind-prerequisite
    (let* ((prefix (concatenate 'string (string (code-char 92)) "x"))
           (hex (concatenate 'string prefix "0080fF"))
           (bytes (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
      (rove:ok (logical-write-bytea-hex-binary hex (lambda (part) (loop for byte across part do (vector-push-extend byte bytes)))))
      (rove:ok (equalp bytes #(0 128 255)))
      (rove:ok (logical-write-bytea-hex-binary prefix nil))
      (rove:ok (not (logical-write-bytea-hex-binary (concatenate 'string prefix "0") nil)))
      (rove:ok (not (logical-write-bytea-hex-binary (concatenate 'string prefix "0z") nil)))
      (rove:ok (not (logical-write-bytea-hex-binary "ordinary escape" nil)))
      (let* ((large (concatenate 'string prefix (make-string 262144 :initial-element #\0)))
             (query (logical-bound-query (lambda (stream) (logical-write-value-literal stream 17 large)))))
        (rove:ok (pg-client-binary-parameter-p (cdar (pg-client-bound-query-parameters query))))
        (multiple-value-bind (size checksum) (pg-client-bound-parameter-write (cdar (pg-client-bound-query-parameters query)) nil)
          (declare (ignore checksum))
          (rove:ok (= size 131072)))
        (setf (char large (1- (length large))) #\z)
        (let ((fallback (logical-bound-query (lambda (stream) (logical-write-value-literal stream 17 large)))))
          (rove:ok (functionp (cdar (pg-client-bound-query-parameters fallback))))))))

(rove:deftest test-binary-bytea-bind-wire-and-apply
    (let* ((*backend* (make-backend)) (*extended-query-state* (make-extended-query-state))
                                      (path (merge-pathnames (format nil "pg-bytea-bind-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory)))
                                      (output (merge-pathnames (format nil "pg-bytea-resp-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory)))
                                      (query (make-pg-client-bound-query
                                              :sql "insert into t values ($1,$2)"
                                              :parameters (list (cons 23 (lambda (out) (write-string "42" out)))
                                                                (cons 17 (make-pg-client-binary-parameter
                                                                          :writer (lambda (sink) (funcall sink #(0 128 255)))))))))
      (unwind-protect
           (progn
             (setf (gethash "" (extended-query-state-statements *extended-query-state*))
                   (make-extended-statement :types #(23 17)))
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (pg-client-send-bound-query (make-pg-client :stream out) query))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (read-message-frame in)
               (multiple-value-bind (type length payload) (read-message-frame in)
                 (rove:ok (= (bytes-to-u32 length 0) 29))
                 (rove:ok (= type (char-code #\B)))
                 (let ((operation (call-with-parsed-extended-frame #\B payload #'copy-list)))
                   (rove:ok (equal (fourth operation) '(0 1)))
                   (with-open-file (out output :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
                     (extended-apply-operation out operation payload))
                   (let ((values (extended-portal-values (gethash "" (extended-query-state-portals *extended-query-state*)))))
                     (rove:ok (= (aref values 0) 42))
                     (rove:ok (equalp (aref values 1) #(0 128 255))))))))
        (when (probe-file path) (delete-file path))
        (when (probe-file output) (delete-file output)))))

(rove:deftest test-spilled-bytea-binary-bind-integrity
    (let* ((input (merge-pathnames (format nil "pg-binary-src-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory)))
           (target (merge-pathnames (format nil "pg-binary-target-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory)))
           (owner (make-logical-wire-field-owner))
           (value (concatenate 'string (string (code-char 92)) "x" (make-string 262144 :initial-element #\a)))
           (field nil))
      (unwind-protect
           (progn
             (with-open-file (out input :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (write-sequence (string->bytes value) out))
             (with-open-file (in input :element-type '(unsigned-byte 8))
               (setf field (logical-wire-field-capture owner (make-logical-wire-cursor :stream in :remaining (length value)) (length value))))
             (let* ((query (logical-bound-query (lambda (out) (logical-write-value-literal out 17 field))))
                    (parameter (cdar (pg-client-bound-query-parameters query)))
                    (writer (pg-client-binary-parameter-writer parameter))
                    (calls 0) (mutated nil))
               (rove:ok (pg-client-binary-parameter-p parameter))
               (multiple-value-bind (size crc) (pg-client-bound-parameter-write parameter nil)
                 (declare (ignore crc))
                 (rove:ok (= size 131072)))
               (setf (pg-client-binary-parameter-writer parameter)
                     (lambda (sink)
                       (incf calls)
                       (funcall writer (lambda (part)
                                         (when (and (= calls 2) (not mutated))
                                           (let* ((scratch (logical-wire-field-owner-stream owner))
                                                  (saved (file-position scratch)))
                                             (setf mutated t)
                                             (file-position scratch (1- (length value)))
                                             (write-byte (char-code #\b) scratch)
                                             (finish-output scratch)
                                             (file-position scratch saved)))
                                         (funcall sink part)))))
               (let* ((out (open target :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede))
                      (client (make-pg-client :stream out)))
                 (unwind-protect
                      (progn
                        (rove:ok (handler-case (progn (pg-client-send-bound-query client query) nil) (error () t)))
                        (rove:ok (= calls 2))
                        (rove:ok (not (open-stream-p out))))
                   (when (open-stream-p out) (close out))))))
        (close-logical-wire-field-owner owner)
        (when (probe-file input) (delete-file input))
        (when (probe-file target) (delete-file target)))))

(rove:deftest test-bound-query-preflight-rejects-before-parse
    (let ((path (merge-pathnames (format nil "pg-bound-preflight-~d-~d"
                                         (sb-posix:getpid) (random 1000000))
                                 (uiop:temporary-directory))))
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
             (let ((client (make-pg-client :stream out)))
               (dolist (query (list (make-pg-client-bound-query :sql (concatenate 'string "x" (string (code-char 0)))
                                                                :parameters nil)
                                    (make-pg-client-bound-query :sql "x" :parameters (list (cons -1 #'identity)))
                                    (make-pg-client-bound-query :sql "x"
                                                                :parameters (list (cons 25 (lambda (stream)
                                                                                             (write-char (code-char 0) stream)))))))
                 (rove:ok (handler-case (progn (pg-client-send-bound-query client query) nil)
                            (error () t)))
                 (rove:ok (and (open-stream-p out) (zerop (file-position out)))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-large-row-admission-checks-full-unchanged-copy-row
    (let* ((original (symbol-function 'logical-admission-measure-value))
           (new (vector 1 2 +logical-unchanged-toast+))
           (full (vector 1 2 "oversized"))
           (change (logical-test-change :update 1 10 :old-values (vector 1 +null+ +null+)
                                                     :new-values new)))
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-admission-measure-value)
                   (lambda (value type)
                     (if (and (stringp value) (string= value "oversized"))
                         +max-query-message-size+
                         (funcall original value type))))
             (rove:ok (handler-case (progn (logical-validate-large-row-change change full) nil)
                        (logical-transport-frame-overflow (c) (search "initial copy" (princ-to-string c))))))
        (setf (symbol-function 'logical-admission-measure-value) original))))

(rove:deftest test-large-row-admission-failure-poisons-spool-before-append
    (let ((spool (make-logical-spool))
          (change (logical-test-change :insert 1 10 :new-values (vector 1 2 "small"))))
      (unwind-protect
           (progn
             (rove:ok (handler-case
                          (progn (logical-spool-append-change
                                  spool change 100000
                                  :after-measure (lambda (size) (declare (ignore size))
                                                   (error "admission rejected")))
                                 nil)
                        (error () t)))
             (rove:ok (zerop (logical-spool-count spool)))
             (rove:ok (logical-spool-failed-p spool))
             (rove:ok (null (logical-spool-stream spool))))
        (close-logical-spool spool))))

(rove:deftest test-small-marker-update-admission-failure-poisons-spool
    (let* ((*backend* (make-backend :xid 42))
           (*logical-capture-xid-modes* (make-hash-table :test #'eql))
           (*catalog* (make-catalog))
           (database (make-database :name "postgres" :oid 42))
           (pointer (make-heap-external-varlena :raw-size (* 80 1024 1024)
                                                :external-info 5000 :value-id 1 :relation-id 7 :id-width 4))
           (table (make-pg-class :oid 10 :name "t" :toast (make-pg-toast :oid 7)
                                 :columns (vector (make-pg-column :name "id" :type :int4 :attnum 1 :typmod -1)
                                                  (make-pg-column :name "payload" :type :text :attnum 2 :typmod -1))))
           (old-identity (symbol-function 'logical-table-replica-identity))
           (old-validator (symbol-function 'logical-validate-large-row-change))
           (resolved 0) (validated 0))
      (setf (gethash 42 *logical-capture-xid-modes*) :capture-written
            (gethash "postgres" (catalog-databases *catalog*)) database
            (backend-database *backend*) "postgres")
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-table-replica-identity)
                   (lambda (table) (declare (ignore table)) '(1))
                   (symbol-function 'logical-validate-large-row-change)
                   (lambda (change full) (declare (ignore change full))
                     (incf validated) (error "admission rejected")))
             (rove:ok (handler-case
                          (progn (logical-note-row-change
                                  :update table :old-values (vector 1 pointer)
                                  :new-values (vector 1 pointer) :toast-reuse (vector nil pointer)
                                  :full-new-values (lambda () (incf resolved) (vector 1 "full"))) nil)
                        (error (condition) (rove:ok (search "admission rejected" (princ-to-string condition))) t)))
             (rove:ok (= resolved 1))
             (rove:ok (= validated 1))
             (rove:ok (and (logical-spool-failed-p (backend-logical-spool *backend*))
                           (zerop (logical-spool-count (backend-logical-spool *backend*))))))
        (setf (symbol-function 'logical-table-replica-identity) old-identity
              (symbol-function 'logical-validate-large-row-change) old-validator)
        (when (backend-logical-spool *backend*) (close-logical-spool (backend-logical-spool *backend*))))))

(rove:deftest test-small-array-event-overlarge-transport-rejected
    (let* ((*backend* (make-backend :xid 42))
           (*logical-capture-xid-modes* (make-hash-table :test #'eql))
           (*catalog* (make-catalog))
           (database (make-database :name "postgres" :oid 42))
           (table (make-pg-class :oid 10 :name "t"
                                 :columns (vector (make-pg-column :name "id" :type :int4 :attnum 1 :typmod -1)
                                                  (make-pg-column :name "a" :type :jsonb-array :attnum 2 :typmod -1))))
           (array (make-sql-array :element-type-id :jsonb :elements (vector (sql-jsonb-input "1"))
                                  :dimensions '(1) :lower-bounds '(1)))
           (old-identity (symbol-function 'logical-table-replica-identity))
           (old-measure (symbol-function 'logical-admission-measure-value))
           (measured 0))
      (setf (gethash 42 *logical-capture-xid-modes*) :capture-written
            (gethash "postgres" (catalog-databases *catalog*)) database
            (backend-database *backend*) "postgres")
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-table-replica-identity)
                   (lambda (table) (declare (ignore table)) '(1))
                   (symbol-function 'logical-admission-measure-value)
                   (lambda (value type)
                     (if (eq type :jsonb-array)
                         (progn (incf measured)
                                (1+ +max-query-message-size+))
                         (funcall old-measure value type))))
             (rove:ok (handler-case
                          (progn (logical-note-row-change :insert table :new-values (vector 1 array)) nil)
                        (logical-transport-frame-overflow () t)))
             (rove:ok (plusp measured))
             (rove:ok (and (logical-spool-failed-p (backend-logical-spool *backend*))
                           (zerop (logical-spool-count (backend-logical-spool *backend*))))))
        (setf (symbol-function 'logical-table-replica-identity) old-identity
              (symbol-function 'logical-admission-measure-value) old-measure)
        (when (backend-logical-spool *backend*) (close-logical-spool (backend-logical-spool *backend*))))))

(rove:deftest test-client-streamed-query-failure-closes-connection
    (uiop:with-temporary-file (:stream stream :direction :io :element-type '(unsigned-byte 8))
      (let ((client (make-pg-client :stream stream)) (pass 0))
        (rove:ok (rove:signals (pg-client-send-query client (string (code-char 0))) 'simple-error))
        (rove:ok (and (open-stream-p stream) (zerop (file-position stream))))
        (flet ((writer (out)
                 (write-string "SELECT 1" out)
                 (when (= 2 (incf pass)) (throw 'stopped (file-position stream)))))
          (rove:ok (eql 5 (catch 'stopped
                            (pg-client-send-query-plan client (make-pg-client-query-plan :writer #'writer))))))
        (rove:ok (not (open-stream-p stream))))))

(rove:deftest client-block-writer-validates-after-each-sink-call
    (let ((text (make-string 8192 :initial-element #\x))
          (calls 0))
      (flet ((receive (bytes)
               (incf calls)
               (rove:ok (= (length bytes) 4096))
               (setf (char text 5000) (code-char 0))))
        (rove:ok (handler-case (progn (pg-client-bound-field-write
                                       (lambda (out) (write-string text out)) #'receive) nil)
                   (simple-error (condition) (search "null byte" (princ-to-string condition)))))
        (rove:ok (= 1 calls)))))

(rove:deftest test-logical-copy-frame-counts-sql-escaping
    (let* ((columns (list (make-pg-client-column :name "body" :type-oid 25)))
           (row (vector (make-string 8192 :initial-element #\a)))
           (padding (make-string 4096 :element-type 'base-char :initial-element #\Space))
           (pad 0)
           (plan (make-pg-client-query-plan
                  :writer (lambda (out)
                            (multiple-value-bind (whole rest) (floor pad (length padding))
                              (loop repeat whole do (write-string padding out))
                              (write-string padding out :end rest))
                            (logical-write-copy-insert out "t" columns row))))
           (limit (- +max-query-message-size+ 5)))
      ;; Only doubling the apostrophe overflows this frame.
      (setf pad (- limit (pg-client-query-plan-size plan)))
      (rove:ok (= limit (pg-client-query-plan-size plan)))
      (setf (char (aref row 0) 4095) #\')
      (rove:ok (handler-case (progn (pg-client-query-plan-size plan) nil)
                 (simple-error (condition) (search "message length" (princ-to-string condition)))))))

(rove:deftest test-streamed-copy-sql-text-and-utf8-size
    (let* ((columns (list (make-pg-client-column :name "id" :type-oid 23)
                          (make-pg-client-column :name "body" :type-oid 25)
                          (make-pg-client-column :name "bin" :type-oid 17)
                          (make-pg-client-column :name "doc" :type-oid 3802)))
           (row (vector "-42" "🙂'\\" "\\x00ff" nil))
           (writer (lambda (stream) (logical-write-copy-insert stream "t" columns row)))
           (plan (make-pg-client-query-plan :writer writer))
           (expected "INSERT INTO t (id, body, bin, doc) VALUES (-42, '🙂''\\', '\\x00ff', NULL)"))
      (rove:ok (string= expected (with-output-to-string (stream) (funcall writer stream))))
      (rove:ok (= (length (string->bytes expected)) (pg-client-query-plan-size plan)))
      (setf (aref row 0) "bad")
      (rove:ok (handler-case (progn (pg-client-query-plan-size plan) nil)
                 (error (condition) (search "source returned a malformed integer" (princ-to-string condition)))))))

(rove:deftest test-logical-copy-oversize-query-rolls-back
    (let* ((original-target (symbol-function 'logical-target-query))
           (original-size (symbol-function 'pg-client-bound-field-write))
           (queries nil)
           (column (make-pg-client-column :name "payload" :type-oid 25))
           (path (merge-pathnames (format nil "pg-copy-bound-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory))))
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
             (setf (symbol-function 'pg-client-bound-field-write)
                   (lambda (&rest args) (declare (ignore args))
                     (values +max-query-message-size+ 0))
                   (symbol-function 'logical-target-query)
                   (lambda (target query)
                     (declare (ignore target))
                     (if (pg-client-bound-query-p query)
                         (pg-client-send-bound-query (make-pg-client :stream out) query)
                         (push query queries))))
             (rove:ok (handler-case
                          (progn (logical-copy-target-chunk :target "t" (list column)
                                                            (list (vector "payload"))) nil)
                        (error () t)))
             (rove:ok (equal (nreverse queries) '("BEGIN" "ROLLBACK")))
             (rove:ok (zerop (file-position out))))
        (setf (symbol-function 'logical-target-query) original-target
              (symbol-function 'pg-client-bound-field-write) original-size)
        (when (probe-file path) (delete-file path)))))

(rove:deftest repeat-select-keeps-bind-describe-execute-and-sync
    (flet ((encoded (sql)
             (uiop:with-temporary-file (:stream out :direction :io :element-type '(unsigned-byte 8))
               (pg-client-send-bound-query (make-pg-client :stream out) (make-pg-client-select-query sql nil))
               (let ((bytes (make-array (file-position out) :element-type '(unsigned-byte 8))))
                 (file-position out 0)
                 (read-sequence bytes out)
                 bytes))))
      (dolist (query (list (make-pg-client-bound-query :sql :rebind-unnamed-select)
                           (make-pg-client-bound-query :sql :rebind-unnamed-select
                                                       :parameters '((23)) :describe-p t)))
        (rove:ok (handler-case (progn (pg-client-send-bound-query nil query) nil)
                   (simple-error (e) (search "invalid SELECT rebind" (princ-to-string e))))))
      (let ((first (encoded "SELECT 42"))
            (repeat (encoded :rebind-unnamed-select)))
        (rove:ok (= (aref first 0) (char-code #\P)))
        (rove:ok (equalp repeat (subseq first (1+ (bytes-to-u32 first 1)))))
        (rove:ok (equalp repeat #(66 0 0 0 12 0 0 0 0 0 0 0 0
                                  68 0 0 0 6 80 0
                                  69 0 0 0 9 0 0 0 0 0
                                  83 0 0 0 4))))))

(rove:deftest bind-writers-cannot-change-in-flight-descriptors
    (flet ((encode (mutate)
             (uiop:with-temporary-file (:stream out :direction :io :element-type '(unsigned-byte 8))
               (let* ((formats (list 1 0 0))
                      (query (make-pg-client-select-query "SELECT $1, $2, $3" formats))
                      (binary (make-pg-client-binary-parameter
                               :writer (lambda (emit) (funcall emit #(121)))))
                      (last (cons 25 (lambda (stream) (write-string "z" stream))))
                      (calls 0))
                 (flet ((first-field (stream)
                          (when (eql (incf calls) mutate)
                            (setf (car last) 23
                                  (cdr last) (make-pg-client-binary-parameter
                                              :writer (lambda (emit) (funcall emit #(122))))
                                  (pg-client-binary-parameter-writer binary)
                                  (lambda (emit) (funcall emit #(88)))
                                  (cdr formats) nil
                                  (pg-client-bound-query-describe-p query) nil))
                          (write-string "x" stream)))
                   (setf (pg-client-bound-query-parameters query)
                         (list (cons 25 #'first-field) (cons 17 binary) last))
                   (pg-client-send-bound-query (make-pg-client :stream out) query))
                 (file-position out 0)
                 (let ((bytes (make-array (file-length out) :element-type '(unsigned-byte 8))))
                   (read-sequence bytes out)
                   bytes)))))
      (let ((wire (encode nil)))
        (rove:ok (equalp wire (encode 1)))
        (rove:ok (equalp wire (encode 2))))))
