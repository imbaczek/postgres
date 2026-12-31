;;;; logical-publisher-tests.lisp -- Logical row changes and streamed publisher output.

(in-package #:pg)

(cl-spec:defproperty network-order-words-roundtrip
    ((high (range integer 0 #xffffffff)) (low (range integer 0 #xffffffff)))
  (:about replication-read-u64 pg-client-u64 pg-client-push-u64 replication-push-u64)
  (:trials (:normal 128))
  (let* ((value (+ (* high #x100000000) low))
         (signed (if (< high #x80000000) value (- value #x10000000000000000)))
         (bytes (coerce (loop for i downfrom 7 to 0
                              collect (ldb (byte 8 (* i 8)) value))
                        '(simple-array (unsigned-byte 8) (*))))
         (frame (replication-xlog-data 0 value signed #(6 2 3))))
    (and (equalp bytes (pg-client-push-u64 (make-payload) value))
         (equalp bytes (replication-push-u64 (make-payload) value))
         (equalp frame (concatenate 'vector #(119 0 0 0 0 0 0 0 0) bytes bytes #(6 2 3)))
         (= value (pg-client-u64 frame 9) (replication-read-u64 frame 9))
         (= signed (pg-client-i64 frame 17) (replication-read-i64 frame 17))
         (equalp (replication-keepalive value signed t)
                 (concatenate 'vector #(107) bytes bytes #(1))))))

(rove:deftest network-words-preserve-failure-domains
    (unit-check-property 'network-order-words-roundtrip
                         :seed 3567 :profile :normal :expected-trials 128)
  (dolist (n '(-9223372036854775808 -1 0 1 9223372036854775807))
    (let ((frame (replication-keepalive #xffffffffffffffff n nil)))
      (rove:ok (= n (pg-client-i64 frame 9) (replication-read-i64 frame 9)))
      (rove:ok (= #xffffffffffffffff (replication-read-u64 frame 1)))
      (rove:ok (zerop (aref frame 17)))))
  (let ((short (make-array 8 :element-type '(unsigned-byte 8) :initial-element 0)))
    (rove:ok (signals-sqlstate-p "08P01" (replication-read-u64 short 1)))
    (rove:ok (rove:signals (pg-client-u64 short 1) 'simple-error)))
  (dolist (bad '(-1 #x10000000000000000))
    (let ((payload (make-payload)))
      (rove:ok (rove:signals (pg-client-push-u64 payload bad) 'simple-error))
      (rove:ok (rove:signals (replication-push-u64 payload bad) 'simple-error))
      (rove:ok (zerop (length payload))))))

(rove:deftest test-logical-text-row-change
    (let* ((value (format nil "~a~a" "Zażółć " (make-string 3000 :initial-element #\x)))
           (event (logical-test-change :insert 7 701 :new-values (vector 10 120 value))))
      (setf (getf (third (logical-change-columns event)) :type) :text
            (getf (third (logical-change-columns event)) :typmod) -1)
      (let ((decoded (logical-decode-change (logical-encode-change event))))
        (rove:ok (eq :text (getf (third (logical-change-columns decoded)) :type))
                 "logical WAL retains the distinct text type")
        (rove:ok (equal value (aref (logical-change-new-values decoded) 2))
                 "logical WAL retains long UTF-8 text"))
      (rove:ok (= 25 (pgoutput-type-oid :text)) "pgoutput advertises text OID 25")
      (rove:ok (logical-type-supported-p 25) "subscriber accepts text OID 25")))

(rove:deftest test-logical-bytea-row-change
    (let* ((value (make-array 256 :element-type '(unsigned-byte 8)
                                  :initial-contents (loop for i below 256 collect i)))
           (event (logical-test-change :insert 7 701 :new-values (vector 10 120 value))))
      (setf (getf (third (logical-change-columns event)) :type) :bytea
            (getf (third (logical-change-columns event)) :typmod) -1)
      (let ((decoded (logical-decode-change (logical-encode-change event))))
        (rove:ok (eq :bytea (getf (third (logical-change-columns decoded)) :type))
                 "logical WAL preserves bytea type")
        (rove:ok (equalp value (aref (logical-change-new-values decoded) 2))
                 "logical WAL preserves arbitrary octets"))
      (rove:ok (= 17 (pgoutput-type-oid :bytea)) "pgoutput advertises bytea OID 17")
      (rove:ok (logical-type-supported-p 17) "subscriber accepts bytea OID 17")
      (rove:ok (equal (sql-bytea-output value) (pgoutput-value-text value :bytea))
               "pgoutput uses text-format bytea output")))

(rove:deftest replication-lease-verbs-route-as-whole-tokens
    (flet ((routed (string)
             (replication-query-payload-p (string->bytes string))))
      (dolist (entry *physical-backup-lease-wire-verbs*)
        (let ((verb (car entry)))
          (rove:ok (routed (format nil " ~c~(~a~) arg" #\Tab verb)))
          (rove:ok (routed (format nil "~a;~c" verb #\Nul)))
          (rove:ng (routed (format nil "/* sql */ ~a" verb)))
          (rove:ng (routed (format nil "~a_2" verb)))
          (rove:ng (routed (subseq verb 0 (1- (length verb)))))))
      (rove:ok (routed " SHOW wal_level"))
      (rove:ng (routed " -- comment
IDENTIFY_SYSTEM"))
      (rove:ng (routed ""))
      (rove:ng (replication-query-payload-p nil))))

(defun unit-read-pgoutput-tuple (payload position)
  (let ((cursor (make-logical-wire-cursor :bytes payload :remaining (- (length payload) position)))
        (*logical-wire-field-owner* nil))
    (let ((tuple (logical-wire-tuple cursor)))
      (values tuple (- (length payload) (logical-wire-cursor-remaining cursor))))))

(rove:deftest test-pgoutput-binary-bytea-roundtrip
    (let* ((columns '((:attnum 1 :name "i" :type :int4 :typmod -1)
                      (:attnum 2 :name "b" :type :bytea :typmod -1)))
           (values (vector 7 (make-array 256 :element-type '(unsigned-byte 8) :initial-contents (loop for i below 256 collect i))))
           (*pgoutput-binary-bytea* t)
           (payload (make-payload))
           (owner (make-logical-wire-field-owner))
           (*logical-wire-field-owner* owner)
           (*logical-wire-field-spill-threshold* 1)
           (path (merge-pathnames (format nil "pg-binary-tuple-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory))))
      (unwind-protect
           (progn
             (pgoutput-emit-tuple (lambda (part) (if (integerp part) (payload-push-byte payload part) (payload-push payload part))) columns values)
             (multiple-value-bind (tuple position) (unit-read-pgoutput-tuple payload 0)
               (rove:ok (= position (length payload)))
               (rove:ok (string= (aref tuple 0) "7"))
               (rove:ok (equalp (logical-binary-bytea-data (aref tuple 1)) (aref values 1))))
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (write-sequence payload out))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (let* ((tuple (logical-wire-tuple (make-logical-wire-cursor :stream in :remaining (length payload))))
                      (binary (aref tuple 1))
                      (result (make-payload)))
                 (rove:ok (logical-wire-binary-field-p (logical-binary-bytea-data binary)))
                 (rove:ok (handler-case
                              (progn (logical-validate-pgoutput-tuple
                                      (make-pgoutput-relation :columns (list (make-pgoutput-column :type-oid 23)))
                                      (vector binary) nil) nil)
                            (error () t)))
                 (logical-binary-bytea-visit binary (lambda (part) (payload-push result part)))
                 (rove:ok (equalp result (aref values 1)))
                 (let ((query (logical-bound-query (lambda (out) (logical-write-value-literal out 17 binary)))))
                   (let ((parameter (cdar (pg-client-bound-query-parameters query))))
                     (rove:ok (pg-client-binary-parameter-p parameter))
                     (let ((scratch (logical-wire-field-owner-stream owner)))
                       (file-position scratch 0)
                       (write-byte 42 scratch)
                       (finish-output scratch))
                     (rove:ok (handler-case
                                  (progn (pg-client-bound-parameter-write parameter nil) nil)
                                (error () t))))))))
        (close-logical-wire-field-owner owner)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-pgoutput-binary-bytea-mixed-markers
    (let* ((columns '((:attnum 1 :name "key" :type :bytea :typmod -1)
                      (:attnum 2 :name "i" :type :int4 :typmod -1)
                      (:attnum 3 :name "v" :type :bytea :typmod -1)))
           (key (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(0 128 255)))
           (values (vector key 7 +logical-unchanged-toast+))
           (default (make-payload)) (binary (make-payload)))
      (let ((*pgoutput-binary-bytea* nil))
        (pgoutput-emit-tuple (lambda (part) (if (integerp part) (payload-push-byte default part) (payload-push default part))) columns values nil t)
        (rove:ok (equalp default (pgoutput-build-tuple columns values nil t))))
      (let ((*pgoutput-binary-bytea* t))
        (pgoutput-emit-tuple (lambda (part) (if (integerp part) (payload-push-byte binary part) (payload-push binary part))) columns values nil t))
      (multiple-value-bind (tuple end) (unit-read-pgoutput-tuple binary 0)
        (rove:ok (= end (length binary)))
        (rove:ok (equalp (logical-binary-bytea-data (aref tuple 0)) key))
        (rove:ok (string= (aref tuple 1) "7"))
        (rove:ok (eq (aref tuple 2) :unchanged-toast)))
      (let ((*pgoutput-binary-bytea* t) (empty (make-payload)))
        (pgoutput-emit-tuple (lambda (part) (if (integerp part) (payload-push-byte empty part) (payload-push empty part)))
                             columns (vector (make-array 0 :element-type '(unsigned-byte 8)) +null+ +null+))
        (multiple-value-bind (tuple end) (unit-read-pgoutput-tuple empty 0)
          (rove:ok (= end (length empty)))
          (rove:ok (zerop (length (logical-binary-bytea-data (aref tuple 0)))))
          (rove:ok (null (aref tuple 1)))))))

(rove:deftest subscriber-and-publisher-agree-on-unchanged-fields
    (let ((tuple #("7" :unchanged-toast)))
      (dolist (type +logical-replication-types+)
        (let* ((oid (pgoutput-type-oid type))
               (id (make-pgoutput-column :name "id" :type-oid 23 :key-p t))
               (value (make-pgoutput-column :name "body" :type-oid oid))
               (relation (make-pgoutput-relation :name "t" :columns (list id value)))
               (change (make-logical-change
                        :kind :update :key-attnums '(1)
                        :columns (list (list :attnum 1 :type :int4) (list :attnum 2 :type type))
                        :new-values (vector 7 +logical-unchanged-toast+))))
          (let ((accepted (handler-case (progn (logical-validate-unchanged-toast change) t)
                            (simple-error () nil))))
            (rove:ok (eq accepted
                         (handler-case (progn (logical-validate-pgoutput-tuple relation tuple t) t)
                           (simple-error () nil)))
                     (symbol-name type)))
          (rove:ok (rove:signals (logical-validate-pgoutput-tuple relation tuple nil) 'simple-error))))
      (let* ((value (make-pgoutput-column :name "v" :type-oid 1007))
             (relation (make-pgoutput-relation :columns (list value))))
        (rove:ok (logical-validate-pgoutput-tuple relation #(:unchanged-toast) t))
        (setf (pgoutput-column-type-oid value) 869)
        (rove:ok (rove:signals (logical-validate-pgoutput-tuple relation #(:unchanged-toast) t)
                               'simple-error)))))

(rove:deftest test-pgoutput-binary-other-type-selected-versus-skipped
    (let* ((path (merge-pathnames (format nil "pg-binary-other-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory)))
           (payload #(0 1 98 0 0 0 1 42))
           (relation (make-pgoutput-relation :columns (list (make-pgoutput-column :type-oid 23))))
           (runtime (make-logical-subscription-runtime)) (selected t) (calls 0)
           (old-selected (symbol-function 'logical-relation-selected-p))
           (old-query (symbol-function 'logical-target-query)))
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-relation-selected-p) (lambda (&rest ignored) (declare (ignore ignored)) selected)
                   (symbol-function 'logical-target-query) (lambda (&rest ignored) (declare (ignore ignored)) (incf calls)))
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (write-sequence payload out))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (let ((tuples (list (unit-read-pgoutput-tuple payload 0)
                                   (logical-wire-tuple (make-logical-wire-cursor :stream in :remaining (length payload))))))
                 (dolist (tuple tuples)
                   (setf selected t)
                   (rove:ok (handler-case (progn (logical-apply-insert-tuple runtime relation tuple) nil)
                              (error (condition) (search "unsupported pgoutput binary" (princ-to-string condition)))))
                   (setf selected nil)
                   (rove:ok (null (logical-apply-insert-tuple runtime relation tuple))))))
             (rove:ok (zerop calls)))
        (setf (symbol-function 'logical-relation-selected-p) old-selected
              (symbol-function 'logical-target-query) old-query)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-pgoutput-binary-truncated-and-trailing-rejected
    (let ((runtime (make-logical-subscription-runtime :transaction-open-p t)))
      (dolist (payload '(#(73 0 0 0 7 78 0 1 98 0 0 0 2 42)
                         #(73 0 0 0 7 78 0 1 98 255 255 255 254)
                         #(73 0 0 0 7 78 0 1 98 0 0 0 1 42 0)))
        (rove:ok (rove:signals (logical-pgoutput-read-operation runtime payload) 'error)))))

(rove:deftest test-logical-json-row-change
    (let* ((value "{ \"a\": 1, \"a\": [null, true] }")
           (event (logical-test-change :insert 7 701 :new-values (vector 10 120 value))))
      (setf (getf (third (logical-change-columns event)) :type) :json
            (getf (third (logical-change-columns event)) :typmod) -1)
      (let ((decoded (logical-decode-change (logical-encode-change event))))
        (rove:ok (eq :json (getf (third (logical-change-columns decoded)) :type))
                 "logical WAL preserves JSON type")
        (rove:ok (string= value (aref (logical-change-new-values decoded) 2))
                 "logical WAL preserves JSON source text"))
      (rove:ok (= 114 (pgoutput-type-oid :json)) "pgoutput advertises JSON OID 114")
      (rove:ok (logical-type-supported-p 114) "subscriber accepts JSON OID 114")))

(rove:deftest test-logical-jsonb-row-change
    (let* ((value (sql-jsonb-input "{\"b\":[null,1.00], \"a\":true}"))
           (event (logical-test-change :insert 7 701 :new-values (vector 10 120 value))))
      (setf (getf (third (logical-change-columns event)) :type) :jsonb
            (getf (third (logical-change-columns event)) :typmod) -1)
      (let* ((decoded (logical-decode-change (logical-encode-change event)))
             (restored (aref (logical-change-new-values decoded) 2)))
        (rove:ok (eq :jsonb (getf (third (logical-change-columns decoded)) :type))
                 "logical WAL preserves JSONB type")
        (rove:ok (zerop (sql-jsonb-compare value restored)) "logical WAL preserves JSONB value"))
      (rove:ok (= 3802 (pgoutput-type-oid :jsonb)) "pgoutput advertises JSONB OID 3802")
      (rove:ok (logical-type-supported-p 3802) "subscriber accepts JSONB OID 3802")))

(rove:deftest test-logical-pgoutput-v2-codec
    ;; Compare the v2 message shapes with pgoutput.c's Relation/Begin/Commit and
    ;; logicalrep_write_insert/update/delete in src/backend/replication/.
    (let* ((lsn #x0102030405060708)
           (insert (logical-test-change :insert 7 701 :new-values #(10 20 "oak")))
           (update (logical-test-change :update 7 701
                                        :old-values #(10 20 "oak")
                                        :new-values #(10 30 "elm")))
           (delete (logical-test-change :delete 7 701
                                        :old-values #(10 30 "elm")))
           (transaction (make-logical-transaction
                         :xid 91 :commit-lsn lsn
                         :changes (list insert update delete)))
           (relation (pgoutput-build-relation insert))
           (insert-payload (pgoutput-build-row-change insert))
           (update-payload (pgoutput-build-row-change update))
           (delete-payload (pgoutput-build-row-change delete))
           (begin (pgoutput-build-begin transaction :native))
           (commit (pgoutput-build-commit transaction :native)))
      (rove:ok (and (= (aref relation 0) (char-code #\R))
                    (= (bytes-to-u32 relation 1) 701)
                    (= (aref insert-payload 0) (char-code #\I))
                    (= (bytes-to-u32 insert-payload 1) 701))
               "pgoutput Relation and INSERT carry the source relation OID")
      (multiple-value-bind (tuple end)
          (unit-read-pgoutput-tuple insert-payload 6)
        (rove:ok (and (= (aref insert-payload 5) (char-code #\N))
                      (= end (length insert-payload))
                      (equalp tuple #("10" "20" "oak")))
                 "pgoutput INSERT encodes a complete text-format tuple"))
      (multiple-value-bind (key end)
          (unit-read-pgoutput-tuple update-payload 6)
        (rove:ok (and (= (aref update-payload 5) (char-code #\K))
                      (= (aref update-payload end) (char-code #\N))
                      (equalp key #("10" nil nil)))
                 "pgoutput UPDATE retains relation width in its old key tuple"))
      (multiple-value-bind (key end)
          (unit-read-pgoutput-tuple delete-payload 6)
        (rove:ok (and (= (aref delete-payload 5) (char-code #\K))
                      (= end (length delete-payload))
                      (equalp key #("10" nil nil)))
                 "pgoutput DELETE retains relation width in its old key tuple"))
      (rove:ok (string= (with-output-to-string (out)
                          (let* ((key (make-pgoutput-column :name "id" :type-oid 23 :key-p t))
                                 (relation (make-pgoutput-relation :columns (list key))))
                            (logical-write-key-predicate out relation #(nil))))
                        "id IS NULL")
               "nullable NULLS NOT DISTINCT replica keys generate NULL-safe predicates")
      (rove:ok (and (= (aref begin 0) (char-code #\B))
                    (= (pg-client-u64 begin 1) lsn)
                    (= (bytes-to-u32 begin 17) 91)
                    (= (length commit) 26)
                    (= (aref commit 0) (char-code #\C))
                    (= (pg-client-u64 commit 2) lsn)
                    (= (pg-client-u64 commit 10) lsn))
               "pgoutput Begin and Commit retain their C wire field order and LSNs")
      (let* ((catalog-change
               (make-logical-change :kind :ddl :database-oid 7
                                    :event-payload "(:database-oid 7 :ast (:type :create-table))"))
             (standalone
               (pgoutput-build-message
                catalog-change
                (make-logical-transaction :xid 0 :commit-lsn lsn
                                          :changes (list catalog-change))))
             (truncate
               (make-logical-change :kind :truncate :database-oid 7
                                    :event-payload "(:tables (\"logical_rows\"))"))
             (transactional
               (pgoutput-build-message truncate transaction)))
        (rove:ok (and (= (aref standalone 0) (char-code #\M))
                      (= (aref standalone 1) 0)
                      (= (pg-client-u64 standalone 2) lsn))
                 "pgoutput v2 emits standalone DDL Message without an XID")
        (rove:ok (and (= (aref transactional 0) (char-code #\M))
                      (= (aref transactional 1) 1)
                      (= (pg-client-u64 transactional 2) lsn))
                 "ordinary transactional Message has flags and LSN without an XID")
        (destructuring-bind (tag prefix event-lsn content transactional-p)
            (logical-pgoutput-read-operation
             (make-logical-subscription-runtime :options (make-logical-subscription-options)) standalone)
          (rove:ok (and (char= tag #\M) (not transactional-p)))
          (rove:ok (and (string= prefix "pg_lisp/ddl") (= event-lsn lsn)
                        (string= content (logical-change-event-payload catalog-change)))
                   "subscriber decodes standalone v2 Message fields"))
        (destructuring-bind (tag prefix event-lsn content transactional-p)
            (logical-pgoutput-read-operation
             (make-logical-subscription-runtime
              :options (make-logical-subscription-options)
              :transaction-open-p t :source-xid 91)
             transactional)
          (rove:ok (and (char= tag #\M) transactional-p))
          (rove:ok (and (string= prefix "pg_lisp/truncate") (= event-lsn lsn)
                        (string= content (logical-change-event-payload truncate)))
                   "subscriber validates ordinary transactional Message flags and content")))
      (rove:ok (eq :create
                   (logical-replication-command-type
                    (parse-replication-command
                     "CREATE_REPLICATION_SLOT unit_slot LOGICAL pgoutput EXPORT_SNAPSHOT")))
               "logical slot command parser accepts the supported pgoutput syntax")
      (rove:ok (eq :start
                   (logical-replication-command-type
                    (parse-replication-command
                     "START_REPLICATION SLOT unit_slot LOGICAL 0/0 (proto_version '2')")))
               "logical slot command parser accepts the worker's pgoutput v2 start command")
      (rove:ok (handler-case
                   (progn
                     (parse-replication-command
                      "START_REPLICATION SLOT unit_slot LOGICAL 0/0 (proto_version '1')")
                     nil)
                 (error () t))
               "logical slot command parser rejects pgoutput v1 for v2 Message support")))

(rove:deftest test-logical-jsonb-canonical-string-recognizer
    (dolist (entry '(("\"\"" t) ("\"a🙂\\n\\u0001\"" t)
                     ("\"a\\/\"" nil) ("\"\\u0000\"" nil)
                     ("\"\\u0061\"" nil) ("\"\\u000A\"" nil)
                     ("\"\\u000a\"" nil) ("[1]" t) ("\"x\" " nil)
                     ("[\"x\", [true, null], false]" t) ("[\"x\",true]" nil)
                     ("[\"x\", 1]" t) ("[\"x\", {\"a\": true}]" t)))
      (let* ((bytes (string->bytes (first entry)))
             (cursor (make-logical-cursor :bytes bytes)))
        (rove:ok (eq (not (null (logical-jsonb-canonical-simple-p cursor (length bytes))))
                     (second entry)))
        (rove:ok (zerop (logical-cursor-offset cursor))))))

(rove:deftest test-publisher-large-jsonb-string-slice
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 1)
           (value (make-sql-jsonb (concatenate 'string
                                               (make-string 70000 :initial-element #\x)
                                               "🙂")))
           (change (logical-test-change :insert 7 701 :new-values (vector 1 2 value)))
           (spool (make-logical-spool)))
      (setf (getf (third (logical-change-columns change)) :type) :jsonb)
      (unwind-protect
           (progn
             (logical-spool-append spool (logical-encode-change change))
             (logical-spool-seal spool)
             (logical-transaction-map-send-changes
              (make-logical-transaction :spool spool)
              (lambda (decoded)
                (let ((output (make-array 0 :element-type '(unsigned-byte 8)
                                            :adjustable t :fill-pointer 0)))
                  (rove:ok (logical-event-slice-p (aref (logical-change-new-values decoded) 2)))
                  (pgoutput-emit-row-change
                   decoded (lambda (part)
                             (if (integerp part) (vector-push-extend part output)
                                 (loop for byte across part do (vector-push-extend byte output)))))
                  (rove:ok (equalp output (pgoutput-build-row-change change)))))))
        (close-logical-spool spool))))

(rove:deftest test-logical-jsonb-simple-arrays-and-depth
    (flet ((recognized (text)
             (let* ((bytes (string->bytes text)) (cursor (make-logical-cursor :bytes bytes)))
               (prog1 (logical-jsonb-canonical-simple-p cursor (length bytes))
                 (rove:ok (zerop (logical-cursor-offset cursor)))))))
      (rove:ok (recognized "[]"))
      (rove:ok (recognized "[\"🙂\", [true, null], false]"))
      (rove:ok (recognized (concatenate 'string (make-string 512 :initial-element #\[)
                                        "\"x\"" (make-string 512 :initial-element #\]))))
      (rove:ok (not (recognized (concatenate 'string (make-string 513 :initial-element #\[)
                                             "\"x\"" (make-string 513 :initial-element #\])))))
      (rove:ok (recognized "[1.00, \"x\"]"))
      (rove:ok (recognized "{\"x\": true}")))
  (let* ((bytes (make-array 65540 :element-type '(unsigned-byte 8) :initial-element 120))
         (cursor (make-logical-cursor :bytes bytes)))
    (setf (aref bytes 0) 34 (aref bytes 65535) #xc2 (aref bytes 65536) #x20
          (aref bytes (1- (length bytes))) 34)
    (rove:ok (handler-case (progn (logical-jsonb-canonical-simple-p cursor (length bytes)) nil)
               (error () t)))
    (rove:ok (zerop (logical-cursor-offset cursor)))))

(rove:deftest test-jsonb-canonical-objects-and-numbers
    (flet ((recognized (text)
             (let ((bytes (string->bytes text)))
               (logical-jsonb-canonical-simple-p (make-logical-cursor :bytes bytes) (length bytes)))))
      (dolist (text '("0" "0.00" "-0.01" "1.2300" "{}"
                      "{\"\\n\": 1, \"A\": 2}" "{\"a\": {\"é\": [0.00, true]}}"))
        (rove:ok (recognized text)))
      (dolist (text '("-0" "-0.00" "01" "1e2" "1." "{\"A\": 1, \"\\n\": 2}"
                      "{\"a\": 1, \"a\": 2}" "{\"aa\": 1, \"b\": 2}"
                      "{\"a\":1}"))
        (rove:ok (not (recognized text))))
      (rove:ok (recognized (make-string 131072 :initial-element #\1)))
      (rove:ok (not (recognized (make-string 131073 :initial-element #\1))))
      (rove:ok (recognized (concatenate 'string "0." (make-string 16383 :initial-element #\0))))
      (rove:ok (not (recognized (concatenate 'string "0." (make-string 16384 :initial-element #\0)))))
      (rove:ok (recognized (concatenate 'string "{\"" (make-string 4097 :initial-element #\x)
                                        "\": 1}")))))

(rove:deftest test-jsonb-canonical-object-differential
    (dolist (text '("{\"\": 0, \"a\": 1, \"zz\": 2, \"é\": 3, \"aaa\": 4}"
                    "{\"\\u0001\": 1, \"\\n\": 2, \"\\\"\": 3, \"A\": 4}"
                    "{\"a\": {\"z\": 1}, \"b\": 2}"
                    "{\"b\": {\"z\": 1}, \"a\": 2}"
                    "{\"a\": 1, \"a\": 2}"
                    "[0.00, -0.0001, 1.2300]"))
      (let* ((bytes (string->bytes text))
             (cursor (make-logical-cursor :bytes bytes))
             (accepted (logical-jsonb-canonical-simple-p cursor (length bytes))))
        (rove:ok (zerop (logical-cursor-offset cursor)))
        (when accepted
          (rove:ok (string= text (sql-jsonb-output (sql-jsonb-input text)))))
        (when (or (search "\"b\": {\"z\": 1}, \"a\"" text)
                  (search "\"a\": 1, \"a\": 2" text))
          (rove:ok (not accepted))))))

(rove:deftest test-jsonb-long-key-order-and-stream-position
    (let* ((prefix (make-string 8191 :initial-element #\x))
           (a (concatenate 'string prefix "\\n"))
           (b (concatenate 'string prefix "A"))
           (canonical (format nil "{\"~a\": 1, \"~a\": 2}" a b))
           (reversed (format nil "{\"~a\": 1, \"~a\": 2}" b a))
           (duplicate (format nil "{\"~a\": 1, \"~a\": 2}" a a))
           (path (merge-pathnames (format nil "jsonb-keys-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory))))
      (unwind-protect
           (dolist (entry (list (list canonical t) (list reversed nil) (list duplicate nil)))
             (let ((bytes (string->bytes (first entry))))
               (rove:ok (eq (not (null (logical-jsonb-canonical-simple-p
                                        (make-logical-cursor :bytes bytes) (length bytes))))
                            (second entry)))
               (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                         :if-exists :supersede)
                 (write-byte 42 out) (write-sequence bytes out))
               (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
                 (file-position in 1)
                 (let ((cursor (make-logical-cursor :stream in :size (length bytes))))
                   (rove:ok (eq (not (null (logical-jsonb-canonical-simple-p cursor (length bytes))))
                                (second entry)))
                   (rove:ok (and (= (file-position in) 1) (zerop (logical-cursor-offset cursor))))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-jsonb-long-multibyte-key-order
    (let* ((prefix (make-string 8191 :initial-element #\x))
           (good (format nil "{\"~aé\": true, \"~aê\": null}" prefix prefix))
           (bad (format nil "{\"~aê\": true, \"~aé\": null}" prefix prefix)))
      (dolist (entry (list (list good t) (list bad nil)))
        (let* ((bytes (string->bytes (first entry)))
               (cursor (make-logical-cursor :bytes bytes)))
          (rove:ok (eq (not (null (logical-jsonb-canonical-simple-p cursor (length bytes))))
                       (second entry)))
          (rove:ok (zerop (logical-cursor-offset cursor)))))))

(rove:deftest test-jsonb-key-comparator-restores-position-on-error
    (let ((path (merge-pathnames (format nil "jsonb-key-error-~d-~d"
                                         (sb-posix:getpid) (random 1000000))
                                 (uiop:temporary-directory))))
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                       :if-exists :supersede)
               (write-sequence #(1 2 3 4) out))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (file-position in 2)
               (let ((cursor (make-logical-cursor :stream in :size 8 :offset 2)))
                 (rove:ok (handler-case
                              (progn (logical-jsonb-key-descriptor-less-p
                                      cursor 0 0 '(0 2 2) '(6 8 2)) nil)
                            (error () t)))
                 (rove:ok (and (= (file-position in) 2) (= (logical-cursor-offset cursor) 2))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-publisher-jsonb-large-keys-use-slices
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 1)
           (prefix (make-string 70000 :initial-element #\x))
           (value (make-sql-jsonb
                   (cons :object (list (cons (concatenate 'string prefix "a") :json-true)
                                       (cons (concatenate 'string prefix "b") :json-null)))))
           (change (logical-test-change :insert 7 701 :new-values (vector 1 2 value)))
           (spool (make-logical-spool)))
      (setf (getf (third (logical-change-columns change)) :type) :jsonb)
      (unwind-protect
           (progn
             (logical-spool-append spool (logical-encode-change change))
             (logical-spool-seal spool)
             (logical-transaction-map-send-changes
              (make-logical-transaction :spool spool)
              (lambda (decoded)
                (let ((output (make-array 0 :element-type '(unsigned-byte 8)
                                            :adjustable t :fill-pointer 0)))
                  (rove:ok (logical-event-slice-p (aref (logical-change-new-values decoded) 2)))
                  (pgoutput-emit-row-change
                   decoded (lambda (part)
                             (if (integerp part) (vector-push-extend part output)
                                 (loop for byte across part do (vector-push-extend byte output)))))
                  (rove:ok (equalp output (pgoutput-build-row-change change)))))))
        (close-logical-spool spool))))

(rove:deftest test-publisher-jsonb-object-slice-and-unsorted-fallback
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 1)
           (value (make-sql-jsonb
                   (cons :object (list (cons "a" (make-string 70000 :initial-element #\x))
                                       (cons "b" (sql-numeric-input "1.2300"))))))
           (change (logical-test-change :insert 7 701 :new-values (vector 1 2 value))))
      (setf (getf (third (logical-change-columns change)) :type) :jsonb)
      (dolist (unsorted '(nil t))
        (let* ((event (logical-encode-change change))
               (spool (make-logical-spool)))
          (when unsorted
            (let ((a (search (string->bytes "\"a\"") event))
                  (b (search (string->bytes "\"b\"") event)))
              (setf (aref event (1+ a)) (char-code #\b)
                    (aref event (1+ b)) (char-code #\a))))
          (unwind-protect
               (progn
                 (logical-spool-append spool event)
                 (logical-spool-seal spool)
                 (logical-transaction-map-send-changes
                  (make-logical-transaction :spool spool)
                  (lambda (decoded)
                    (let ((actual (aref (logical-change-new-values decoded) 2))
                          (expected (logical-decode-change event))
                          (output (make-array 0 :element-type '(unsigned-byte 8)
                                                :adjustable t :fill-pointer 0)))
                      (rove:ok (eq (not (null (logical-event-slice-p actual))) (not unsorted)))
                      (pgoutput-emit-row-change
                       decoded (lambda (part)
                                 (if (integerp part) (vector-push-extend part output)
                                     (loop for byte across part do (vector-push-extend byte output)))))
                      (rove:ok (equalp output (pgoutput-build-row-change expected)))))))
            (close-logical-spool spool))))))

(rove:deftest test-jsonb-recognizer-propagates-cancel
    (let* ((bytes (string->bytes "\"test\""))
           (cursor (make-logical-cursor :bytes bytes))
           (original (symbol-function 'logical-validate-utf8)))
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-validate-utf8)
                   (lambda (&rest args) (apply original args) (error "injected cancellation")))
             (rove:ok (handler-case
                          (progn (logical-jsonb-canonical-simple-p cursor (length bytes)) nil)
                        (error (condition) (search "injected cancellation" (princ-to-string condition)))))
             (rove:ok (zerop (logical-cursor-offset cursor))))
        (setf (symbol-function 'logical-validate-utf8) original))))

(rove:deftest test-publisher-jsonb-array-slice-and-numeric-fallback
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 1)
           (large (make-string 70000 :initial-element #\x)))
      (dolist (entry (list (list (make-sql-jsonb (vector large (vector :json-true :json-null))) t)
                           (list (make-sql-jsonb (vector large (sql-numeric-input "1.2300"))) t)))
        (let* ((value (first entry))
               (change (logical-test-change :insert 7 701 :new-values (vector 1 2 value)))
               (spool (make-logical-spool)))
          (setf (getf (third (logical-change-columns change)) :type) :jsonb)
          (unwind-protect
               (progn
                 (logical-spool-append spool (logical-encode-change change))
                 (logical-spool-seal spool)
                 (logical-transaction-map-send-changes
                  (make-logical-transaction :spool spool)
                  (lambda (decoded)
                    (let ((actual (aref (logical-change-new-values decoded) 2))
                          (output (make-array 0 :element-type '(unsigned-byte 8)
                                                :adjustable t :fill-pointer 0)))
                      (rove:ok (eq (not (null (logical-event-slice-p actual))) (second entry)))
                      (pgoutput-emit-row-change
                       decoded (lambda (part)
                                 (if (integerp part) (vector-push-extend part output)
                                     (loop for byte across part do (vector-push-extend byte output)))))
                      (rove:ok (equalp output (pgoutput-build-row-change change)))))))
            (close-logical-spool spool))))))

(rove:deftest test-publisher-spool-slices-match-materialized-and-expire
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 1)
           (text (concatenate 'string (make-string 4095 :initial-element #\x) "🙂'"))
           (change (logical-test-change :insert 7 701 :new-values (vector 1 2 text)))
           (spool (make-logical-spool))
           (saved nil))
      (unwind-protect
           (progn
             (logical-spool-append spool (logical-encode-change change))
             (logical-spool-seal spool)
             (let ((transaction (make-logical-transaction :spool spool)))
               (logical-transaction-map-send-changes
                transaction
                (lambda (decoded)
                  (let ((slice (aref (logical-change-new-values decoded) 2))
                        (output (make-array 0 :element-type '(unsigned-byte 8)
                                              :adjustable t :fill-pointer 0)))
                    (setf saved slice)
                    (rove:ok (logical-event-slice-p slice))
                    (pgoutput-emit-row-change
                     decoded (lambda (part)
                               (if (integerp part) (vector-push-extend part output)
                                   (loop for byte across part do (vector-push-extend byte output)))))
                    (rove:ok (equalp output (pgoutput-build-row-change change))))))
               (rove:ok (handler-case
                            (progn (logical-event-slice-visit saved (lambda (x) (declare (ignore x)))) nil)
                          (error () t)))
               (logical-transaction-map-changes
                transaction
                (lambda (decoded)
                  (rove:ok (equal text (aref (logical-change-new-values decoded) 2)))))))
        (close-logical-spool spool))))

(cl-spec:defproperty pgoutput-row-size-agrees-with-encoded-bytes
    ((kind (member :insert :update :delete :new-key :unchanged))
     (type (member :text :jsonb :bytea))
     (width (member 0 1 127 4095 4096 4097 32767 32768 32769 65535 65536 65537)))
  (:about pgoutput-row-change-size pgoutput-emit-row-change)
  (:trials (:normal 96))
  (let* ((value (ecase type
                  (:text (make-string width :initial-element #\λ))
                  (:jsonb (make-sql-jsonb (vector (make-string width :initial-element #\x) :json-true)))
                  (:bytea (let ((bytes (make-array width :element-type '(unsigned-byte 8))))
                            (dotimes (i width bytes) (setf (aref bytes i) (mod i 256)))))))
         (change (logical-test-change
                  (case kind ((:new-key :unchanged) :update) (t kind)) 7 701
                  :old-values (unless (member kind '(:insert :new-key)) (vector 1 +null+ value))
                  :new-values (case kind
                                (:delete nil)
                                (:unchanged (vector 2 3 +logical-unchanged-toast+))
                                (t (vector 2 3 value)))))
         (actual (make-payload)))
    (setf (getf (third (logical-change-columns change)) :type) type)
    (let ((expected (pgoutput-build-row-change change))
          (size (pgoutput-row-change-size change)))
      (call-with-pgoutput-buffered-sink
       size (lambda (block count) (payload-push actual (subseq block 0 count)))
       (lambda (sink) (pgoutput-emit-row-change change sink)))
      (and (= size (length expected)) (equalp actual expected)))))

(rove:deftest pgoutput-sized-and-streamed-block-boundaries
    (unit-check-property 'pgoutput-row-size-agrees-with-encoded-bytes :seed 33016 :profile :normal))

(rove:deftest bytea-hex-writer-honors-displacement-and-output-offset
    (let* ((data (make-array 8 :element-type '(unsigned-byte 8)
                               :initial-contents '(9 8 7 0 128 255 6 5)))
           (input (make-array 5 :element-type '(unsigned-byte 8)
                                :displaced-to data :displaced-index-offset 2 :fill-pointer 4))
           (text (make-string 8 :element-type 'base-char :initial-element #\_))
           (wire (make-array 8 :element-type '(unsigned-byte 8) :initial-element 95)))
      (fill-sql-bytea-hex-span input 1 4 text 1)
      (fill-sql-bytea-hex-span input 1 4 wire 1)
      (rove:ok (string= "_0080ff_" text))
      (rove:ok (equalp (string->bytes text) wire))))

(rove:deftest pgoutput-integer-text-uses-decimal-at-all-print-bases
    (dolist (entry '((:int2 -32768) (:int4 2147483647)
                     (:int8 -9223372036854775808) (:int8 9223372036854775807) (:int8 0)))
      (destructuring-bind (type value) entry
        (let ((expected (format nil "~d" value))
              (result (make-payload)))
          (flet ((emit (part)
                   (if (integerp part) (payload-push-byte result part) (payload-push result part))))
            (multiple-value-bind (measured emitted rendered)
                (let ((*print-base* 16) (*print-radix* t))
                  (values (pgoutput-emit-text-value nil value type)
                          (pgoutput-emit-text-value #'emit value type)
                          (pgoutput-value-text value type)))
              (rove:ok (= (length expected) measured emitted (bytes-to-u32 result 0)))
              (rove:ok (string= expected (bytes->string result :start 4)))
              (rove:ok (string= expected rendered))))))))

(rove:deftest test-publisher-bytea-slice-and-corruption
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 1)
           (bytes (make-array 70000 :element-type '(unsigned-byte 8)
                                    :initial-element 255))
           (change (logical-test-change :insert 7 701 :new-values (vector 1 2 bytes)))
           (saved nil)
           (spool (make-logical-spool)))
      (setf (getf (third (logical-change-columns change)) :type) :bytea)
      (unwind-protect
           (progn
             (logical-spool-append spool (logical-encode-change change))
             (logical-spool-seal spool)
             (logical-transaction-map-send-changes
              (make-logical-transaction :spool spool)
              (lambda (decoded)
                (setf saved decoded)
                (let ((slice (aref (logical-change-new-values decoded) 2))
                      (output (make-array 0 :element-type '(unsigned-byte 8)
                                            :adjustable t :fill-pointer 0)))
                  (pgoutput-emit-row-change
                   decoded (lambda (part)
                             (if (integerp part) (vector-push-extend part output)
                                 (loop for byte across part do (vector-push-extend byte output)))))
                  (rove:ok (equalp output (pgoutput-build-row-change change)))
                  (let ((*pgoutput-binary-bytea* t) (binary (make-payload)))
                    (pgoutput-emit-row-change decoded (lambda (part)
                                                        (if (integerp part) (payload-push-byte binary part)
                                                            (payload-push binary part))))
                    (destructuring-bind (tag oid tuple)
                        (logical-pgoutput-read-operation
                         (make-logical-subscription-runtime :transaction-open-p t) binary)
                      (declare (ignore tag oid))
                      (rove:ok (equalp (logical-binary-bytea-data (aref tuple 2)) bytes))))
                  (rove:ok (handler-case
                               (progn
                                 (logical-event-slice-visit
                                  slice (lambda (part) (declare (ignore part))
                                          (logical-event-slice-visit slice #'identity)))
                                 nil)
                             (error () t)))
                  (incf (logical-event-slice-checksum slice))
                  (dolist (*pgoutput-binary-bytea* '(nil t))
                    (rove:ok (handler-case (progn (pgoutput-row-change-size decoded) nil)
                               (simple-error (condition)
                                 (search "checksum mismatch" (princ-to-string condition))))))
                  (decf (logical-event-slice-checksum slice)))))
             (dolist (*pgoutput-binary-bytea* '(nil t))
               (rove:ok (handler-case (progn (pgoutput-row-change-size saved) nil)
                          (simple-error (condition)
                            (search "expired or busy" (princ-to-string condition)))))))
        (close-logical-spool spool))))

(rove:deftest test-publisher-rechecks-event-after-decode
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 1)
           (change (logical-test-change :insert 7 701 :new-values (vector 1 2 "original")))
           (spool (make-logical-spool))
           (original (symbol-function 'logical-decode-change-from-cursor))
           (called nil))
      (unwind-protect
           (progn
             (logical-spool-append spool (logical-encode-change change))
             (logical-spool-seal spool)
             (setf (symbol-function 'logical-decode-change-from-cursor)
                   (lambda (cursor)
                     (prog1 (funcall original cursor)
                       (let* ((stream (logical-cursor-stream cursor))
                              (end (file-position stream)))
                         (file-position stream (1- end))
                         (write-byte 65 stream)
                         (finish-output stream)
                         (file-position stream end)))))
             (rove:ok (handler-case
                          (progn (logical-transaction-map-send-changes
                                  (make-logical-transaction :spool spool)
                                  (lambda (change) (declare (ignore change)) (setf called t))) nil)
                        (error () t)))
             (rove:ok (not called)))
        (setf (symbol-function 'logical-decode-change-from-cursor) original)
        (close-logical-spool spool))))

(rove:deftest test-publisher-nested-decode-does-not-borrow-outer-lease
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 1)
           (outer (logical-test-change :insert 7 701 :new-values (vector 1 2 "outer")))
           (inner (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values (vector 3 4 "inner"))))
           (spool (make-logical-spool)))
      (unwind-protect
           (progn
             (logical-spool-append spool (logical-encode-change outer))
             (logical-spool-seal spool)
             (logical-transaction-map-send-changes
              (make-logical-transaction :spool spool)
              (lambda (change)
                (rove:ok (logical-event-slice-p (aref (logical-change-new-values change) 2)))
                (let ((nested (logical-decode-change inner)))
                  (rove:ok (equal "inner" (aref (logical-change-new-values nested) 2)))))))
        (close-logical-spool spool))))

(rove:deftest test-pgoutput-streamed-row-matches-builder
    (let* ((columns '((:attnum 1 :name "id" :type :int4 :typmod -1)
                      (:attnum 2 :name "b" :type :bytea :typmod -1)
                      (:attnum 3 :name "t" :type :text :typmod -1)
                      (:attnum 4 :name "j" :type :jsonb :typmod -1)))
           (bytes (make-array 33000 :element-type '(unsigned-byte 8)))
           (text (concatenate 'string (make-string 4095 :initial-element #\a) "🙂é"))
           (jsonb (sql-jsonb-input "{\"z\":[null,1.20],\"a\":\"🙂\"}"))
           (new (vector 7 bytes text jsonb))
           (old (vector 7 +null+ "old" jsonb)))
      (dotimes (i (length bytes)) (setf (aref bytes i) (mod i 256)))
      (dolist (change
               (list (make-logical-change :kind :insert :database-oid 7 :relation-oid 701
                                          :relation-name "items" :columns columns :key-attnums '(1)
                                          :new-values new)
                     (make-logical-change :kind :update :database-oid 7 :relation-oid 701
                                          :relation-name "items" :columns columns :key-attnums '(1)
                                          :old-values old :new-values (vector 7 +logical-unchanged-toast+ text jsonb))
                     (make-logical-change :kind :update :database-oid 7 :relation-oid 701
                                          :relation-name "items" :columns columns :old-values old :new-values new)
                     (make-logical-change :kind :delete :database-oid 7 :relation-oid 701
                                          :relation-name "items" :columns columns :key-attnums '(1)
                                          :old-values old)
                     (make-logical-change :kind :delete :database-oid 7 :relation-oid 701
                                          :relation-name "items" :columns columns :old-values old)))
        (let ((actual (make-payload)) (largest 0))
          (pgoutput-emit-row-change
           change (lambda (part)
                    (if (integerp part)
                        (payload-push-byte actual part)
                        (progn (setf largest (max largest (length part)))
                               (payload-push actual part)))))
          (rove:ok (equalp actual (pgoutput-build-row-change change)))
          (rove:ok (= (length actual) (pgoutput-row-change-size change)))
          (rove:ok (<= largest 65536))))))

(rove:deftest test-pgoutput-buffered-sink-boundaries
    (dolist (length '(0 65535 65536 65537 131073))
      (let ((source (make-array length :element-type '(unsigned-byte 8) :initial-element 97))
            (actual (make-payload)) (largest 0))
        (call-with-pgoutput-buffered-sink
         length
         (lambda (bytes count)
           (setf largest (max largest count))
           (loop for i below count do (payload-push-byte actual (aref bytes i))))
         (lambda (sink) (funcall sink source)))
        (rove:ok (equalp actual source))
        (rove:ok (<= largest 65536))))
  (dolist (length '(1 3))
    (rove:ok
     (handler-case
         (progn
           (call-with-pgoutput-buffered-sink length (lambda (bytes count) (declare (ignore bytes count)))
                                             (lambda (sink) (funcall sink #(1 2))))
           nil)
       (error (condition) (search "measured size" (princ-to-string condition)))))))

(rove:deftest test-private-streamed-row-failure-closes-frame
    (let* ((path (merge-pathnames
                  (format nil "pg-row-frame-~d-~d" (sb-posix:getpid) (random 1000000))
                  (uiop:temporary-directory)))
           (change (logical-test-change :insert 7 701 :new-values #(1 2 "value")))
           (original (symbol-function 'call-with-pgoutput-buffered-sink))
           (stream nil))
      (unwind-protect
           (progn
             (setf stream (open path :direction :output :element-type '(unsigned-byte 8)
                                     :if-exists :supersede :if-does-not-exist :create)
                   (symbol-function 'call-with-pgoutput-buffered-sink)
                   (lambda (&rest args) (declare (ignore args)) (error "injected row write failure")))
             (rove:ok (handler-case
                          (progn (send-logical-row-xlog-data stream 10 20 change) nil)
                        (error (condition) (search "injected row write failure" (princ-to-string condition)))))
             (rove:ok (not (open-stream-p stream))))
        (setf (symbol-function 'call-with-pgoutput-buffered-sink) original)
        (when (and stream (open-stream-p stream)) (close stream :abort t))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-private-slice-corruption-after-frame-header-closes
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 1)
           (path (merge-pathnames (format nil "pg-slice-frame-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (change (logical-test-change :insert 7 701
                                        :new-values (vector 1 2 (make-string 70000 :initial-element #\x))))
           (spool (make-logical-spool))
           (original (symbol-function 'call-with-pgoutput-buffered-sink))
           (stream nil))
      (unwind-protect
           (progn
             (logical-spool-append spool (logical-encode-change change))
             (logical-spool-seal spool)
             (setf stream (open path :direction :output :element-type '(unsigned-byte 8)
                                     :if-exists :supersede :if-does-not-exist :create))
             (logical-transaction-map-send-changes
              (make-logical-transaction :spool spool)
              (lambda (decoded)
                (let ((slice (aref (logical-change-new-values decoded) 2)))
                  (setf (symbol-function 'call-with-pgoutput-buffered-sink)
                        (lambda (&rest args)
                          (incf (logical-event-slice-checksum slice))
                          (apply original args)))
                  (rove:ok (handler-case
                               (progn (send-logical-row-xlog-data stream 10 20 decoded) nil)
                             (error (condition) (search "checksum" (princ-to-string condition)))))
                  (rove:ok (not (open-stream-p stream)))))))
        (setf (symbol-function 'call-with-pgoutput-buffered-sink) original)
        (when (and stream (open-stream-p stream)) (close stream :abort t))
        (close-logical-spool spool)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-private-streamed-row-frame-matches-builder
    (let* ((path (merge-pathnames
                  (format nil "pg-row-frame-ok-~d-~d" (sb-posix:getpid) (random 1000000))
                  (uiop:temporary-directory)))
           (change (logical-test-change :insert 7 701 :new-values #(1 2 "hé🙂")))
           (original (symbol-function 'postgres-current-timestamp))
           (envelope #(119 0 0 0 0 0 0 0 10 0 0 0 0 0 0 0 20 0 0 0 0 0 0 0 30))
           (row (pgoutput-build-row-change change))
           (expected (make-payload)))
      (unwind-protect
           (progn
             (payload-push-byte expected (char-code #\d))
             (payload-push expected (u32-to-bytes (+ 4 (length envelope) (length row))))
             (payload-push expected envelope)
             (payload-push expected row)
             (setf (symbol-function 'postgres-current-timestamp) (lambda () 30))
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (send-logical-row-xlog-data stream 10 20 change))
             (with-open-file (stream path :element-type '(unsigned-byte 8))
               (let ((actual (make-array (file-length stream) :element-type '(unsigned-byte 8))))
                 (rove:ok (= (length actual) (read-sequence actual stream)))
                 (rove:ok (equalp actual expected)))))
        (setf (symbol-function 'postgres-current-timestamp) original)
        (when (probe-file path) (delete-file path)))))
