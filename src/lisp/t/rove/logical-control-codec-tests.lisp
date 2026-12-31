;;;; logical-control-codec-tests.lisp -- Replication control frames, row images, and logical capture.

(in-package #:pg)

(rove:deftest test-streamed-catalog-ddl-matches-string-encoding
    (let ((database-oid 42))
      (dolist (envelope
               (list nil
                     (list :ast (concatenate 'string
                                             (make-string 4088 :initial-element #\a)
                                             (string (code-char #x1f642))
                                             (string (code-char #x20ac))
                                             "\"\\"))))
        (let* ((change (make-logical-change
                        :kind :ddl :database-oid database-oid
                        :event-payload (catalog-readable-data-string envelope)))
               (expected (logical-wrap-catalog-event database-oid
                                                     (logical-encode-change change))))
          (rove:ok (equalp expected (logical-encode-catalog-ddl database-oid envelope)))))))

(rove:deftest test-control-decoders-reject-malformed-before-effects
    (let* ((runtime (make-logical-subscription-runtime
                     :options (make-logical-subscription-options)
                     :relations (make-hash-table)))
           (calls 0)
           (original (symbol-function 'logical-target-query)))
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-target-query)
                   (lambda (&rest args) (declare (ignore args)) (incf calls)))
             (dolist (payload (list #(66) #(67) #(82) #(84 0 0 0 0 0 1) #(77)
                                    (concatenate 'vector #(66) (make-array 21 :initial-element 0))
                                    (concatenate 'vector #(67) (make-array 26 :initial-element 0))))
               (rove:ok (handler-case (progn (logical-pgoutput-apply-operation
                                              runtime (logical-pgoutput-read-operation runtime payload)) nil)
                          (error () t))))
             (rove:ok (zerop calls))
             (rove:ok (zerop (hash-table-count (logical-subscription-runtime-relations runtime))))
             (rove:ok (not (logical-subscription-runtime-transaction-open-p runtime))))
        (setf (symbol-function 'logical-target-query) original))))

(rove:deftest test-control-begin-commit-lsn-agreement
    (dolist (mode '(:standard :private))
      (let* ((runtime (make-logical-subscription-runtime
                       :options (make-logical-subscription-options :mode mode)))
             (begin (make-array 21 :element-type '(unsigned-byte 8) :initial-element 0))
             (commit (make-array 26 :element-type '(unsigned-byte 8) :initial-element 0))
             (target (symbol-function 'logical-target-query))
             (finish (symbol-function 'logical-progress-transaction-commit))
             (queries 0) (commits 0))
        (unwind-protect
             (progn
               (setf (symbol-function 'logical-target-query)
                     (lambda (&rest args) (declare (ignore args)) (incf queries))
                     (symbol-function 'logical-progress-transaction-commit)
                     (lambda (&rest args) (declare (ignore args)) (incf commits))
                     (aref begin 0) (char-code #\B)
                     (aref commit 0) (char-code #\C))
               (rove:ok (handler-case (progn (logical-pgoutput-apply-operation
                                              runtime (logical-pgoutput-read-operation runtime begin)) nil)
                          (error () t)))
               (rove:ok (zerop queries))
               (setf (aref begin 8) 100)
               (when (eq mode :private)
                 (setf (logical-subscription-runtime-current-lsn runtime) 100)
                 (rove:ok (rove:signals
                           (logical-pgoutput-apply-operation runtime
                                                             (logical-pgoutput-read-operation runtime begin))
                           'error))
                 (rove:ok (zerop queries))
                 (setf (logical-subscription-runtime-current-lsn runtime) 0))
               (logical-pgoutput-apply-operation
                runtime (logical-pgoutput-read-operation runtime begin))
               (rove:ok (= queries 1))
               (setf (aref commit 9) 101 (aref commit 17) 102)
               (rove:ok (handler-case (progn (logical-pgoutput-apply-operation
                                              runtime (logical-pgoutput-read-operation runtime commit)) nil)
                          (error () t)))
               (rove:ok (zerop commits))
               (setf (aref commit 9) 100)
               (when (eq mode :private)
                 (rove:ok (rove:signals
                           (logical-pgoutput-apply-operation runtime
                                                             (logical-pgoutput-read-operation runtime commit))
                           'error))
                 (rove:ok (zerop commits))
                 (setf (aref commit 17) 100))
               (logical-pgoutput-apply-operation
                runtime (logical-pgoutput-read-operation runtime commit))
               (rove:ok (= commits 1)))
          (setf (symbol-function 'logical-target-query) target
                (symbol-function 'logical-progress-transaction-commit) finish)))))

(rove:deftest test-control-decodes-signed-timestamps
    (let* ((runtime (make-logical-subscription-runtime
                     :options (make-logical-subscription-options)))
           (begin (make-array 21 :element-type '(unsigned-byte 8) :initial-element 0))
           (commit (make-array 26 :element-type '(unsigned-byte 8) :initial-element 0)))
      (setf (aref begin 0) (char-code #\B) (aref begin 8) 1
            (aref commit 0) (char-code #\C))
      (fill begin 255 :start 9 :end 17)
      (fill commit 255 :start 18 :end 26)
      (rove:ok (= -1 (fourth (logical-pgoutput-read-operation runtime begin))))
      (rove:ok (= -1 (fourth (logical-pgoutput-read-operation runtime commit))))))

(rove:deftest test-malformed-open-transaction-controls-have-no-effects
    (let* ((runtime (make-logical-subscription-runtime
                     :options (make-logical-subscription-options)
                     :transaction-open-p t :final-lsn 100))
           (commit (make-array 27 :element-type '(unsigned-byte 8) :initial-element 0))
           (finish (symbol-function 'logical-progress-transaction-commit))
           (truncate (symbol-function 'logical-apply-truncate-relations))
           (calls 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-progress-transaction-commit)
                   (lambda (&rest args) (declare (ignore args)) (incf calls))
                   (symbol-function 'logical-apply-truncate-relations)
                   (lambda (&rest args) (declare (ignore args)) (incf calls))
                   (aref commit 0) (char-code #\C) (aref commit 9) 100)
             (rove:ok (handler-case (progn (logical-pgoutput-apply-operation
                                            runtime (logical-pgoutput-read-operation runtime commit)) nil)
                        (error () t)))
             (rove:ok (handler-case
                          (progn (logical-pgoutput-apply-operation
                                  runtime (logical-pgoutput-read-operation runtime #(84 0 0 0 0 0 1))) nil)
                        (error () t)))
             (rove:ok (zerop calls)))
        (setf (symbol-function 'logical-progress-transaction-commit) finish
              (symbol-function 'logical-apply-truncate-relations) truncate))))

(rove:deftest test-logical-row-change-codec
    ;; These are the executor-boundary equivalents of DecodeInsert,
    ;; DecodeUpdate, and DecodeDelete in src/backend/replication/logical/decode.c.
    (let* ((old-row (vector 10 -90 "old"))
           (new-row (vector 10 120 +null+))
           (events
             (list (logical-test-change :insert 7 701 :new-values new-row)
                   (logical-test-change :update 7 701 :old-values old-row
                                                      :new-values new-row)
                   (logical-test-change :delete 7 701 :old-values old-row))))
      (dolist (event events)
        (let* ((encoded (logical-encode-change event))
               (decoded (logical-decode-change encoded)))
          (rove:ok (and (eq (logical-change-kind decoded)
                            (logical-change-kind event))
                        (= (logical-change-database-oid decoded) 7)
                        (= (logical-change-relation-oid decoded) 701)
                        (equal (logical-change-key-attnums decoded)
                               (logical-change-key-attnums event))
                        (equal (logical-change-columns decoded)
                               (logical-change-columns event))
                        (equalp (logical-change-old-values decoded)
                                (logical-change-old-values event))
                        (equalp (logical-change-new-values decoded)
                                (logical-change-new-values event)))
                   "logical row image and schema round-trip")))
      (let* ((encoded (logical-encode-change (first events)))
             (with-trailing-byte
                 (concatenate '(vector (unsigned-byte 8)) encoded #(0))))
        (rove:ok (handler-case
                     (progn (logical-decode-change with-trailing-byte) nil)
                   (error () t))
                 "logical row payload rejects trailing bytes"))
      (let* ((long-name (make-string 70000 :initial-element #\r))
             (event (logical-test-change :insert 7 701
                                         :new-values #(11 12 "long name"))))
        (setf (logical-change-relation-name event) long-name)
        (rove:ok (string= long-name
                          (logical-change-relation-name
                           (logical-decode-change (logical-encode-change event))))
                 "logical schema names use lengths large enough for valid identifiers"))))

(rove:deftest test-logical-unchanged-toast-marker
    (let* ((event (logical-test-change :update 7 701 :old-values (vector 1 +null+ +null+)
                                                     :new-values (vector 1 2 +logical-unchanged-toast+)))
           (encoded (logical-encode-change event))
           (decoded (logical-decode-change encoded))
           (payload (pgoutput-build-row-change decoded)))
      (rove:ok (= 5 (aref encoded 1)))
      (rove:ok (eq +logical-unchanged-toast+ (aref (logical-change-new-values decoded) 2)))
      (destructuring-bind (tag oid old new kind)
          (logical-pgoutput-read-operation (make-logical-subscription-runtime :transaction-open-p t) payload)
        (declare (ignore tag oid old kind))
        (rove:ok (eq :unchanged-toast (aref new 2))))
      (let ((*logical-validation-only* t))
        (rove:ok (eq +logical-unchanged-toast+
                     (aref (logical-change-new-values (logical-decode-change encoded)) 2))))
      (dolist (invalid (list
                        (logical-test-change :insert 7 701 :new-values (vector 1 2 +logical-unchanged-toast+))
                        (logical-test-change :update 7 701 :old-values (vector 1 2 +logical-unchanged-toast+)
                                                           :new-values (vector 1 2 "v"))
                        (logical-test-change :update 7 701 :key-attnums '(3)
                                                           :old-values (vector 1 2 "v")
                                                           :new-values (vector 1 2 +logical-unchanged-toast+))
                        (logical-test-change :update 7 701 :old-values (vector 1 2 "v")
                                                           :new-values (vector 1 +logical-unchanged-toast+ "v"))))
        (rove:ok (handler-case (progn (logical-encode-change invalid) nil) (error () t)))
        (rove:ok (handler-case (progn (pgoutput-build-row-change invalid) nil) (error () t))))
      (let* ((old-null (logical-test-change :update 7 701 :old-values (vector 1 2 +null+)
                                                          :new-values (vector 1 2 "v")))
             (old-text (logical-test-change :update 7 701 :old-values (vector 1 2 "x")
                                                          :new-values (vector 1 2 "v")))
             (bad (logical-encode-change old-null))
             (offset (mismatch bad (logical-encode-change old-text))))
        (setf (aref bad offset) 18)
        (dolist (validation-only '(nil t))
          (let ((*logical-validation-only* validation-only))
            (rove:ok (handler-case (progn (logical-decode-change bad) nil) (error () t))))))
      (rove:ok (handler-case
                   (progn (logical-read-value (make-logical-cursor :bytes #(18)) :int4) nil)
                 (error () t)))))

(rove:deftest ipv6-host-binary-output
    (let ((address (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0))
          (chunks nil))
      (setf (aref address 15) 1)
      (let ((value (make-sql-inet :address address :prefix 128)))
        (rove:ok (= 20 (select-row-binary-write value :inet (lambda (bytes) (push bytes chunks))))))
      (rove:ok (equalp (apply #'concatenate 'vector (nreverse chunks))
                       (concatenate 'vector #(3 128 0 16) address)))))

(rove:deftest test-boolean-logical-and-binary-values
    (let ((buffer (make-array 0 :element-type '(unsigned-byte 8)
                                :adjustable t :fill-pointer 0)))
      (dolist (value (list nil t +null+))
        (logical-write-value buffer :bool value))
      (let ((cursor (make-logical-cursor :bytes buffer)))
        (rove:ok (null (logical-read-value cursor :bool)) "native logical FALSE")
        (rove:ok (eq t (logical-read-value cursor :bool)) "native logical TRUE")
        (rove:ok (eq +null+ (logical-read-value cursor :bool)) "native logical NULL")))
  (rove:ok (null (extended-binary-input #(0) :bool 1)))
  (rove:ok (eq t (extended-binary-input #(255) :bool 1))
           "boolrecv treats any nonzero byte as TRUE")
  (loop for value in '(nil t) for octet from 0
        do (let ((emitted nil))
             (select-row-binary-write value :bool
                                      (lambda (bytes) (setf emitted bytes)))
             (rove:ok (equalp emitted (vector octet))))))

(rove:deftest test-logical-row-column-numbers-are-canonical
    (let* ((change (logical-test-change :update 7 701 :old-values (vector 1 2 +null+)
                                                      :new-values (vector 1 2 +logical-unchanged-toast+)))
           (encoded (logical-encode-change change))
           (cursor (make-logical-cursor :bytes encoded))
           (offsets nil))
      ;; Locate attribute numbers using the actual codec, rather than assuming
      ;; relation or column-name lengths.
      (logical-read-u8 cursor) (logical-read-u8 cursor) (logical-read-u8 cursor)
      (logical-read-u32 cursor)
      (rove:ok (= 0 (logical-read-u8 cursor)))
      (logical-read-u32 cursor) (logical-read-string-u32 cursor)
      (rove:ok (= 3 (logical-read-u16 cursor)))
      (dotimes (i 3)
        (push (logical-cursor-offset cursor) offsets)
        (logical-read-u16 cursor) (logical-read-string-u32 cursor)
        (logical-read-u8 cursor) (logical-read-u32 cursor) (logical-read-u8 cursor))
      (setf offsets (nreverse offsets))
      ;; The first two columns are swapped, duplicated, or gapped. In
      ;; particular the marker must never be interpreted against another attnum.
      (dolist (numbers '((2 1 3) (1 1 3) (1 3 4)))
        (let ((bad (copy-seq encoded))
              (bad-change (copy-logical-change change)))
          (setf (logical-change-columns bad-change) (copy-tree (logical-change-columns change)))
          (loop for number in numbers for offset in offsets
                for column in (logical-change-columns bad-change)
                do (page-set-u16 bad offset number)
                   (setf (getf column :attnum) number))
          (rove:ok (handler-case (progn (logical-encode-change bad-change) nil) (error () t)))
          (rove:ok (handler-case (progn (pgoutput-build-row-change bad-change) nil) (error () t)))
          (rove:ok (handler-case (progn (logical-decode-change bad) nil) (error () t)))
          (rove:ok (handler-case
                       (progn (logical-validate-change-from-cursor (make-logical-cursor :bytes bad)) nil)
                     (error () t)))
          (rove:ok (handler-case
                       (progn (logical-recovery-assembler-append
                               (make-logical-recovery-assembler 65536) (length bad) 0 bad) nil)
                     (error () t)))))))

(rove:deftest test-logical-full-row-admission-bound
    (let* ((small (make-heap-external-varlena :raw-size 5004 :external-info 5000
                                              :value-id 1 :relation-id 7 :id-width 4))
           (large (make-heap-external-varlena :raw-size (* 80 1024 1024) :external-info 5000
                                              :value-id 2 :relation-id 7 :id-width 4))
           (columns (list (list :type :int4) (list :type :text)))
           (table (make-pg-class :toast (make-pg-toast :oid 7))))
      (rove:ok (not (logical-full-row-admission-needed-p 1024 table columns (vector nil small))))
      (rove:ok (logical-full-row-admission-needed-p (* 60 1024 1024) table columns (vector nil large)))
      (rove:ok (logical-full-row-admission-needed-p 1024 table (list (list :type :int4) (list :type :jsonb))
                                                    (vector nil small)))
      (rove:ok (logical-full-row-admission-needed-p (1+ +max-logical-transaction-bytes+) table columns nil))))

(rove:deftest logical-inet-value-and-array-roundtrip
    (let* ((address (sql-cast-value "2001:db8::7/64" :text :inet -1))
           (array (make-sql-array :element-type-id :inet :elements (vector address +null+)
                                  :dimensions '(2) :lower-bounds '(-2)))
           (buffer (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
      (logical-write-value buffer :inet address)
      (logical-write-value buffer :inet-array array)
      (let* ((cursor (make-logical-cursor :bytes buffer))
             (decoded-address (logical-read-value cursor :inet))
             (decoded-array (logical-read-value cursor :inet-array)))
        (rove:ok (zerop (compare-sql-inet address decoded-address)))
        (rove:ok (equal (sql-array-lower-bounds decoded-array) '(-2)))
        (rove:ok (equal (sql-array-dimensions decoded-array) '(2)))
        (rove:ok (sql-array-equality array decoded-array "=")))))

(rove:deftest test-logical-varlena-array-values
    (dolist (type '(:bytea-array :json-array :jsonb-array))
      (let* ((element (heap-varlena-array-element-type type))
             (item (ecase element
                     (:bytea (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(0 255)))
                     (:json "{ \"a\": 1 }")
                     (:jsonb (sql-jsonb-input "{\"b\":2}"))))
             (array (make-sql-array :element-type-id element :elements (vector item +null+)
                                    :dimensions '(2) :lower-bounds '(-1)))
             (column (list :attnum 1 :name "v" :type type :typmod -1 :notnull nil))
             (change (make-logical-change :kind :insert :database-oid 1 :relation-oid 2
                                          :relation-name "a" :columns (list column)
                                          :key-attnums nil :new-values (vector array)))
             (encoded (logical-encode-change change))
             (decoded (logical-decode-change encoded))
             (actual (aref (logical-change-new-values decoded) 0)))
        (rove:ok (= (pgoutput-type-oid type) (ecase type (:bytea-array 1001) (:json-array 199) (:jsonb-array 3807))))
        (rove:ok (string= (sql-array-output array) (pgoutput-value-text array type)))
        (let* ((payload (sql-varlena-array-encode array element))
               (position (search payload encoded))
               (bad (copy-seq encoded)))
          (rove:ok position)
          (when position
            (page-set-u32 bad (+ position 8) 0)
            (rove:ok (handler-case
                         (progn (logical-validate-change-from-cursor (make-logical-cursor :bytes bad)) nil)
                       (error () t)))))
        (rove:ok (eq type (getf (first (logical-change-columns decoded)) :type)))
        (rove:ok (equalp (sql-varlena-array-encode array element)
                         (sql-varlena-array-encode actual element)))
        (rove:ok (equal '(-1) (sql-array-lower-bounds actual))))))

(rove:deftest test-logical-array-aggregate-budget
    (let* ((array (make-sql-array :element-type-id :bytea :elements (vector +null+ +null+)
                                  :dimensions '(2) :lower-bounds '(1)))
           (columns (list (list :attnum 1 :name "a" :type :bytea-array :typmod -1)
                          (list :attnum 2 :name "b" :type :bytea-array :typmod -1)))
           (change (make-logical-change :kind :insert :database-oid 1 :relation-oid 2
                                        :relation-name "a" :columns columns
                                        :key-attnums nil :new-values (vector array array)))
           (encoded (logical-encode-change change))
           (*logical-array-element-limit* 3))
      (dolist (operation (list (lambda () (logical-encode-change change))
                               (lambda () (logical-decode-change encoded))
                               (lambda () (logical-validate-change-from-cursor
                                           (make-logical-cursor :bytes encoded)))))
        (rove:ok (signals-sqlstate-p "54000" (funcall operation))))))

(rove:deftest test-logical-capture-reused-toast-images
    (let* ((pointer (make-heap-external-varlena :raw-size 5004 :external-info 5000
                                                :value-id 5 :relation-id 7 :id-width 4))
           (old (vector 1 "old-key" "large"))
           (new (vector 2 "old-key" "large"))
           (reuse (vector nil pointer pointer)))
      (multiple-value-bind (old-image new-image)
          (logical-capture-row-images :update '(1 2) old new reuse)
        (rove:ok (equalp old-image (vector 1 "old-key" +null+)))
        (rove:ok (equalp new-image (vector 2 "old-key" +logical-unchanged-toast+)))
        (rove:ok (equalp old (vector 1 "old-key" "large")))
        (rove:ok (equalp new (vector 2 "old-key" "large"))))
      (multiple-value-bind (old-image new-image)
          (logical-capture-row-images :update nil old new reuse)
        (rove:ok (equalp old-image old))
        (rove:ok (equalp new-image new)))
      (multiple-value-bind (old-image new-image)
          (logical-capture-row-images :update '(1) (vector 1 pointer) (vector 1 pointer)
                                      (vector nil pointer))
        (rove:ok (equalp old-image (vector 1 +null+)))
        (rove:ok (equalp new-image (vector 1 +logical-unchanged-toast+))))
      (rove:ok (handler-case
                   (progn (logical-capture-row-images :update nil (vector 1 pointer)
                                                      (vector 1 pointer) (vector nil pointer)) nil)
                 (error () t)))
      (rove:ok (handler-case
                   (progn (logical-capture-row-images :update '(1) (vector 1 pointer)
                                                      (vector 1 pointer) nil) nil)
                 (error () t)))
      (multiple-value-bind (old-image new-image)
          (logical-capture-row-images :delete '(1) old nil nil)
        (rove:ok (equalp old-image (vector 1 +null+ +null+)))
        (rove:ok (null new-image)))))

(rove:deftest test-logical-capture-gate-sticks-and-cleans-up
    (let* ((*logical-capture-xid-modes* (make-hash-table :test #'eql))
           (*logical-capture-arming* (make-hash-table :test #'eq))
           (*logical-capture-live-slots* 0)
           (*active-xids* nil)
           (*next-xid* 100)
           (*backend* nil)
           (original-wait (symbol-function 'wait-for-xid))
           (old nil) (new nil) (waited nil))
      (unwind-protect
           (progn
             (setf old (sb-thread:with-mutex (*xid-lock*) (xid-allocate-under-lock)))
             (rove:ok (not (logical-capture-xid-needed-p old)))
             (setf (symbol-function 'wait-for-xid)
                   (lambda (xid)
                     (setf waited xid)
                     (rove:ok (= 1 (hash-table-count *logical-capture-arming*)))
                     (setf new (sb-thread:with-mutex (*xid-lock*) (xid-allocate-under-lock)))
                     (rove:ok (logical-capture-xid-needed-p new))
                     (rove:ok (not (logical-capture-xid-needed-p old)))
                     (sb-thread:with-mutex (*xid-lock*)
                       (setf *active-xids* (remove xid *active-xids*))
                       (remhash xid *logical-capture-xid-modes*))))
             (rove:ok (eq :done (call-with-logical-capture-armed (lambda () :done))))
             (rove:ok (= waited old))
             (rove:ok (zerop (hash-table-count *logical-capture-arming*)))
             (rove:ok (logical-capture-xid-needed-p new))
             (rove:ok (handler-case
                          (progn (call-with-logical-capture-armed (lambda () (error "cancelled"))) nil)
                        (error () t)))
             (rove:ok (zerop (hash-table-count *logical-capture-arming*)))
             (rove:ok (logical-capture-xid-needed-p new)))
        (setf (symbol-function 'wait-for-xid) original-wait))))

(rove:deftest test-wal-level-logical-forces-xid-capture-without-slots
    (let ((*logical-capture-xid-modes* (make-hash-table :test #'eql))
          (*logical-capture-arming* (make-hash-table :test #'eq))
          (*logical-capture-live-slots* 0)
          (*active-xids* nil) (*next-xid* 100))
      (let ((captured (progv '(*wal-level*) '(:logical)
                        (sb-thread:with-mutex (*xid-lock*) (xid-allocate-under-lock)))))
        (rove:ok (logical-capture-xid-needed-p captured))
        (progv '(*wal-level*) '(:replica)
          (let ((skipped (sb-thread:with-mutex (*xid-lock*) (xid-allocate-under-lock))))
            (rove:ok (not (logical-capture-xid-needed-p skipped)))
            (rove:ok (logical-capture-xid-needed-p captured)))))))

(rove:deftest test-logical-capture-gate-skips-row-and-truncate
    (let* ((*logical-capture-xid-modes* (make-hash-table :test #'eql))
           (*backend* (make-backend :xid 42)))
      (setf (gethash 42 *logical-capture-xid-modes*) :skip)
      ;; A NIL relation and an unsupported event would fail if capture ran.
      (rove:ok (null (logical-note-row-change :insert nil :new-values #())))
      (rove:ok (null (logical-note-transaction-event :invalid nil)))
      (rove:ok (null (backend-logical-spool *backend*)))))

(rove:deftest test-binary-capability-commit-fence
    (let* ((*active-xids* (list 101))
           (*logical-binary-required-xids* (make-hash-table :test #'eql))
           (*logical-capture-arming* (make-hash-table :test #'eq))
           (*wal-replication-slots* (make-hash-table :test #'equal))
           (*wal-ready* t)
           (*wal-end-lsn* 123)
           (*wal-durable-lsn* 100)
           (*wal-poisoned* nil)
           (slot (make-wal-replication-slot :name "text_slot" :database-oid 42
                                            :restart-lsn 0 :consistent-lsn 0))
           (committed nil))
      (logical-require-binary-bytea-for-xid 101 42)
      (setf (gethash "text_slot" *wal-replication-slots*) slot)
      (rove:ok (handler-case
                   (progn (wal-commit-transaction 101 (lambda (end) (declare (ignore end)) (setf committed t)) :source-id :fixture-source) nil)
                 (wal-input-validation-error () t)))
      (rove:ok (and (not committed) (not *wal-poisoned*)
                    (= *wal-end-lsn* 123) (= *wal-durable-lsn* 100)))
      (remhash "text_slot" *wal-replication-slots*)
      (let ((arm (gensym)))
        (setf (gethash arm *logical-capture-arming*) t)
        (rove:ok (handler-case (progn (wal-validate-logical-binary-capability-under-lock 101) nil)
                   (wal-input-validation-error () t)))
        (remhash arm *logical-capture-arming*))
      (let ((other (make-wal-replication-slot :name "other" :database-oid 43
                                              :restart-lsn 0 :consistent-lsn 0)))
        (setf (gethash "other" *wal-replication-slots*) other)
        (rove:ok (not (handler-case (progn (wal-validate-logical-binary-capability-under-lock 101) nil)
                        (error () t))))
        (setf (wal-replication-slot-database-oid other) nil)
        (rove:ok (handler-case (progn (wal-validate-logical-binary-capability-under-lock 101) nil)
                   (wal-input-validation-error () t))))))

(rove:deftest test-transaction-exported-snapshot-independent-import
    (let* ((*active-snapshots* 0) (*active-snapshot-set* (make-hash-table :test #'eq))
                                  (*schema-read-lock-count* 1)
                                  (*transaction-exported-snapshots* (make-hash-table :test #'equal))
                                  (*exported-logical-snapshots* (make-hash-table :test #'equal))
                                  (*catalog* (make-catalog))
                                  (database (make-database :name "postgres" :oid 7))
                                  (exporter (make-backend :database "postgres" :state :in-progress :explicit t
                                                          :isolation-level :repeatable-read :read-only t))
                                  (importer (make-backend :database "postgres" :state :in-progress :explicit t
                                                          :isolation-level :repeatable-read :read-only t))
                                  (source (make-snapshot-struct :xmin 3 :xmax 50 :xip (list 3 49) :curcid 8))
                                  (pin (make-snapshot-registration)) (token nil) (second-token nil))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database)
      (sb-thread:with-mutex (*xid-lock*) (register-active-snapshot source pin))
      (setf (backend-transaction-snapshot exporter) source
            (backend-transaction-snapshot-registration exporter) pin
            (backend-transaction-schema-read-lock-held-p exporter) t)
      (unwind-protect
           (progn
             (let ((*backend* exporter)) (setf token (export-transaction-snapshot)))
             (let ((original (symbol-function 'new-exported-logical-snapshot-token)))
               (unwind-protect
                    (progn
                      (setf (symbol-function 'new-exported-logical-snapshot-token)
                            (lambda () token))
                      (let ((*backend* exporter))
                        (rove:ok (handler-case (progn (export-transaction-snapshot) nil)
                                   (error () t))))
                      (rove:ok (= *schema-read-lock-count* 2))
                      (rove:ok (= *active-snapshots* 2)))
                 (setf (symbol-function 'new-exported-logical-snapshot-token) original)))
             (let ((*backend* exporter)) (setf second-token (export-transaction-snapshot)))
             (setf (gethash "other" (catalog-databases *catalog*))
                   (make-database :name "other" :oid 8))
             (let ((*backend* (make-backend :database "other" :state :in-progress :explicit t
                                            :isolation-level :repeatable-read :read-only t))
                   (before *active-snapshots*) (leases *schema-read-lock-count*))
               (rove:ok (handler-case (progn (import-exported-logical-snapshot token) nil)
                          (pg-error () t)))
               (rove:ok (and (= before *active-snapshots*) (= leases *schema-read-lock-count*))))
             (let ((*backend* importer)) (import-exported-logical-snapshot token))
             (reset-backend-transaction exporter)
             (rove:ok (null (gethash second-token *transaction-exported-snapshots*)))
             (rove:ok (= *schema-read-lock-count* 1))
             (rove:ok (equal (snapshot-xip (backend-transaction-snapshot importer)) '(3 49)))
             (rove:ok (= (snapshot-curcid (backend-transaction-snapshot importer)) 0))
             (let ((*backend* (make-backend :database "postgres" :state :in-progress :explicit t
                                            :isolation-level :repeatable-read :read-only t)))
               (rove:ok (handler-case (progn (import-exported-logical-snapshot token) nil)
                          (pg-error () t))))
             (release-backend-transaction-snapshot importer)
             (rove:ok (zerop *schema-read-lock-count*)))
        (expire-transaction-exported-snapshots exporter)
        (release-backend-transaction-snapshot exporter)
        (release-backend-transaction-snapshot importer))))

(rove:deftest test-logical-capture-gate-unknown-mirror-captures
    (let ((*logical-capture-xid-modes* (make-hash-table :test #'eql))
          (*logical-capture-arming* (make-hash-table :test #'eq))
          (*logical-capture-live-slots* nil)
          (*active-xids* nil)
          (*next-xid* 200))
      (let ((xid (sb-thread:with-mutex (*xid-lock*) (xid-allocate-under-lock))))
        (rove:ok (logical-capture-xid-needed-p xid)))))

(rove:deftest test-logical-capture-slot-mirror-keeps-existing-xids-sticky
    (let ((*logical-capture-xid-modes* (make-hash-table :test #'eql))
          (*logical-capture-arming* (make-hash-table :test #'eq))
          (*logical-capture-live-slots* nil)
          (*wal-replication-slots* (make-hash-table :test #'equal))
          (*active-xids* nil)
          (*next-xid* 200))
      (setf (gethash "slot" *wal-replication-slots*)
            (make-wal-replication-slot :name "slot"))
      (sb-thread:with-mutex (*wal-lock*)
        (wal-refresh-logical-capture-slot-mirror-under-wal-lock))
      (let ((captured (sb-thread:with-mutex (*xid-lock*) (xid-allocate-under-lock))))
        (rove:ok (logical-capture-xid-needed-p captured))
        (remhash "slot" *wal-replication-slots*)
        (sb-thread:with-mutex (*wal-lock*)
          (wal-refresh-logical-capture-slot-mirror-under-wal-lock))
        (let ((uncaptured (sb-thread:with-mutex (*xid-lock*) (xid-allocate-under-lock))))
          (rove:ok (logical-capture-xid-needed-p captured))
          (rove:ok (not (logical-capture-xid-needed-p uncaptured)))))))

(rove:deftest test-logical-capture-gate-nested-arming-cleanup
    (let ((*logical-capture-xid-modes* (make-hash-table :test #'eql))
          (*logical-capture-arming* (make-hash-table :test #'eq))
          (*logical-capture-live-slots* 0)
          (*active-xids* nil)
          (*next-xid* 200)
          (*backend* nil))
      (call-with-logical-capture-armed
       (lambda ()
         (rove:ok (= 1 (hash-table-count *logical-capture-arming*)))
         (rove:ok (handler-case
                      (progn
                        (call-with-logical-capture-armed
                         (lambda ()
                           (rove:ok (= 2 (hash-table-count *logical-capture-arming*)))
                           (error "cancel inner arm")))
                        nil)
                    (error () t)))
         (rove:ok (= 1 (hash-table-count *logical-capture-arming*)))
         (let ((xid (sb-thread:with-mutex (*xid-lock*) (xid-allocate-under-lock))))
           (rove:ok (logical-capture-xid-needed-p xid)))))
      (rove:ok (zerop (hash-table-count *logical-capture-arming*)))))

(rove:deftest test-logical-capture-gate-does-not-wait-with-schema-lease
    (let* ((*logical-capture-xid-modes* (make-hash-table :test #'eql))
           (*logical-capture-arming* (make-hash-table :test #'eq))
           (*active-xids* (list 301))
           (*backend* (make-backend :transaction-schema-read-lock-held-p t))
           (called nil))
      (setf (gethash 301 *logical-capture-xid-modes*) :skip)
      (rove:ok (handler-case
                   (progn (call-with-logical-capture-armed (lambda () (setf called t))) nil)
                 (error () t)))
      (rove:ok (not called))
      (rove:ok (zerop (hash-table-count *logical-capture-arming*)))
      (setf *active-xids* nil)
      (call-with-logical-capture-armed (lambda () (setf called t)))
      (rove:ok called)
      (rove:ok (zerop (hash-table-count *logical-capture-arming*)))))

(rove:deftest test-logical-capture-gate-allows-clean-reader-xid
    (let* ((*logical-capture-xid-modes* (make-hash-table :test #'eql))
           (*logical-capture-arming* (make-hash-table :test #'eq))
           (*active-xids* (list 301))
           (*backend* (make-backend :xid 301))
           (called nil))
      (setf (gethash 301 *logical-capture-xid-modes*) :skip)
      (call-with-logical-capture-armed (lambda () (setf called t)))
      (rove:ok called)
      (rove:ok (eq :capture (gethash 301 *logical-capture-xid-modes*)))
      (rove:ok (zerop (hash-table-count *logical-capture-arming*)))
      (rove:ok (logical-note-xid-mutation-needs-capture-p 301))
      (rove:ok (eq :capture-written (gethash 301 *logical-capture-xid-modes*)))
      (setf called nil)
      (rove:ok (handler-case
                   (progn (call-with-logical-capture-armed (lambda () (setf called t))) nil)
                 (error () t)))
      (rove:ok (not called))
      (setf (gethash 301 *logical-capture-xid-modes*) :skip)
      (rove:ok (not (logical-note-xid-mutation-needs-capture-p 301)))
      (rove:ok (eq :skip-written (gethash 301 *logical-capture-xid-modes*)))
      (rove:ok (handler-case (progn (call-with-logical-capture-armed (lambda () t)) nil)
                 (error () t)))
      (rove:ok (zerop (hash-table-count *logical-capture-arming*)))))

(rove:deftest test-logical-capture-gate-taints-write-admission
    (let* ((*logical-capture-xid-modes* (make-hash-table :test #'eql))
           (*logical-capture-arming* (make-hash-table :test #'eq))
           (*relation-writers* (make-hash-table :test #'eql))
           (*relation-readers* (make-hash-table :test #'eql))
           (*relation-builders* (make-hash-table :test #'eql))
           (*relation-build-groups* (make-hash-table :test #'eq))
           (*active-xids* (list 301))
           (*backend* (make-backend :xid 301)))
      (setf (gethash 301 *logical-capture-xid-modes*) :skip)
      (register-relation-writer 11 301)
      (rove:ok (eq :skip-written (gethash 301 *logical-capture-xid-modes*)))
      (rove:ok (handler-case (progn (call-with-logical-capture-armed (lambda () t)) nil)
                 (error () t)))
      (setf (gethash 301 *logical-capture-xid-modes*) :capture)
      (register-relation-accesses '(12) nil 301)
      (rove:ok (eq :capture-written (gethash 301 *logical-capture-xid-modes*)))))

(rove:deftest test-logical-copy-target-query-frame-boundary
    ;; Include the four-byte length and the final NUL in the frame limit.
    (let ((block (make-string 4096 :element-type 'base-char :initial-element #\a))
          (limit (- +max-query-message-size+ 5)))
      (flet ((measure (tail)
               (pg-client-query-plan-size
                (make-pg-client-query-plan
                 :writer (lambda (out)
                           (multiple-value-bind (whole rest) (floor (1- limit) (length block))
                             (loop repeat whole do (write-string block out))
                             (write-string block out :end rest))
                           (write-string tail out))))))
        (rove:ok (= limit (measure "a")))
        (rove:ok (rove:signals (measure "aa") 'simple-error))
        (rove:ok (rove:signals (measure "ż") 'simple-error)))))

(rove:deftest test-logical-bounded-utf8-and-frame-view
    (let* ((value (concatenate 'string (make-string 4095 :initial-element #\a)
                               (string (code-char #x1f642)) "ż"))
           (row #(73 0 0 0 7 78 0 1 116 0 0 0 1 65))
           (payload (make-array (+ 25 (length row)) :element-type '(unsigned-byte 8)
                                                    :initial-element 0))
           (runtime (make-logical-subscription-runtime :transaction-open-p t)))
      (rove:ok (= (logical-utf8-size-bounded value) (length (string->bytes value))))
      (replace payload row :start1 25)
      (let ((view (make-array (length row) :element-type '(unsigned-byte 8)
                                           :displaced-to payload :displaced-index-offset 25)))
        (rove:ok (equalp (logical-pgoutput-read-operation runtime view)
                         (list #\I 7 #("A")))))))
