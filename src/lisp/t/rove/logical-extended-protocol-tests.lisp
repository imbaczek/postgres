;;;; logical-extended-protocol-tests.lisp -- Typed parameters and extended-query protocol.

(in-package #:pg)

(rove:deftest test-typed-parameter-expressions
    (let* ((tokens (tokenize "$1 + $2"))
           (*query-parameter-types* #(:int4 :text))
           (*query-parameter-values* (vector 17 "hello")))
      (rove:ok (eq (token-kind (first tokens)) :parameter))
      (rove:ok (= (token-value (first tokens)) 1))
      (let ((first (analyze-expr '(:parameter 1) nil))
            (second (analyze-expr '(:parameter 2) nil)))
        (rove:ok (eq (expr-type first) :int4))
        (rove:ok (= (eval-expr first nil) 17))
        (rove:ok (string= (eval-expr second nil) "hello"))
        (setf (aref *query-parameter-values* 1) +null+)
        (rove:ok (eq (eval-expr second nil) +null+))))
  (let ((*query-parameter-types* nil))
    (rove:ok (handler-case (progn (analyze-expr '(:parameter 1) nil) nil)
               (pg-error (condition) (string= (pg-error-sqlstate condition) "42P02"))))))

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
  (rove:ok (handler-case (progn (analyze-expr '(:parameter 0) nil) nil)
             (pg-error (condition) (string= (pg-error-sqlstate condition) "42P02")))))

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
           (admitted nil) (observed nil) (committed nil))
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                     :if-exists :supersede)
             (setf (symbol-function 'statement-start) #'logical-test-extended-statement-start
                   (symbol-function 'prepare-dml-subqueries)
                   (lambda (ast) (declare (ignore ast)) prepared)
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
             (rove:ok (handler-case
                          (progn (extended-apply-operation out '(:bind "p" "s" (0) ((0 . 3)) ())
                                                           payload) nil)
                        (pg-error (condition) (string= (pg-error-sqlstate condition) "22021"))))
             (rove:ok (null (gethash "p" (extended-query-state-portals *extended-query-state*))))
             (dolist (invalid '(#(255) #(195) #(192 128) #(237 160 128)))
               (rove:ok (handler-case
                            (progn (extended-apply-operation
                                    out (list :bind "p" "s" '(0)
                                              (list (cons 0 (length invalid))) nil)
                                    (coerce invalid '(vector (unsigned-byte 8))))
                                   nil)
                          (pg-error (condition) (string= (pg-error-sqlstate condition) "22021"))))
               (rove:ok (null (gethash "p" (extended-query-state-portals *extended-query-state*)))))
             (setf (extended-statement-types statement) #(17))
             (extended-apply-operation out '(:bind "p" "s" (1) ((0 . 3)) ()) payload)
             (rove:ok (equalp (aref (extended-portal-values
                                     (gethash "p" (extended-query-state-portals *extended-query-state*))) 0)
                              #(65 0 66))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-extended-bind-in-aborted-transaction-does-not-convert
    (let* ((*extended-query-state* (make-extended-query-state))
           (*backend* (make-backend :state :aborted :explicit t))
           (path (merge-pathnames (format nil "pg-bind-aborted-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory))))
      (setf (gethash "s" (extended-query-state-statements *extended-query-state*))
            (make-extended-statement :types #(:int4)))
      (unwind-protect
           (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
             (rove:ok (handler-case
                          (progn (extended-apply-operation out '(:bind "p" "s" (0) ((0 . 3)) ())
                                                           (string->bytes "bad")) nil)
                        (pg-error (condition) (string= (pg-error-sqlstate condition) "25P02"))))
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
      (payload-push-u16 payload 2)
      (payload-push-u32 payload 3)
      (payload-push payload (string->bytes "abc"))
      (payload-push-u32 payload #xffffffff)
      (payload-push-u16 payload 0)
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
               (write-sequence payload out))
             (with-open-file (in path :direction :input :element-type '(unsigned-byte 8))
               (call-with-extended-bind-spool
                in (length payload)
                (lambda (stream crc)
                  (declare (ignore crc))
                  (let* ((spool (make-extended-bind-spool :stream stream :size (length payload)))
                         (parsed (extended-parse-bind-spool spool))
                         (range (first (fifth parsed))))
                    (rove:ok (equal parsed (extended-parse-frame #\B payload)))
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
               (rove:ok (equal (handler-case (parse-statements sql)
                                 (pg-error (condition) (pg-error-sqlstate condition)))
                               "42601")))
             (rove:ok (equal (handler-case
                                 (exec-deallocate out (first (parse-statements "DEALLOCATE plan")))
                               (pg-error (condition) (pg-error-sqlstate condition)))
                             "26000")))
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
    (let* ((*backend* (make-backend :state :in-progress :implicit-query-block t))
           (*extended-query-state* (make-extended-query-state :implicit-p t))
           (path (merge-pathnames (format nil "pg-mixed-error-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (original-execute (symbol-function 'execute-statement))
           (original-commit (symbol-function 'commit-transaction))
           (original-abort (symbol-function 'abort-transaction))
           (original-restore (symbol-function 'restore-session-settings))
           (query "select 1; select 2")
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
             (rove:ok (equal (remove #\S (nreverse types)) '(#\C #\E #\Z))))
        (setf (symbol-function 'execute-statement) original-execute
              (symbol-function 'commit-transaction) original-commit
              (symbol-function 'abort-transaction) original-abort
              (symbol-function 'restore-session-settings) original-restore)
        (when (probe-file path) (delete-file path)))))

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
      (rove:ok (eq (token-kind (first tokens)) :bit-string))
      (rove:ok (string= (token-value (first tokens)) "b101"))
      (rove:ok (= (token-pos (first tokens)) 0))
      (rove:ok (string= (token-value (second tokens)) "a\"b"))
      (rove:ok (= (token-pos (second tokens)) 7))
      (rove:ok (string= (token-value (third tokens)) "a'b"))
      (rove:ok (= (token-pos (third tokens)) 14)))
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
         (literal (second tokens)))
    (and (= 5 (length tokens))
         (eq :string (token-kind literal))
         (= 7 (token-pos literal))
         (string= body (token-value literal))
         (eq :parameter (token-kind (fourth tokens)))
         (= 2 (token-value (fourth tokens))))))

(rove:deftest dollar-quoted-strings-preserve-content-and-parameters
    (unit-check-property 'dollar-quoted-token-preserves-verbatim-body))

(rove:deftest dollar-quoted-delimiters-are-exact-and-errors-point-to-opening
    (let ((tokens (tokenize "SELECT $Tag$a$tag$b$Tag$, ident$tag$;")))
      (rove:ok (string= "a$tag$b" (token-value (second tokens))))
      (rove:ok (string= "ident$tag$" (token-value (fourth tokens)))))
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
                            (fill (extended-data-row-buffer) #xee)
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
                       (setf (gethash portal *extended-select-executions*) execution)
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
               (rove:ok (handler-case (progn (extended-apply-operation out operation #()) nil)
                          (pg-error (condition) (string= (pg-error-sqlstate condition) "25P02")))))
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
