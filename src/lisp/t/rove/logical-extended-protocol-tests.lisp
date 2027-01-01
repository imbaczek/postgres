;;;; logical-extended-protocol-tests.lisp -- Typed parameters and extended-query protocol.

(in-package #:pg)

(rove:deftest ordered-scan-template-requires-literal-limit
    (let ((*query-parameter-types* #(:int8)))
      (flet ((eligible (tail)
               (let* ((ast (first (parse-statements
                                   (concatenate 'string "select k from tab where k >= 1 order by " tail))))
                      (limit (prepare-select-row-count (getf ast :limit) "LIMIT")))
                 (ordered-literal-scan-p
                  ast (list :where '(:binop ">=" (:col 1 :type :int4) (:const 1 :type :int4))
                            :order '(((:sort-output 1) . t)) :limit limit)))))
        (rove:ok (eligible "k desc"))
        (rove:ok (eligible "k desc limit 3"))
        (rove:ok (eligible "k desc limit 3.0"))
        (rove:ok (not (eligible "k desc limit 1 + 2")))
        (rove:ok (not (eligible "k desc limit $1")))
        (rove:ok (not (eligible "k + 0 desc limit 3"))))))

(rove:deftest test-typed-parameter-expressions
    (let* ((tokens (tokenize "$1 + $2"))
           (*query-parameter-types* #(:int4 :text))
           (*query-parameter-values* (vector 17 "hello")))
      (rove:ok (eq (token-kind (svref tokens 0)) :parameter))
      (rove:ok (= (token-value (svref tokens 0)) 1))
      (let ((first (analyze-expr '(:parameter 1) nil))
            (second (analyze-expr '(:parameter 2) nil)))
        (rove:ok (eq (expr-type first) :int4))
        (rove:ok (= (eval-expr first nil) 17))
        (rove:ok (string= (eval-expr second nil) "hello"))
        (setf (aref *query-parameter-values* 1) +null+)
        (rove:ok (eq (eval-expr second nil) +null+))))
  (let ((*query-parameter-types* nil))
    (rove:ok (signals-sqlstate-p "42P02" (analyze-expr '(:parameter 1) nil)))))

(rove:deftest test-typed-parameter-query-plan-reuses-bindings
    (let* ((*query-parameter-types* #(:int4 :text))
           (*query-parameter-values* (vector 3 "one"))
           (plan (plan-select-query (first (parse-statements "select $1, $2"))))
           (rows nil))
      (map-query-plan-rows plan nil (lambda (row) (push (copy-seq (car row)) rows)))
      (setf *query-parameter-values* (vector 8 +null+))
      (map-query-plan-rows plan nil (lambda (row) (push (copy-seq (car row)) rows)))
      (rove:ok (equalp (nreverse rows) (list (vector 3 "one") (vector 8 +null+)))))
  (rove:ok (handler-case (progn (tokenize "$1junk") nil) (error () t)))
  (rove:ok (signals-sqlstate-p "42P02" (analyze-expr '(:parameter 0) nil))))

(defun logical-test-extended-statement-start
    (registration &optional (advance-command-p *statement-command-start-advance-p*))
  "Supply an owned snapshot without starting storage or XID wraparound machinery."
  (when advance-command-p (incf (backend-command-id *backend*)))
  (let ((snapshot (make-snapshot-struct
                   :xmin 10 :xmax 10 :xip nil
                   :curcid (backend-command-id *backend*))))
    (sb-thread:with-mutex (*xid-lock*)
      (register-active-snapshot snapshot registration))
    snapshot))

(rove:deftest sync-retires-portals-once-at-transaction-end
    (let* ((*backend* (make-backend))
           (*extended-query-state* (extended-query-state-for-backend *backend*))
           (*query-execution-owners* (make-hash-table :test #'eq))
           (portals (extended-query-state-portals *extended-query-state*))
           (clear (symbol-function 'extended-clear-portals-for-backend))
           (calls 0))
      (unwind-protect
           (with-open-stream (out (make-broadcast-stream))
             (setf (symbol-function 'extended-clear-portals-for-backend)
                   (lambda (&rest args) (incf calls) (apply clear args)))
             (set-backend-state *backend* :in-progress)
             (setf (gethash "p" portals) (make-extended-portal))
             (setf (extended-query-state-implicit-p *extended-query-state*) t)
             (extended-apply-operation out '(:sync) #())
             (rove:ok (eq :idle (backend-state *backend*)))
             (rove:ok (not (extended-query-state-implicit-p *extended-query-state*)))
             (rove:ok (zerop (hash-table-count portals)))
             (rove:ok (= 1 calls))
             ;; An idle Sync must still clean up without a commit.
             (setf (gethash "q" portals) (make-extended-portal))
             (extended-apply-operation out '(:sync) #())
             (rove:ok (zerop (hash-table-count portals)))
             (rove:ok (= 2 calls)))
        (setf (symbol-function 'extended-clear-portals-for-backend) clear))))

(rove:deftest test-extended-dml-bind-and-sync
    (let* ((*extended-query-state* (make-extended-query-state))
           (*backend* (make-backend))
           (*active-snapshots* 0)
           (*active-snapshot-set* (make-hash-table :test #'eq))
           (original-start (symbol-function 'statement-start))
           (path (merge-pathnames (format nil "pg-extended-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (original-execute (symbol-function 'execute-statement))
           (original-prepare (symbol-function 'prepare-dml-subqueries))
           (original-commit (symbol-function 'commit-transaction))
           (original-wrap (symbol-function 'prepare-xid-wraparound-for-statement))
           (original-register (symbol-function 'register-dml-subquery-relations))
           (*recovery-reader-xids* (make-hash-table :test #'eql))
           (prepared (list :table (make-pg-class :name "t" :relfilenode 42)))
           (preparations nil) (admitted nil) (observed nil) (committed nil))
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                     :if-exists :supersede)
             (setf (symbol-function 'statement-start) #'logical-test-extended-statement-start
                   (symbol-function 'prepare-dml-subqueries)
                   (lambda (ast &key defer-inference-p)
                     (declare (ignore ast))
                     (push defer-inference-p preparations)
                     prepared)
                   (symbol-function 'prepare-xid-wraparound-for-statement)
                   (lambda (backend) (declare (ignore backend)))
                   (symbol-function 'register-dml-subquery-relations)
                   (lambda (plan &optional xid)
                     (setf admitted plan)
                     (values (getf plan :table) 42 xid nil))
                   (symbol-function 'execute-statement)
                   (lambda (stream ast)
                     (declare (ignore stream))
                     (rove:ok (eq (car *dml-bound-preparation*) ast))
                     (rove:ok (eq (cdr *dml-bound-preparation*) prepared))
                     (setf observed (list *query-parameter-types* *query-parameter-values*)))
                   (symbol-function 'commit-transaction)
                   (lambda () (setf committed t) (set-backend-state *backend* :idle)))
             (extended-apply-operation out '(:parse "" "insert into t values ($1, $2)" (23 25)) #())
             (rove:ok (= 1 (backend-command-id *backend*)))
             (rove:ok (zerop *active-snapshots*))
             (extended-apply-operation out '(:bind "" "" (0) ((0 . 2) (2 . 5)) ())
                                       (string->bytes "42hello"))
             (rove:ok (eq admitted prepared))
             (rove:ok (equal preparations '(nil t)))
             (rove:ok (null observed))
             (extended-apply-operation out '(:execute "" 0) #())
             (rove:ok (equalp (second observed) #(42 "hello")))
             (rove:ok (not committed))
             (extended-apply-operation out '(:sync) #())
             (rove:ok committed)
             (rove:ok (eq :idle (backend-state *backend*))))
        (extended-clear-portals-for-backend *backend*)
        (setf (symbol-function 'statement-start) original-start
              (symbol-function 'prepare-dml-subqueries) original-prepare
              (symbol-function 'execute-statement) original-execute
              (symbol-function 'commit-transaction) original-commit
              (symbol-function 'prepare-xid-wraparound-for-statement) original-wrap
              (symbol-function 'register-dml-subquery-relations) original-register)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-extended-query-cycle-deadline-survives-frames
    (let* ((*backend* (make-backend))
           (*extended-query-state*
             (make-extended-query-state :in-cycle-p t
                                        :statement-deadline (1- (get-internal-real-time))))
           (path (merge-pathnames (format nil "pg-timeout-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (types nil))
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (handle-extended-query-frame out (char-code #\H) #(0 0 0 4) #()))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (loop for (type length payload) = (multiple-value-list (read-message-frame in))
                     while type do (push (code-char type) types)))
             (rove:ok (member #\E types))
             (rove:ok (extended-query-state-ignore-until-sync *extended-query-state*))
             (rove:ok (null (extended-query-state-statement-deadline *extended-query-state*))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest extended-frame-dispatch-follows-complete-validation
    (loop for (type kind . bytes) in '((#\P :parse 0 0 0 0)
                                       (#\B :bind 0 0 0 0 0 0 0 0)
                                       (#\E :execute 0 0 0 0 0)
                                       (#\C :close 83 0)
                                       (#\D :describe 80 0)
                                       (#\S :sync)
                                       (#\H :flush))
          do (let ((calls 0))
               (flet ((dispatch (operation)
                        (incf calls)
                        (first operation))
                      (payload (data)
                        (make-array (length data) :element-type '(unsigned-byte 8)
                                                  :initial-contents data)))
                 (dolist (invalid (cons (append bytes '(99))
                                        (when (member type '(#\P #\B #\E))
                                          (list (butlast bytes)))))
                   (rove:ok (handler-case
                                (progn
                                  (call-with-parsed-extended-frame type (payload invalid) #'dispatch)
                                  nil)
                              (pg-error (condition)
                                (and (fatal-error-p condition)
                                     (string= (pg-error-sqlstate condition) "08P01"))))))
                 (rove:ok (zerop calls))
                 (rove:ok (eq kind (call-with-parsed-extended-frame type (payload bytes) #'dispatch)))
                 (rove:ok (= 1 calls))))))

(rove:deftest test-extended-malformed-frame-precedes-timeout
    (let* ((*backend* (make-backend))
           (*extended-query-state*
             (make-extended-query-state :in-cycle-p t
                                        :statement-deadline (1- (get-internal-real-time))))
           (path (merge-pathnames (format nil "pg-malformed-timeout-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory))))
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
             (rove:ok (handler-case
                          (progn (handle-extended-query-frame out (char-code #\H) #(0 0 0 3) nil) nil)
                        (pg-error (condition)
                          (and (fatal-error-p condition)
                               (string= (pg-error-sqlstate condition) "08P01")))))
             (rove:ok (zerop (file-position out))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest simple-query-terminator-boundaries
    (flet ((check (payload valid-p)
             (let ((header (u32-to-bytes (+ 4 (length payload)))))
               (rove:ok (eq valid-p (not (simple-query-frame-needs-drain-p header payload))))
               (rove:ok
                (handler-case
                    (let ((message (decode-frontend-message (char-code #\Q) header payload)))
                      (and valid-p
                           (string= (query-string message)
                                    (make-string (1- (length payload)) :initial-element #\x))))
                  (pg-error (condition)
                    (and (not valid-p) (fatal-error-p condition)
                         (string= (pg-error-sqlstate condition) "08P01"))))))))
      (check #() nil)
      (dolist (end '(0 1 15 16 31 32 63 64 65535))
        (let ((payload (make-array (1+ end) :element-type '(unsigned-byte 8)
                                            :initial-element (char-code #\x))))
          (check payload nil)
          (setf (aref payload end) 0)
          (check payload t)
          (when (plusp end)
            (setf (aref payload (1- end)) 0)
            (check payload nil))))
      (let ((payload (make-array 4 :element-type '(unsigned-byte 8)
                                   :initial-contents '(120 120 0 0) :fill-pointer 2)))
        (check payload nil)
        (setf (fill-pointer payload) 3)
        (check payload t)
        (setf (fill-pointer payload) 4)
        (check payload nil))))

(rove:deftest backend-message-framing-preserves-active-payload-length
    (let ((*backend* nil)
          (payload (make-array 260 :element-type '(unsigned-byte 8)
                                   :fill-pointer 260 :initial-element 255))
          (sizes '(0 59 60 1 256 0)))
      (uiop:with-temporary-file (:stream out :direction :io :element-type '(unsigned-byte 8))
        (dolist (size sizes)
          (setf (fill-pointer payload) size)
          (dotimes (i size) (setf (aref payload i) i))
          (write-message out #\d payload))
        (file-position out 0)
        (dolist (size sizes)
          (multiple-value-bind (type length-bytes bytes) (read-message-frame out)
            (rove:ok (eql type (char-code #\d)))
            (rove:ok (= (bytes-to-u32 length-bytes 0) (+ 4 size)))
            (rove:ok (and (= size (length bytes))
                          (loop for i below size always (= (aref bytes i) i))))))
        (rove:ok (null (read-byte out nil nil))))))

(rove:deftest short-header-cannot-reuse-previous-frame-length
    ;; An empty CopyData frame leaves 4 in the header. Reusing its last
    ;; byte would turn a truncated Terminate into a valid disconnect.
    (dotimes (received 5)
      (let ((*backend* (make-backend))
            (*extended-query-state* (make-extended-query-state)))
        (uiop:with-temporary-file (:stream stream :direction :io :element-type '(unsigned-byte 8))
          (write-byte (char-code #\d) stream)
          (write-sequence (u32-to-bytes 4) stream)
          (write-byte (char-code #\X) stream)
          (write-sequence (u32-to-bytes 4) stream :end received)
          (file-position stream 0)
          (rove:ok (eq (if (= received 4) :terminated :truncated)
                       (handler-case
                           (progn (backend-loop stream) :terminated)
                         (pg-error (condition)
                           (when (and (fatal-error-p condition)
                                      (string= (pg-error-sqlstate condition) "08P01"))
                             :truncated)))))))))

(rove:deftest backend-frame-body-reuse-requires-complete-input
    (let* ((*backend* (make-backend))
           (header (make-array 4 :element-type '(unsigned-byte 8)))
           (bodies (make-array 256 :initial-element nil))
           (body (make-array 256 :element-type '(unsigned-byte 8) :initial-element 7)))
      (setf (backend-activity-wait-event *backend*) :btree)
      (uiop:with-temporary-file (:stream stream :direction :io :element-type '(unsigned-byte 8))
        (flet ((emit (type size available)
                 (write-byte (char-code type) stream)
                 (write-sequence (u32-to-bytes (+ size 4)) stream)
                 (write-sequence body stream :end available))
               (read-body ()
                 (nth-value 2 (read-backend-frame stream header bodies))))
          (emit #\B 255 255)
          (emit #\d 255 255)
          (emit #\E 256 256)
          (fill body 8)
          (emit #\B 255 255)
          (emit #\E 255 254)
          (file-position stream 0)
          (let ((first (read-body)) (copy (read-body)))
            (rove:ok (and (= 255 (length first)) (= 7 (aref first 254))))
            (rove:ok (= 256 (length (read-body))))
            (rove:ok (and (eq first (read-body)) (= 8 (aref first 254))))
            (rove:ok (= 7 (aref copy 254)) "CopyData retains its own bytes")
            (rove:ok (null (read-body)) "short Execute cannot inherit the last Bind byte")
            (rove:ok (eq :btree (backend-activity-wait-event *backend*))))))))

(rove:deftest empty-extended-field-consumes-only-its-terminator
    (let ((payload (make-array 5 :element-type '(unsigned-byte 8)
                                 :initial-contents '(65 0 0 66 0))))
      (multiple-value-bind (name next) (read-wire-cstring payload 2)
        (rove:ok (string= name ""))
        (rove:ok (= next 3))
        (multiple-value-bind (following end) (read-wire-cstring payload next)
          (rove:ok (string= following "B"))
          (rove:ok (= end (length payload)))
          (rove:ok (rove:signals (read-wire-cstring payload end) 'error))))))

(rove:deftest test-extended-bind-rejects-text-nul-and-accepts-binary-bytea
    (let* ((*extended-query-state* (make-extended-query-state))
           (*backend* (make-backend))
           (path (merge-pathnames (format nil "pg-bind-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (statement (make-extended-statement :types #(25)))
           (payload (coerce #(65 0 66) '(vector (unsigned-byte 8)))))
      (setf (gethash "s" (extended-query-state-statements *extended-query-state*)) statement)
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
             (rove:ok (signals-sqlstate-p "22021" (extended-apply-operation out '(:bind "p" "s" (0) ((0 . 3)) ())
                                                                            payload)))
             (rove:ok (null (gethash "p" (extended-query-state-portals *extended-query-state*))))
             (dolist (invalid '(#(255) #(195) #(192 128) #(237 160 128)))
               (rove:ok (signals-sqlstate-p "22021" (extended-apply-operation
                                                     out (list :bind "p" "s" '(0)
                                                               (list (cons 0 (length invalid))) nil)
                                                     (coerce invalid '(vector (unsigned-byte 8))))))
               (rove:ok (null (gethash "p" (extended-query-state-portals *extended-query-state*)))))
             (setf (extended-statement-types statement) #(17))
             (extended-apply-operation out '(:bind "p" "s" (1) ((0 . 3)) ()) payload)
             (rove:ok (equalp (aref (extended-portal-values
                                     (gethash "p" (extended-query-state-portals *extended-query-state*))) 0)
                              #(65 0 66))))
        (when (probe-file path) (delete-file path)))))

(cl-spec:defproperty integer-bind-roundtrips-signed-values
    ((value (range integer -9223372036854775808 9223372036854775807)))
  (:about decode-extended-bind-parameters)
  (:trials (:normal 200))
  (loop for type in '(:int2 :int4 :int8)
        for bits in '(16 32 64)
        for sign = (ash 1 (1- bits))
        for signed = (- (mod value (* 2 sign)) sign)
        for bytes = (string->bytes (format nil "9~D8" signed))
        always (= signed (aref (decode-extended-bind-parameters
                                (vector type) nil (list (cons 1 (- (length bytes) 2))) bytes)
                               0))))

(rove:deftest integer-bind-fields-preserve-width-and-errors
    (unit-check-property 'integer-bind-roundtrips-signed-values)
  (labels ((decode (type text)
             (let ((bytes (string->bytes text)))
               (aref (decode-extended-bind-parameters
                      (vector type) '(0) (list (cons 0 (length bytes))) bytes)
                     0)))
           (state (type text)
             (handler-case (progn (decode type text) nil)
               (pg-error (condition) (pg-error-sqlstate condition)))))
    (loop for type in '(:int2 :int4 :int8)
          for bits in '(16 32 64)
          for limit = (ash 1 (1- bits))
          do (dolist (n (list (- limit) 0 (1- limit)))
               (rove:ok (= n (decode type (format nil "~D" n)))))
             (dolist (n (list (1- (- limit)) limit))
               (rove:ok (equal "22003" (state type (format nil "~D" n)))))
             (rove:ok (= 31 (decode type " +0x1_f ")))
             (rove:ok (= 0 (decode type "-00000000000000000000")))
             (rove:ok (equal "22P02" (state type "-")))
             (rove:ok (equal "22P02" (state type "１２")))
             (rove:ok (equal "22021" (state type (format nil "1~C2" (code-char 0))))))))

(rove:deftest bind-text-decoding-respects-field-boundaries
    (dolist (text (list "" (make-string 127 :initial-element #\a) "é€😀"))
      (let* ((bytes (string->bytes (concatenate 'string "x" text "y")))
             (end (1- (length bytes))))
        (setf (aref bytes 0) 255 (aref bytes end) 0)
        (let ((decoded (decode-extended-parameter-text bytes 1 end)))
          (when (= (length text) 127)
            (rove:ok (typep decoded 'simple-base-string) "ASCII Bind data uses compact storage"))
          (fill bytes 0)
          (rove:ok (string= text decoded) "the decoded field survives input buffer reuse"))))
  (let ((bytes (string->bytes "x€")))
    (rove:ok (handler-case
                 (progn (decode-extended-parameter-text bytes 1 3) nil)
               (pg-error (condition)
                 (and (string= (pg-error-sqlstate condition) "22021")
                      (string= (pg-error-message condition)
                               "invalid byte sequence for encoding \"UTF8\": 0xe2 0x82"))))
             "the next byte cannot complete a truncated field")))

(rove:deftest test-extended-bind-in-aborted-transaction-does-not-convert
    (let* ((*extended-query-state* (make-extended-query-state))
           (*backend* (make-backend :state :aborted :explicit t))
           (path (merge-pathnames (format nil "pg-bind-aborted-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory))))
      (setf (gethash "s" (extended-query-state-statements *extended-query-state*))
            (make-extended-statement :types #(:int4)))
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
             (rove:ok (signals-sqlstate-p "25P02" (extended-apply-operation out '(:bind "p" "s" (0) ((0 . 3)) ())
                                                                            (string->bytes "bad"))))
             (rove:ok (null (gethash "p" (extended-query-state-portals *extended-query-state*)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-extended-bind-spool-lifetime-and-short-read
    (let* ((path (merge-pathnames (format nil "pg-bind-spool-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (contents (make-array 70000 :element-type '(unsigned-byte 8) :initial-element 173))
           (retained nil))
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (write-sequence contents out))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (call-with-extended-bind-spool
                in (length contents)
                (lambda (spool crc)
                  (declare (ignore crc))
                  (setf retained spool)
                  (let ((actual (make-array (length contents) :element-type '(unsigned-byte 8))))
                    (rove:ok (= (read-sequence actual spool) (length contents)))
                    (rove:ok (equalp contents actual))))))
             (rove:ok (not (open-stream-p retained)))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (rove:ok (handler-case
                            (progn (call-with-extended-bind-spool in (1+ (length contents))
                                                                  (lambda (spool crc) (declare (ignore spool crc))))
                                   nil)
                          (error () t)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-extended-bind-spool-parser-matches-vector
    (let* ((path (merge-pathnames (format nil "pg-bind-parser-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (payload (make-payload)))
      (payload-push-cstring payload "portal")
      (payload-push-cstring payload "statement")
      (payload-push-u16 payload 1)
      (payload-push-u16 payload 0)
      (payload-push-u16 payload 3)
      (payload-push-u32 payload 3)
      (payload-push payload (string->bytes "abc"))
      (payload-push-u32 payload #xffffffff)
      (payload-push-u32 payload 6)
      (payload-push payload (string->bytes "-32768"))
      (payload-push-u16 payload 0)
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (write-sequence payload out))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (call-with-extended-bind-spool
                in (length payload)
                (lambda (stream crc)
                  (let* ((spool (make-extended-bind-spool :stream stream :size (length payload) :crc crc))
                         (parsed (extended-parse-bind-spool spool))
                         (range (first (fifth parsed))))
                    (rove:ok (equal parsed (call-with-parsed-extended-frame #\B payload #'copy-list)))
                    (rove:ok (equalp (decode-extended-bind-parameters
                                      #(25 23 21) (fourth parsed) (fifth parsed) spool t)
                                     (vector "abc" +null+ -32768)))
                    (rove:ok (equalp (extended-bind-spool-field spool range) (string->bytes "abc"))))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-extended-bind-spool-integrity-before-portal
    (let* ((*extended-query-state* (make-extended-query-state))
           (*backend* (make-backend))
           (input-path (merge-pathnames (format nil "pg-bind-in-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory)))
           (output-path (merge-pathnames (format nil "pg-bind-out-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory)))
           (payload (make-payload)))
      (setf (gethash "s" (extended-query-state-statements *extended-query-state*))
            (make-extended-statement :types #(:text)))
      (payload-push-cstring payload "p")
      (payload-push-cstring payload "s")
      (payload-push-u16 payload 0)
      (payload-push-u16 payload 1)
      (payload-push-u32 payload 3)
      (payload-push payload (string->bytes "abc"))
      (payload-push-u16 payload 0)
      (unwind-protect
           (progn
             (with-open-file (out input-path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (write-sequence payload out))
             (with-open-file (in input-path :direction :input :element-type '(unsigned-byte 8))
               (with-open-file (out output-path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
                 (call-with-extended-bind-spool
                  in (length payload)
                  (lambda (stream crc)
                    (let* ((spool (make-extended-bind-spool :stream stream :size (length payload) :crc crc))
                           (operation (extended-parse-bind-spool spool)))
                      (extended-verify-bind-spool spool)
                      (file-position stream (car (first (fifth operation))))
                      (write-byte 120 stream)
                      (finish-output stream)
                      (rove:ok (handler-case (progn (extended-apply-operation out operation spool) nil)
                                 (error () t)))
                      (rove:ok (null (gethash "p" (extended-query-state-portals *extended-query-state*))))
                      (rove:ok (zerop (file-position out)))))))))
        (when (probe-file input-path) (delete-file input-path))
        (when (probe-file output-path) (delete-file output-path)))))

(rove:deftest test-extended-bind-spool-corruption-handler-sync
    (let* ((*extended-query-state* (make-extended-query-state))
           (*backend* (make-backend))
           (path (merge-pathnames (format nil "pg-bind-handler-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory)))
           (payload (make-payload)))
      (setf (gethash "s" (extended-query-state-statements *extended-query-state*))
            (make-extended-statement :types #(:text)))
      (payload-push-cstring payload "p")
      (payload-push-cstring payload "s")
      (payload-push-u16 payload 0)
      (payload-push-u16 payload 1)
      (payload-push-u32 payload 3)
      (payload-push payload (string->bytes "abc"))
      (payload-push-u16 payload 0)
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (write-sequence payload out))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (call-with-extended-bind-spool
                in (length payload)
                (lambda (stream crc)
                  (let ((spool (make-extended-bind-spool :stream stream :size (length payload) :crc crc)))
                    (file-position stream (- (length payload) 5))
                    (write-byte 120 stream)
                    (finish-output stream)
                    (with-open-file (out path :direction :io :element-type '(unsigned-byte 8) :if-exists :supersede)
                      (handle-extended-query-frame out (char-code #\B) (u32-to-bytes (+ 4 (length payload))) spool)
                      (rove:ok (extended-query-state-ignore-until-sync *extended-query-state*))
                      (dispatch-frontend-frame out (char-code #\E) #(0 0 0 4) #())
                      (handle-extended-query-frame out (char-code #\S) #(0 0 0 4) #())
                      (rove:ok (not (extended-query-state-ignore-until-sync *extended-query-state*)))
                      (rove:ok (zerop (hash-table-count (extended-query-state-portals *extended-query-state*))))
                      (finish-output out)
                      (file-position out 0)
                      (let ((types (loop for type = (read-byte out nil nil)
                                         while type
                                         collect type
                                         do (multiple-value-bind (length got) (read-exact-bytes out 4)
                                              (declare (ignore got))
                                              (read-exact-bytes out (- (bytes-to-u32 length 0) 4))))))
                        (rove:ok (= (first types) (char-code #\E)))
                        (rove:ok (= (car (last types)) (char-code #\Z)))
                        (rove:ok (not (member (char-code #\2) types))))))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest prepared-activity-retains-one-bounded-query
    (let* ((*backend* (make-backend :startup-user "postgres"))
           (*extended-query-state* (make-extended-query-state))
           (sql (concatenate 'string "--" (make-string 1100 :initial-element #\λ))))
      (uiop:with-temporary-file (:stream out :direction :io :element-type '(unsigned-byte 8))
        (extended-apply-parse out *extended-query-state* (list :parse "s" sql nil))
        (let* ((statement (gethash "s" (extended-query-state-statements *extended-query-state*)))
               (text (extended-statement-activity-text statement)))
          (rove:ok (eq text (backend-activity-query *backend*)))
          (rove:ok (string= text sql :end2 1024))
          (setf (char sql 2) #\X)
          (rove:ok (char= (char text 2) #\λ))
          (publish-backend-activity-query *backend* "prior" :queryid 42)
          (extended-apply-bind out *extended-query-state* '(:bind "p" "s" nil nil nil) #())
          (rove:ok (eq text (backend-activity-query *backend*)))
          (rove:ok (null (backend-activity-queryid *backend*)))
          (setf (backend-activity-query-start *backend*) 0)
          (publish-extended-portal-activity
           (gethash "p" (extended-query-state-portals *extended-query-state*)))
          (rove:ok (eq text (backend-activity-query *backend*)))
          (rove:ok (plusp (backend-activity-query-start *backend*)))))))

(rove:deftest test-extended-reused-bind-starts-transaction-clock
    (let* ((*backend* (make-backend))
           (*extended-query-state* (make-extended-query-state))
           (path (merge-pathnames (format nil "pg-bind-clock-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory))))
      (setf (gethash "s" (extended-query-state-statements *extended-query-state*))
            (make-extended-statement :types #(1184)))
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
             (extended-apply-operation out '(:bind "p" "s" (0) ((0 . 3)) ()) (string->bytes "now"))
             (rove:ok (eq (backend-state *backend*) :in-progress))
             (rove:ok (extended-query-state-implicit-p *extended-query-state*))
             (rove:ok (not (extended-query-state-executed-in-cycle-p *extended-query-state*)))
             (rove:ok (= (aref (extended-portal-values
                                (gethash "p" (extended-query-state-portals *extended-query-state*))) 0)
                         (- (backend-transaction-start-unix-microseconds *backend*) 946684800000000))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest sql-deallocate-all-preserves-bound-and-unnamed-state
    (let* ((*backend* (make-backend))
           (state (extended-query-state-for-backend *backend*))
           (statement (make-extended-statement :types #()))
           (unnamed (make-extended-statement :types #()))
           (portal (make-extended-portal :statement statement :values #()))
           (other (extended-query-state-for-backend (make-backend)))
           (statements (extended-query-state-statements state))
           (path (merge-pathnames (format nil "pg-deallocate-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory))))
      (setf (gethash "plan" statements) statement
            (gethash "" statements) unnamed
            (gethash "portal" (extended-query-state-portals state)) portal
            (gethash "plan" (extended-query-state-statements other)) statement)
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
             (exec-deallocate out (first (parse-statements "DEALLOCATE PREPARE ALL")))
             (rove:ok (not (gethash "plan" statements)))
             (rove:ok (eq unnamed (gethash "" statements)))
             (rove:ok (eq statement
                          (extended-portal-statement (gethash "portal" (extended-query-state-portals state)))))
             (rove:ok (eq statement (gethash "plan" (extended-query-state-statements other))))
             (rove:ok (equal (getf (first (parse-statements "DEALLOCATE PREPARE")) :name)
                             "prepare"))
             (dolist (sql '("DEALLOCATE" "DEALLOCATE \"\"" "DEALLOCATE PREPARE \"\""))
               (rove:ok (signals-sqlstate-p "42601" (parse-statements sql))))
             (rove:ok (signals-sqlstate-p "26000" (exec-deallocate out (first (parse-statements "DEALLOCATE plan"))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-extended-failed-unnamed-parse-preserves-portal
    (let* ((*extended-query-state* (make-extended-query-state))
           (*backend* (make-backend))
           (prior (make-extended-statement :types #(:int4)))
           (portal (make-extended-portal :statement prior :values #(42)))
           (path (merge-pathnames (format nil "pg-parse-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory))))
      (setf (gethash "" (extended-query-state-statements *extended-query-state*)) prior
            (gethash "" (extended-query-state-portals *extended-query-state*)) portal)
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
             (rove:ok (handler-case
                          (progn (extended-apply-operation out '(:parse "" "invalid nonsense" ()) #()) nil)
                        (error () t)))
             (rove:ok (null (gethash "" (extended-query-state-statements *extended-query-state*))))
             (rove:ok (eq portal (gethash "" (extended-query-state-portals *extended-query-state*)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-extended-implicit-begin-preserves-xid-and-read-only
    (let* ((*backend* (make-backend :state :in-progress :implicit-query-block t :xid 97))
           (path (merge-pathnames (format nil "pg-begin-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory))))
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
             (command-begin out '(:type :begin :read-only t))
             (rove:ok (backend-explicit *backend*))
             (rove:ok (backend-read-only *backend*))
             (rove:ok (not (backend-implicit-query-block *backend*)))
             (rove:ok (= (backend-xid *backend*) 97)))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-extended-mixed-commit-failure-defers-final-tag
    (dolist (case '(("select 1; select 2" (#\C #\E #\Z))
                    ("select 1" (#\E #\Z))
                    ("" (#\E #\Z))))
      (let* ((*backend* (make-backend :state :in-progress :implicit-query-block t))
             (*extended-query-state* (make-extended-query-state :implicit-p t :in-cycle-p t
                                                                :executed-in-cycle-p t))
             (path (merge-pathnames (format nil "pg-mixed-error-~d-~d" (sb-posix:getpid) (random 1000000))
                                    (uiop:temporary-directory)))
             (original-execute (symbol-function 'execute-statement))
             (original-commit (symbol-function 'commit-transaction))
             (original-abort (symbol-function 'abort-transaction))
             (original-restore (symbol-function 'restore-session-settings))
             (query (first case))
             (aborted nil) (types nil))
        (unwind-protect
             (progn
               (setf (symbol-function 'execute-statement)
                     (lambda (stream ast) (declare (ignore ast)) (send-command-complete stream "SELECT 1"))
                     (symbol-function 'commit-transaction) (lambda () (error "injected commit failure"))
                     (symbol-function 'abort-transaction) (lambda () (setf aborted t) (set-backend-state *backend* :idle))
                     (symbol-function 'restore-session-settings) (lambda (&rest ignored) (declare (ignore ignored))))
               (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
                 (let* ((bytes (string->bytes query))
                        (payload (make-array (1+ (length bytes)) :element-type '(unsigned-byte 8)
                                                                 :initial-element 0)))
                   (replace payload bytes)
                   (handle-extended-implicit-simple-query out (char-code #\Q)
                                                          (u32-to-bytes (+ 4 (length payload))) payload)))
               (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
                 (loop for (type length payload) = (multiple-value-list (read-message-frame in))
                       while type do (push (code-char type) types)))
               (rove:ok aborted)
               (rove:ok (not (extended-query-state-implicit-p *extended-query-state*)))
               (rove:ok (not (extended-query-state-in-cycle-p *extended-query-state*)))
               (rove:ok (not (extended-query-state-executed-in-cycle-p *extended-query-state*)))
               (rove:ok (equal (remove #\S (nreverse types)) (second case)) (format nil "commit failure after ~s" query)))
          (setf (symbol-function 'execute-statement) original-execute
                (symbol-function 'commit-transaction) original-commit
                (symbol-function 'abort-transaction) original-abort
                (symbol-function 'restore-session-settings) original-restore)
          (when (probe-file path) (delete-file path))))))

(rove:deftest test-large-quoted-token-exact-decoding
    (dolist (entry (list (list "''" #\' "" 2)
                         (list "'a''🙂''b' tail" #\' "a'🙂'b" 9)
                         (list "\"a\"\"b\" tail" #\" "a\"b" 6)
                         (list (concatenate 'string "'" (make-string 1000000 :initial-element #\x)
                                            "''🙂'")
                               #\' (concatenate 'string (make-string 1000000 :initial-element #\x) "'🙂")
                               1000005)))
      (destructuring-bind (sql delimiter expected end) entry
        (multiple-value-bind (value position) (scan-quoted-text sql 0 delimiter)
          (rove:ok (string= value expected))
          (rove:ok (= position end)))))
  (rove:ok (handler-case (progn (scan-quoted-text "'bad''" 0 #\') nil) (error () t)))
  (rove:ok (handler-case (progn (scan-quoted-text "\"bad" 0 #\") nil) (error () t))))

(rove:deftest test-quoted-token-positions-and-bit-errors
    (let ((tokens (tokenize "b'101' \"a\"\"b\" 'a''b'")))
      (rove:ok (eq (token-kind (svref tokens 0)) :bit-string))
      (rove:ok (string= (token-value (svref tokens 0)) "b101"))
      (rove:ok (= (token-pos (svref tokens 0)) 0))
      (rove:ok (string= (token-value (svref tokens 1)) "a\"b"))
      (rove:ok (= (token-pos (svref tokens 1)) 7))
      (rove:ok (string= (token-value (svref tokens 2)) "a'b"))
      (rove:ok (= (token-pos (svref tokens 2)) 14)))
  (rove:ok (handler-case
               (progn (tokenize "b'101") nil)
             (error (condition) (search "unterminated quoted string" (princ-to-string condition))))))

(cl-spec:defproperty dollar-quoted-token-preserves-verbatim-body
    ((tag-index (range integer 0 4)) (body-index (range integer 0 4)))
  (:about scan-dollar-quoted-text tokenize)
  (:trials (:normal 100))
  (let* ((tag (nth tag-index '("" "Tag" "_a12" "é" "aB")))
         (body (nth body-index
                    (list "" "plain" "'quoted'; -- comment" "$different$ $1 $tag$ tail"
                          (format nil "BEGIN~%PERFORM 'a\\b';~%END;"))))
         (opening (format nil "$~a$" tag))
         (sql (concatenate 'string "SELECT " opening body opening "; $2"))
         (tokens (tokenize sql))
         (literal (svref tokens 1)))
    (and (= 5 (length tokens))
         (eq :string (token-kind literal))
         (= 7 (token-pos literal))
         (string= body (token-value literal))
         (eq :parameter (token-kind (svref tokens 3)))
         (= 2 (token-value (svref tokens 3))))))

(rove:deftest dollar-quoted-strings-preserve-content-and-parameters
    (unit-check-property 'dollar-quoted-token-preserves-verbatim-body))

(rove:deftest dollar-quoted-delimiters-are-exact-and-errors-point-to-opening
    (let ((tokens (tokenize "SELECT $Tag$a$tag$b$Tag$, ident$tag$;")))
      (rove:ok (string= "a$tag$b" (token-value (svref tokens 1))))
      (rove:ok (string= "ident$tag$" (token-value (svref tokens 3)))))
  (dolist (entry '(("SELECT $$unterminated" . 8) ("SELECT $Tag$x$tag$" . 8)
                   ("SELECT $1$x$1$" . 10) ("SELECT $a-b$x$a-b$" . 8)))
    (rove:ok
     (handler-case (progn (tokenize (car entry)) nil)
       (pg-error (condition)
         (and (string= "42601" (pg-error-sqlstate condition))
              (= (cdr entry) (pg-error-position condition))))))))

(rove:deftest dollar-quote-closing-delimiter-can-overlap-a-trailing-dollar
    (multiple-value-bind (body end) (scan-dollar-quoted-text "$$a$$$" 0)
      (rove:ok (string= "a" body))
      (rove:ok (= 5 end))))

(rove:deftest test-select-streamed-datarow-matches-legacy
    (let* ((base (format nil "pg-select-row-~d-~d" (sb-posix:getpid) (random 1000000)))
           (path-a (merge-pathnames (concatenate 'string base "-a") (uiop:temporary-directory)))
           (path-b (merge-pathnames (concatenate 'string base "-b") (uiop:temporary-directory)))
           (bytes (make-array 5 :element-type '(unsigned-byte 8) :initial-contents '(0 92 127 128 255)))
           (values (vector +null+ nil "🙂é" (concatenate 'string (make-string 4095 :initial-element #\x) "🙂")
                           bytes (sql-jsonb-input "{\"b\": [1.00, null], \"a\": \"🙂\"}")))
           (targets (mapcar (lambda (type) (list :type type)) '(:int4 :bool :text :text :bytea :jsonb))))
      (unwind-protect
           (progn
             (dolist (field-count '(3 6))
               (let ((row (subseq values 0 field-count))
                     (columns (subseq targets 0 field-count)))
                 (with-open-file (out path-a :direction :output :element-type '(unsigned-byte 8)
                                             :if-exists :supersede)
                   (send-select-data-row out row columns t
                                         (make-array +select-data-row-buffer-size+
                                                     :element-type '(unsigned-byte 8))))
                 (with-open-file (out path-b :direction :output :element-type '(unsigned-byte 8)
                                             :if-exists :supersede)
                   (send-data-row-text out
                                       (loop for value across row for target in columns
                                             collect (value->text value (getf target :type)))))
                 (flet ((read-bytes (path)
                          (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
                            (let ((result (make-array (file-length in) :element-type '(unsigned-byte 8))))
                              (read-sequence result in) result))))
                   (rove:ok (equalp (read-bytes path-a) (read-bytes path-b))))))
             (rove:ok (string= (with-output-to-string (out) (select-write-bytea-text out bytes "escape"))
                               (sql-bytea-output bytes "escape"))))
        (when (probe-file path-a) (delete-file path-a))
        (when (probe-file path-b) (delete-file path-b)))))

(rove:deftest select-row-short-utf8-matches-streaming-encoding
    (dolist (value (list "" "café😀" (make-string 1024 :initial-element #\😀)
                         (make-string 1025 :initial-element #\😀)))
      (let ((expected (string->bytes value))
            (chunks nil))
        (rove:ok (equal (multiple-value-list
                         (select-row-text-write value (lambda (chunk) (push chunk chunks))))
                        (multiple-value-list
                         (select-row-utf8-write (lambda (out) (write-string value out)) nil))))
        (rove:ok (equalp expected (apply #'concatenate 'vector (nreverse chunks)))))))

(cl-spec:defproperty jsonb-datarow-byte-boundaries
    ((n (range integer 0 300)) (start (range integer 0 19)) (binary (range integer 0 1)))
  (:about encode-small-select-data-row try-store-jsonb-field)
  (:trials (:normal 130))
  (let* ((*select-result-formats* (vector binary binary))
         (text (make-string n :initial-element #\β))
         (json (make-sql-jsonb (vector :json-null text (coerce (list #\" #\Tab #\\ #\🙂) 'string))))
         (payload (string->bytes (format nil "[null, \"~a\", \"\\\"\\t\\\\🙂\"]" text)))
         (row (vector +null+ json))
         (targets '((:type :jsonb) (:type :jsonb)))
         (size (+ binary (length payload)))
         (end (+ start 15 size))
         (buffer (make-array end :element-type '(unsigned-byte 8) :initial-element 170))
         (short (subseq buffer 0 (1- end))))
    (and (eql end (encode-small-select-data-row row targets buffer start))
         (null (encode-small-select-data-row row targets short start))
         (loop for i below start always (= 170 (aref buffer i) (aref short i)))
         (= (aref buffer start) (char-code #\D))
         (= (bytes-to-u32 buffer (+ start 1)) (- end start 1))
         (= (bytes-to-u32 buffer (+ start 7)) #xffffffff)
         (= (bytes-to-u32 buffer (+ start 11)) size)
         (or (zerop binary) (= 1 (aref buffer (+ start 15))))
         (equalp payload (subseq buffer (+ start 15 binary))))))

(rove:deftest jsonb-frames-use-private-space-and-bounded-fallback
    (unit-check-property 'jsonb-datarow-byte-boundaries)
  (let* ((body (make-string 9050 :initial-element #\β))
         (value (make-sql-jsonb body))
         (expected (concatenate '(vector (unsigned-byte 8)) #(1) (string->bytes (format nil "\"~a\"" body))))
         (buffer (make-array +select-data-row-buffer-size+ :element-type '(unsigned-byte 8)))
         (*select-result-formats* #(1))
         (chunks nil))
    (rove:ng (encode-small-select-data-row (vector value) '((:type :jsonb)) buffer))
    (rove:ng (try-store-jsonb-field value t buffer (length buffer)))
    (multiple-value-bind (size crc)
        (select-row-binary-write value :jsonb (lambda (chunk) (push chunk chunks)))
      (rove:ok (= (length expected) size))
      (rove:ok (= (wal-crc32 expected) crc))
      (rove:ok (equalp expected (apply #'concatenate 'vector (nreverse chunks)))))
    (rove:ok (signals-sqlstate-p "54000"
                                 (select-row-binary-write value :jsonb nil (1- (length expected)))))))

(rove:deftest checked-output-propagates-failure-before-forwarding
    (let ((payload (make-payload)))
      (rove:ok (signals-sqlstate-p "54000"
                                   (with-checked-output (emit (lambda (part) (payload-push payload part)) 4)
                                     (with-utf8-output (out #'emit :capacity 4)
                                       (write-string "1234λ" out)))))
      (rove:ok (equalp payload (string->bytes "1234")))
      (rove:ok (eq :stopped
                   (catch 'stop
                     (with-utf8-output (out payload)
                       (write-string "uncommitted" out)
                       (throw 'stop :stopped)))))
      (rove:ok (equalp payload (string->bytes "1234")))))

(cl-spec:defproperty integer-text-row-matches-decimal-printing
    ((value (range integer -9223372036854775808 9223372036854775807)))
  (:about encode-small-select-data-row)
  (:trials (:normal 150))
  (let* ((*select-result-formats* nil)
         (expected (string->bytes (format nil "~d" value)))
         (end (+ 11 (length expected)))
         (buffer (make-array end :element-type '(unsigned-byte 8))))
    (and (eql end (encode-small-select-data-row (vector value) '((:type :int8)) buffer))
         (= (bytes-to-u32 buffer 7) (length expected))
         (equalp expected (subseq buffer 11)))))

(cl-spec:defproperty integer-batch-matches-data-row
    ((value (range integer -9223372036854775808 9223372036854775807))
     (start (range integer 0 16)))
  (:about encode-integer-text-data-row)
  (:trials (:normal 100))
  (let* ((*select-result-formats* nil)
         (row (vector +int8-min+ +null+ value 0 +int8-max+))
         (targets '((:type :int8) (:type :int4) (:type :int8) (:type :int2) (:type :int8)))
         (expected (make-array 128 :element-type '(unsigned-byte 8) :initial-element 255))
         (end (encode-small-select-data-row row targets expected start))
         (actual (make-array end :element-type '(unsigned-byte 8) :initial-element 255)))
    (and (eql end (encode-integer-text-data-row row actual start))
         (equalp actual (subseq expected 0 end))
         (null (encode-integer-text-data-row row actual (1+ start))))))

(rove:deftest integer-batch-frame-boundaries
    (unit-check-property 'integer-batch-matches-data-row)
  (rove:ok (null (encode-integer-text-data-row (vector (1+ +int8-max+))
                                               (make-array 64 :element-type '(unsigned-byte 8)) 0))))

(rove:deftest integer-batch-drain-and-fallback
    (let* ((*backend* (make-backend))
           (targets '((:type :int8) (:type :int8)))
           (rows (list #(1 2) #(3 4) (vector +null+ -5)
                       (vector +int8-min+ +int8-max+) #(6 7))))
      ;; The first row is sent directly. Two short rows cannot both fit
      ;; and the extrema need the streaming fallback even after a drain.
      (setf (backend-select-data-row-buffer *backend*)
            (make-array 32 :element-type '(unsigned-byte 8)))
      (dolist (*select-result-formats* '(nil #(0 0) #(1 0) #(1 1)))
        (let* ((remaining rows)
               (iterator (make-sql-iterator
                          (lambda () (when remaining (values (pop remaining) t)))))
               (expected (make-array 256 :element-type '(unsigned-byte 8)))
               (end 0))
          (dolist (row rows)
            (setf end (encode-small-select-data-row row targets expected end)))
          (uiop:with-temporary-file (:stream out :direction :io :element-type '(unsigned-byte 8))
            (unwind-protect
                 (rove:ok (= (length rows) (extended-send-batched-rows out iterator targets)))
              (close-sql-iterator iterator))
            (file-position out 0)
            (let ((actual (make-array 256 :element-type '(unsigned-byte 8))))
              (rove:ok (= end (read-sequence actual out)))
              (rove:ok (null (mismatch expected actual :end1 end :end2 end)))))))))

(defun wire-integer-matches-p (value)
  (let* ((expected (format nil "~d" value))
         (size (wire-integer-size value))
         (end (+ 2 size))
         (buffer (make-array (1+ end) :element-type '(unsigned-byte 8) :initial-element 255)))
    (store-wire-integer value buffer end)
    (and (= size (length expected))
         (= 255 (aref buffer 1) (aref buffer end))
         (string= expected (bytes->string buffer :start 2 :end end)))))

(cl-spec:defproperty wire-integer-agrees-with-decimal-printing
    ((value (range integer -9223372036854775808 18446744073709551615)))
  (:about wire-integer-size store-wire-integer)
  (:trials (:normal 256))
  (wire-integer-matches-p value))

(rove:deftest wire-integer-digit-boundaries
    (unit-check-property 'wire-integer-agrees-with-decimal-printing)
  ;; Check every transition in the bit estimate and its decimal correction.
  (dolist (base '(2 10))
    (loop for power = 1 then (* power base) while (<= power (ash 1 64))
          do (loop for n from (1- power) to (1+ power)
                   do (dolist (value (list n (- n)))
                        (when (<= +int8-min+ value (1- (ash 1 64)))
                          (rove:ok (wire-integer-matches-p value))))))))

(rove:deftest integer-text-rows-respect-frame-boundaries
    (unit-check-property 'integer-text-row-matches-decimal-printing)
  (let ((*select-result-formats* #(0)))
    (loop for type in '(:int2 :int4 :int8) for bits in '(15 31 63)
          for bound = (ash 1 bits)
          do (dolist (n (list (- bound) -10 -1 0 9 10 (1- bound)))
               (let* ((expected (format nil "~d" n))
                      (end (+ 3 11 (length expected)))
                      (buffer (make-array end :element-type '(unsigned-byte 8) :initial-element 255))
                      (targets (list (list :type type))))
                 (rove:ok (eql end (encode-small-select-data-row (vector n) targets buffer 3)))
                 (rove:ok (string= expected (bytes->string buffer :start 14)))
                 (rove:ok (null (encode-small-select-data-row (vector n) targets buffer 4)))
                 (rove:ok (= 255 (aref buffer 2))))))))

(cl-spec:defproperty numeric-text-matches-decimal-printing
    ((coefficient (range integer -18446744073709551615 18446744073709551615))
     (scale (range integer 0 40)))
  (:about try-store-numeric-text)
  (:trials (:normal 300))
  (let* ((value (make-sql-decimal coefficient scale))
         (expected (sql-numeric-output value))
         (end (+ 2 (length expected)))
         (buffer (make-array end :element-type '(unsigned-byte 8) :initial-element 255)))
    (and (null (try-store-numeric-text value buffer 3))
         (every (lambda (octet) (= octet 255)) buffer)
         (eql end (try-store-numeric-text value buffer 2))
         (= 255 (aref buffer 1))
         (string= expected (bytes->string buffer :start 2)))))

(cl-spec:defproperty shortest-fixed-float-rounding
    ((fraction (range integer 0 4503599627370495))
     (exponent (range integer -5 48)) (single-p boolean) (negative-p boolean))
  (:about shortest-fixed-coefficient)
  (:trials (:normal 500))
  (let* ((type (if single-p :float4 :float8))
         (width (if single-p 23 52))
         (bias (if single-p 127 1023))
         (e (if single-p (- (mod (+ exponent 5) 24) 5) exponent))
         (bits (+ (ash (+ e bias) width) (ldb (byte width 0) fraction)))
         (magnitude (sql-float-from-bits bits type))
         (value (if negative-p (- magnitude) magnitude))
         (exact (rational value))
         (half-unit (expt 2 (- e width 1))))
    (multiple-value-bind (coefficient scale) (shortest-fixed-coefficient value type)
      (and coefficient
           (let ((power (expt 10 scale)))
             (and (= coefficient (round (* exact power)))
                  (< (abs (- exact (/ coefficient power))) half-unit)
                  ;; Every coarser decimal grid is a subset of this one.
                  (or (zerop scale)
                      (let ((shorter (/ power 10)))
                        (>= (abs (- exact (/ (round (* exact shorter)) shorter))) half-unit)))))))))

(cl-spec:defproperty float-text-matches-sql-output
    ((bits (range integer 0 18446744073709551615))
     (precision (range integer -15 3)) (single-p boolean))
  (:about try-store-float-text)
  (:trials (:normal 300))
  (let* ((*backend* (make-backend))
         (type (if single-p :float4 :float8))
         (value (sql-float-from-bits (if single-p (ldb (byte 32 0) bits) bits) type))
         (expected (sql-float-output value type precision))
         (end (+ 2 (length expected)))
         (buffer (make-array end :element-type '(unsigned-byte 8) :initial-element 255)))
    (setf (gethash "extra_float_digits" (backend-settings *backend*)) precision)
    (and (null (try-store-float-text value type buffer 3))
         (every (lambda (octet) (= octet 255)) buffer)
         (eql end (try-store-float-text value type buffer 2))
         (= 255 (aref buffer 1))
         (string= expected (bytes->string buffer :start 2)))))

(rove:deftest float-text-row-boundaries
    (unit-check-property 'float-text-matches-sql-output)
  (unit-check-property 'shortest-fixed-float-rounding)
  (dolist (type '(:float4 :float8))
    (let* ((one (if (eq type :float4) 1f0 1d0))
           (limit (if (eq type :float4) 1000000 1000000000000000)))
      (rove:ok (null (shortest-fixed-coefficient (scale-float one -6) type)))
      (rove:ok (equal '(3125 5) (multiple-value-list (shortest-fixed-coefficient (scale-float one -5) type))))
      (rove:ok (= (1- limit) (shortest-fixed-coefficient (float (1- limit) one) type)))
      (let* ((bits (sql-float-bits (float limit one) type))
             (last-fixed (sql-float-from-bits (1- bits) type)))
        (rove:ok (string= (if (eq type :float4) "999999.94" "999999999999999.9")
                          (sql-float-output last-fixed type))))
      (rove:ok (null (shortest-fixed-coefficient (float limit one) type)))))
  (let ((*backend* nil) (*select-result-formats* #(0)))
    (dolist (type '(:float4 :float8))
      (dolist (expected '("0" "-0" "0.0001" "-0.0125" "125.25" "-1000"
                          "1e-05" "-1e+20" "NaN" "Infinity" "-Infinity"))
        (let* ((value (vector (sql-float-input expected type)))
               (target (list (list :type type)))
               (end (+ 14 (length expected)))
               (buffer (make-array end :element-type '(unsigned-byte 8) :initial-element 255)))
          (rove:ok (eql end (encode-small-select-data-row value target buffer 3)))
          (rove:ok (= (length expected) (bytes-to-u32 buffer 10)))
          (rove:ok (string= expected (bytes->string buffer :start 14)))
          (rove:ok (null (encode-small-select-data-row value target buffer 4)))
          (rove:ok (= 255 (aref buffer 2))))))))

(rove:deftest numeric-text-row-boundaries
    (unit-check-property 'numeric-text-matches-decimal-printing)
  (let ((*select-result-formats* #(0)))
    (dolist (value (list 0 -12 (make-sql-decimal 0 4) (make-sql-decimal -1 1)
                         (make-sql-decimal 12300 3) (make-sql-decimal -45 6)
                         (make-sql-decimal (- 1 (ash 1 64)) 0)
                         (make-sql-decimal (ash 1 64) 2)
                         :numeric-nan :numeric-positive-infinity :numeric-negative-infinity))
      (let* ((expected (sql-numeric-output value))
             (end (+ 14 (length expected)))
             (buffer (make-array end :element-type '(unsigned-byte 8) :initial-element 255))
             (targets '((:type :numeric))))
        (rove:ok (eql end (encode-small-select-data-row (vector value) targets buffer 3)))
        (rove:ok (= (length expected) (bytes-to-u32 buffer 10)))
        (rove:ok (string= expected (bytes->string buffer :start 14)))
        (rove:ok (null (encode-small-select-data-row (vector value) targets buffer 4)))
        (rove:ok (= 255 (aref buffer 2)))))))

(rove:deftest counted-command-payloads-and-deferral
    (dolist (count '(0 1 10 999 1000 18446744073709551615))
      (rove:ok (equalp (counted-command-payload "INSERT 0" count)
                       (sb-ext:string-to-octets (format nil "INSERT 0 ~d" count)
                                                :external-format :utf-8 :null-terminate t))))
  (let ((*defer-command-complete-p* t)
        (*deferred-command-completes* nil)
        (*logical-ddl-responses-deferred-p* t)
        (*logical-ddl-deferred-responses* nil))
    (send-command-complete :stream "SELECT" 12)
    (rove:ok (equal '((:stream "SELECT 12")) *deferred-command-completes*))
    (rove:ok (null *logical-ddl-deferred-responses*))
    (setf *defer-command-complete-p* nil)
    (send-command-complete :stream "FETCH" 2)
    (rove:ok (equal '((:command-complete :stream "FETCH 2")) *logical-ddl-deferred-responses*))))

(rove:deftest select-row-empty-frame-bounds
    (let ((*select-result-formats* nil)
          (buffer (make-array 7 :element-type '(unsigned-byte 8))))
      (rove:ok (= 7 (encode-small-select-data-row #() nil buffer)))
      (rove:ok (equalp buffer #(68 0 0 0 6 0 0)))
      (rove:ok (null (encode-small-select-data-row
                      #() nil (make-array 6 :element-type '(unsigned-byte 8)))))))

(rove:deftest select-row-small-binary-frame-encoding
    (let* ((*select-result-formats* #(1 1 0))
           (values (vector -42 "é" +null+))
           (targets '((:type :int4) (:type :varchar) (:type :text)))
           (buffer (make-array 25 :element-type '(unsigned-byte 8))))
      (rove:ok (= 25 (encode-small-select-data-row values targets buffer)))
      (rove:ok (equalp buffer #(68 0 0 0 24 0 3 0 0 0 4 255 255 255 214
                                0 0 0 2 195 169 255 255 255 255)))
      (rove:ok (null (encode-small-select-data-row
                      values targets (make-array 24 :element-type '(unsigned-byte 8)))))))

(rove:deftest select-row-small-frames-share-buffer
    (let* ((*select-result-formats* #(1 1))
           (values (vector -42 "é"))
           (targets '((:type :int4) (:type :varchar)))
           (single (make-array 21 :element-type '(unsigned-byte 8)))
           (buffer (make-array 62 :element-type '(unsigned-byte 8) :initial-element 0)))
      (rove:ok (= 21 (encode-small-select-data-row values targets single)))
      (rove:ok (= 21 (encode-small-select-data-row values targets buffer)))
      (rove:ok (= 42 (encode-small-select-data-row values targets buffer 21)))
      (rove:ok (null (encode-small-select-data-row values targets buffer 42)))
      (rove:ok (equalp (subseq buffer 0 42) (concatenate 'vector single single)))))

(rove:deftest portal-first-row-borrows-only-idle-scratch
    (let* ((*backend* (make-backend))
           (*select-result-formats* #(0 1 0 1))
           (targets '((:type :int8) (:type :int2) (:type :text) (:type :int4)))
           (row (vector -42 258 "é" +null+))
           (expected #(0 4 0 0 0 3 45 52 50 0 0 0 2 1 2 0 0 0 2 195 169 255 255 255 255))
           (scratch (select-data-row-buffer))
           (path (merge-pathnames
                  (format nil "pg-portal-first-~d-~d" (sb-posix:getpid) (random 1000000))
                  (uiop:temporary-directory))))
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8))
               (dolist (limit '(0 1))
                 (dolist (*select-data-row-buffer-in-use-p* '(nil t))
                   (fill scratch #xee)
                   (let* ((start (file-position out))
                          (pulls 0)
                          (iterator (make-sql-iterator
                                     (lambda ()
                                       (if (= 1 (incf pulls))
                                           (values row t)
                                           (progn
                                             (rove:ok (> (file-position out) start))
                                             (values nil nil)))))))
                     (unwind-protect
                          (multiple-value-bind (count done)
                              (extended-send-portal-rows out iterator targets limit
                                                         :values-only-p t :batch-p (zerop limit))
                            (rove:ok (= 1 count))
                            (rove:ok (eq done (zerop limit)))
                            (rove:ok (= pulls (if done 2 1))))
                       (close-sql-iterator iterator)))
                   (rove:ok (if *select-data-row-buffer-in-use-p*
                                (every (lambda (byte) (= byte #xee)) scratch)
                                (equalp expected (subseq scratch 5 (+ 5 (length expected)))))))))
             (with-open-file (in path :element-type '(unsigned-byte 8))
               (loop repeat 4
                     do (multiple-value-bind (tag length payload) (read-message-frame in)
                          (rove:ok (= tag (char-code #\D)))
                          (rove:ok (= (bytes-to-u32 length 0) (+ 4 (length expected))))
                          (rove:ok (equalp expected payload))))
               (rove:ok (null (read-byte in nil nil)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest portal-composites-skip-speculative-encoding
    (let* ((*backend* (make-backend))
           (*select-result-formats* nil)
           (scratch (select-data-row-buffer))
           (path (merge-pathnames
                  (format nil "pg-portal-composite-~d-~d" (sb-posix:getpid) (random 1000000))
                  (uiop:temporary-directory))))
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8))
               ;; A speculative attempt would write the integer before discovering
               ;; whether the composite fits. Keep the whole row on one path.
               (loop for value in (list (sql-array-input "{1}" :int4)
                                        (make-sql-record :fields '(("k" :int4 -1)) :values #(1)))
                     for type in '(:int4-array :record)
                     do (fill scratch #xee)
                        (send-select-row-frame out (vector 42 value)
                                               (list '(:type :int4) (list :type type)) t)
                        (rove:ok (every (lambda (byte) (= byte #xee)) scratch))))
             (with-open-file (in path :element-type '(unsigned-byte 8))
               (dolist (field '("{1}" "(1)"))
                 (multiple-value-bind (tag length payload) (read-message-frame in)
                   (rove:ok (= tag (char-code #\D)))
                   (rove:ok (= 19 (bytes-to-u32 length 0)))
                   (rove:ok (equalp payload (concatenate 'vector #(0 2 0 0 0 2 52 50 0 0 0 3)
                                                         (string->bytes field))))))
               (rove:ok (null (read-byte in nil nil)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest select-row-batch-preserves-frames-across-nested-scratch-and-error
    (let* ((*backend* (make-backend))
           (*select-result-formats* #(1 0))
           (targets '((:type :int4) (:type :varchar)))
           (rows (vector #(1 "first") #(2 "pending") #(3 "after notice")
                         (vector 4 (make-string 70000 :initial-element #\x))
                         #(5 "before error")))
           (next 0)
           (path (merge-pathnames
                  (format nil "pg-select-row-batch-~d-~d" (sb-posix:getpid) (random 1000000))
                  (uiop:temporary-directory)))
           (wire-error "test producer stopped"))
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8))
               (let ((iterator
                       (make-sql-iterator
                        (lambda ()
                          (when (= next 2)
                            (fill (select-data-row-buffer) #xee)
                            (send-notice out "test notice" "WARNING"))
                          (when (= next (length rows)) (error "~a" wire-error))
                          (values (aref rows (prog1 next (incf next))) t)))))
                 (handler-case
                     (progn (extended-send-portal-rows out iterator targets 0
                                                       :values-only-p t :batch-p t)
                            (rove:ok nil))
                   (error (condition)
                     (rove:ok (string= wire-error (princ-to-string condition)))))))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (loop for row across rows
                     for value = (aref row 1)
                     for index from 0
                     do (when (= index 2)
                          (rove:ok (= (read-message-frame in) (char-code #\N))))
                        (multiple-value-bind (tag length payload) (read-message-frame in)
                          (rove:ok (= tag (char-code #\D)))
                          (rove:ok (= (bytes-to-u32 length 0) (+ 18 (length value))))
                          (rove:ok (= (bytes-to-u32 payload 6) (aref row 0)))
                          (rove:ok (string= value (bytes->string payload :start 14)))))
               (rove:ok (not (read-byte in nil nil)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest row-batch-checks-each-frame-against-descriptor-width
    (with-test-temp-dir (root "pg-row-layout-")
      (let ((path (merge-pathnames "frames" root))
            (*backend* (make-backend))
            (*select-result-formats* #(0)))
        (dolist (wide-row-p '(t nil))
          (with-open-file (out path :direction :output :if-exists :supersede :element-type '(unsigned-byte 8))
            (rove:ok
             (equal (if wide-row-p "invalid DataRow width" "DataRow result format count mismatch")
                    (handler-case
                        (call-with-select-row-batch
                         out '((:type :int4)) t
                         (lambda (emit run)
                           (declare (ignore run))
                           (funcall emit #(11) 0)
                           (funcall emit #(22) 1)
                           (if wide-row-p
                               (funcall emit #(33 44) 2)
                               (let ((*select-result-formats* #(0 1)))
                                 (funcall emit #(33) 2)))))
                      (error (condition) (princ-to-string condition))))))
          (with-open-file (in path :element-type '(unsigned-byte 8))
            (dolist (text '("11" "22"))
              (multiple-value-bind (tag length payload) (read-message-frame in)
                (declare (ignore length))
                (rove:ok (= tag (char-code #\D)))
                (rove:ok (string= text (bytes->string payload :start 6)))))
            (rove:ok (null (read-byte in nil nil))))))))

(rove:deftest select-row-ascii-prefix-and-utf8-fallback
    (let* ((*select-result-formats* #(0 1))
           (values (vector (coerce "abc" 'simple-base-string) "abcé"))
           (targets '((:type :text) (:type :varchar)))
           (expected #(68 0 0 0 22 0 2 0 0 0 3 97 98 99 0 0 0 5 97 98 99 195 169))
           (buffer (make-array (length expected) :element-type '(unsigned-byte 8))))
      (rove:ok (= (length expected) (encode-small-select-data-row values targets buffer)))
      (rove:ok (equalp expected buffer))
      (rove:ok (null (encode-small-select-data-row
                      values targets (make-array (1- (length expected))
                                                 :element-type '(unsigned-byte 8)))))))

(rove:deftest select-row-small-binary-multichunk-field-bounds
    (let* ((*select-result-formats* #(1 1))
           (values (vector (make-sql-interval 3 -2 1) 7))
           (targets '((:type :interval) (:type :int4)))
           (buffer (make-array 35 :element-type '(unsigned-byte 8))))
      (rove:ok (= 35 (encode-small-select-data-row values targets buffer)))
      (rove:ok (equalp buffer #(68 0 0 0 34 0 2
                                0 0 0 16 0 0 0 0 0 0 0 1 255 255 255 254 0 0 0 3
                                0 0 0 4 0 0 0 7)))
      (rove:ok (null (encode-small-select-data-row
                      values targets (make-array 26 :element-type '(unsigned-byte 8))))
               "Overflow in the final interval chunk falls back before the next field.")))

(rove:deftest select-row-small-binary-integers-and-bytea
    (let* ((*select-result-formats* #(1 1 1))
           (bytes (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(0 128 255)))
           (values (vector -32768 (- (expt 2 63)) bytes))
           (targets '((:type :int2) (:type :int8) (:type :bytea)))
           (buffer (make-array 32 :element-type '(unsigned-byte 8))))
      (rove:ok (= 32 (encode-small-select-data-row values targets buffer)))
      (rove:ok (equalp buffer #(68 0 0 0 31 0 3
                                0 0 0 2 128 0
                                0 0 0 8 128 0 0 0 0 0 0 0
                                0 0 0 3 0 128 255)))
      (rove:ok (null (encode-small-select-data-row
                      values targets (make-array 31 :element-type '(unsigned-byte 8)))))))

(rove:deftest test-select-mixed-binary-bytea-datarow
    (let* ((path (merge-pathnames (format nil "pg-select-binary-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory)))
           (*select-result-formats* #(0 1 0))
           (targets '((:type :int4) (:type :bytea) (:type :text)))
           (values (vector 42 (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(0 128 255)) +null+)))
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (send-select-data-row out values targets))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (multiple-value-bind (type length payload) (read-message-frame in)
                 (rove:ok (= type (char-code #\D)))
                 (rove:ok (= (bytes-to-u32 length 0) 23))
                 (rove:ok (equalp payload #(0 3 0 0 0 2 52 50 0 0 0 3 0 128 255 255 255 255 255)))))
             (let ((*select-result-formats* #(1 1 0))
                   (targets (cons '(:type :record) (rest targets)))
                   (values (copy-seq values)))
               (setf (aref values 0) (make-sql-record :fields nil :values #()))
               (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
                 (send-select-data-row out values targets))
               (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
                 (multiple-value-bind (type length payload) (read-message-frame in)
                   (rove:ok (= type (char-code #\D)))
                   (rove:ok (= (bytes-to-u32 length 0) 25))
                   (rove:ok (equalp payload #(0 3 0 0 0 4 0 0 0 0 0 0 0 3 0 128 255 255 255 255 255)))))
               (setf (aref values 0)
                     (make-sql-record :fields '(("opaque" :pg-node-tree -1)) :values #("value")))
               (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
                 (send-select-data-row out values targets))
               (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
                 (multiple-value-bind (type length payload) (read-message-frame in)
                   (rove:ok (= type (char-code #\D)))
                   (rove:ok (= (bytes-to-u32 length 0) 38))
                   (rove:ok (equalp payload
                                    #(0 3 0 0 0 17 0 0 0 1 0 0 0 194 0 0 0 5
                                      118 97 108 117 101 0 0 0 3 0 128 255 255 255 255 255)))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest partial-bind-retains-execution-only-while-cleanup-needs-retry
    (dolist (kind '(:select :dml))
      (dolist (fail-once '(nil t))
        (let* ((portal (make-extended-portal))
               (owner (make-query-execution-owner :backend nil))
               (execution (ecase kind
                            (:select (make-extended-select-execution :owner owner))
                            (:dml (make-extended-dml-execution :owner owner))))
               (attempts 0))
          (unwind-protect
               (progn
                 (catch 'cancel-bind
                   (with-extended-portal-initialization (portal execution)
                     (query-execution-owner-add-cleanup
                      owner (lambda ()
                              (incf attempts)
                              (when (and fail-once (= attempts 1))
                                (error "retry partial Bind cleanup"))))
                     (throw 'cancel-bind nil)))
                 (rove:ok (= 1 attempts))
                 (rove:ok (eq (extended-portal-execution portal) (and fail-once execution)))
                 (rove:ok (eq (query-execution-owner-state owner)
                              (if fail-once :cleanup-pending :closed)))
                 (rove:ok (extended-close-portal portal))
                 (rove:ok (null (extended-portal-execution portal)))
                 (rove:ok (query-execution-owner-closed-p owner))
                 (rove:ok (= attempts (if fail-once 2 1))))
            (close-query-execution-owner owner))))))

(rove:deftest test-extended-select-portal-formats-and-description
    (let* ((*backend* (make-backend))
           (*extended-query-state* (make-extended-query-state))
           (*active-snapshots* 0)
           (*active-snapshot-set* (make-hash-table :test #'eq))
           (old-start (symbol-function 'statement-start))
           (path (merge-pathnames
                  (format nil "pg-select-portal-~d-~d" (sb-posix:getpid) (random 1000000))
                  (uiop:temporary-directory)))
           (old-columns (symbol-function 'extended-select-result-columns))
           (old-execute (symbol-function 'extended-initialize-select-portal))
           (observed nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'statement-start) #'logical-test-extended-statement-start
                   (symbol-function 'extended-select-result-columns)
                   (lambda (ast &optional register-p)
                     (declare (ignore ast register-p))
                     (list (make-result-column :name "i" :type-oid 23)
                           (make-result-column :name "b" :type-oid 17)))
                   (symbol-function 'extended-initialize-select-portal)
                   (lambda (portal &key result-format-codes)
                     (let ((columns (list (make-result-column :name "i" :type-oid 23)
                                          (make-result-column :name "b" :type-oid 17))))
                       (setf (extended-portal-result-columns portal) columns
                             (extended-portal-result-formats portal)
                             (extended-select-result-formats result-format-codes columns)))
                     (let* ((owner (make-query-execution-owner
                                    :bindings
                                    (list (cons '*select-result-formats*
                                                (extended-portal-result-formats portal))
                                          (cons '*select-suppress-description* t))))
                            (execution (make-extended-select-execution
                                        :owner owner
                                        :plan (%make-query-plan :physical '(:result)))))
                       (setf (extended-portal-execution portal) execution)
                       (query-execution-owner-acquire-snapshot
                        owner (lambda (registration) (statement-start registration nil)))
                       (call-with-query-execution-owner
                        owner
                        (lambda ()
                          (setf (extended-select-execution-iterator execution)
                                (make-sql-iterator
                                 (lambda ()
                                   (setf observed
                                         (list *select-suppress-description*
                                               (copy-seq *select-result-formats*)))
                                   (values nil nil))))))
                       portal)))
             (with-open-file (out path :direction :io :element-type '(unsigned-byte 8)
                                       :if-exists :supersede :if-does-not-exist :create)
               (extended-apply-operation out '(:parse "s" "SELECT * FROM t" ()) #())
               (extended-apply-operation out '(:bind "p" "s" () () (0 1)) #())
               (rove:ok (= 1 (backend-command-id *backend*)))
               (rove:ok (= 1 *active-snapshots*))
               (extended-apply-operation out '(:describe #\P "p") #())
               (extended-apply-operation out '(:execute "p" 0) #())
               (rove:ok (and (first observed) (equalp (second observed) #(0 1))))
               (finish-output out)
               (file-position out 0)
               (multiple-value-bind (type length payload) (read-message-frame out)
                 (declare (ignore length payload))
                 (rove:ok (= type (char-code #\1))))
               (multiple-value-bind (type length payload) (read-message-frame out)
                 (declare (ignore length payload))
                 (rove:ok (= type (char-code #\2))))
               (multiple-value-bind (type length payload) (read-message-frame out)
                 (declare (ignore length))
                 (rove:ok (= type (char-code #\T)))
                 (let ((columns (pg-client-read-column-description payload)))
                   (rove:ok (equal (mapcar #'pg-client-column-format columns) '(0 1)))))))
        (extended-clear-portals-for-backend *backend*)
        (rove:ok (zerop *active-snapshots*))
        (setf (symbol-function 'statement-start) old-start
              (symbol-function 'extended-select-result-columns) old-columns
              (symbol-function 'extended-initialize-select-portal) old-execute)
        (close-query-execution-owners-for-backend *backend*)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-extended-select-describe-aborted-transaction
    (let* ((*backend* (make-backend)) (*extended-query-state* (make-extended-query-state))
                                      (path (merge-pathnames (format nil "pg-describe-aborted-~d-~d" (sb-posix:getpid) (random 1000000)) (uiop:temporary-directory)))
                                      (statement (make-extended-statement :ast (first (parse-statements "SELECT * FROM t")) :types #())))
      (set-backend-state *backend* :aborted)
      (setf (gethash "s" (extended-query-state-statements *extended-query-state*)) statement
            (gethash "p" (extended-query-state-portals *extended-query-state*))
            (make-extended-portal :statement statement :values #() :returns-rows-p t :result-formats #()))
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
             (dolist (operation '((:describe #\S "s") (:describe #\P "p")))
               (rove:ok (signals-sqlstate-p "25P02" (extended-apply-operation out operation #()))))
             (rove:ok (zerop (file-position out))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-extended-select-guard-and-schema-drift
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "test"))
           (database (make-database :name "test" :oid 80))
           (*extended-query-state* (make-extended-query-state))
           (*active-snapshots* 0)
           (*active-snapshot-set* (make-hash-table :test #'eq))
           (path (merge-pathnames
                  (format nil "pg-select-drift-~d-~d" (sb-posix:getpid) (random 1000000))
                  (uiop:temporary-directory)))
           (old-start (symbol-function 'statement-start))
           (old-check (symbol-function 'extended-check-result-signature))
           (old-iterator (symbol-function 'make-resumable-query-plan-iterator))
           (columns (list (make-result-column :name "old" :type-oid 23 :typlen 4)))
           (statement (make-extended-statement
                       :ast (first (parse-statements "SELECT 1 AS new"))
                       :types #() :result-signature (extended-result-signature columns)))
           (checked-with-snapshot nil)
           (iterator-calls 0))
      (setf (gethash "test" (catalog-databases *catalog*)) database)
      (set-backend-state *backend* :in-progress)
      (setf (gethash "s" (extended-query-state-statements *extended-query-state*)) statement)
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                     :if-exists :supersede)
             (setf (symbol-function 'statement-start) #'logical-test-extended-statement-start
                   (symbol-function 'extended-check-result-signature)
                   (lambda (statement result-columns)
                     (setf checked-with-snapshot
                           (and *current-snapshot* (= *active-snapshots* 1)))
                     (funcall old-check statement result-columns))
                   (symbol-function 'make-resumable-query-plan-iterator)
                   (lambda (&rest args)
                     (incf iterator-calls)
                     (apply old-iterator args)))
             (let ((condition
                     (handler-case (progn (extended-apply-operation out '(:bind "p" "s" () () ()) #())
                                          nil)
                       (pg-error (condition) condition))))
               (rove:ok (and condition
                             (string= "0A000" (pg-error-sqlstate condition))
                             (string= "cached plan must not change result type"
                                      (pg-error-message condition))))
               (rove:ok checked-with-snapshot)
               (rove:ok (not (gethash "p" (extended-query-state-portals *extended-query-state*))))
               (rove:ok (zerop *active-snapshots*))
               (rove:ok (zerop iterator-calls))
               (rove:ok (zerop (file-position out)))))
        (extended-clear-portals-for-backend *backend*)
        (setf (symbol-function 'statement-start) old-start
              (symbol-function 'extended-check-result-signature) old-check
              (symbol-function 'make-resumable-query-plan-iterator) old-iterator)
        (when (probe-file path) (delete-file path)))))
