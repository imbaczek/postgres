;;;; concurrency-tests.lisp -- migrated unit regressions; run with pg-unit-tests.
(in-package #:pg)

(cl-spec:defproperty short-mutex-wait-backs-off
    ((budget (range integer 1 64)))
  (:about briefly-wait-for-mutex)
  (:trials (:normal 40))
  (let ((mutex (sb-thread:make-mutex))
        (*backend-mutex-spins* budget))
    (and (sb-thread:with-mutex (mutex)
           (and (eq mutex (briefly-wait-for-mutex mutex))
                (sb-thread:holding-mutex-p mutex)
                (if (= budget 1)
                    (= 1 *backend-mutex-spins*)
                    (< 0 *backend-mutex-spins* budget))))
         ;; Simulate the owner leaving between the first observation and poll.
         (progn (wait-for-brief-mutex-release mutex)
                (and (= *backend-mutex-spins* +mutex-spin-limit+)
                     (null (sb-thread:mutex-owner mutex)))))))

(rove:deftest short-mutex-wait-preserves-lock-ownership
    (unit-check-property 'short-mutex-wait-backs-off)
  (let ((mutex (sb-thread:make-mutex))
        (ready (sb-thread:make-semaphore))
        (*backend-mutex-spins* nil)
        worker)
    (sb-thread:with-mutex (mutex)
      (setf worker
            (sb-thread:make-thread
             (lambda ()
               (let ((*write-lock* mutex)
                     (*backend-mutex-spins* +mutex-spin-limit+))
                 (dotimes (i +mutex-spin-limit+) (briefly-wait-for-mutex mutex))
                 (let ((minimum-p (= *backend-mutex-spins* 1)))
                   (sb-thread:signal-semaphore ready)
                   (block finish
                     (with-write-lock
                       (return-from finish
                         (and minimum-p (sb-thread:holding-mutex-p mutex))))))))))
      (rove:ok (sb-thread:wait-on-semaphore ready :timeout 5))
      (rove:ok (sb-thread:holding-mutex-p mutex)))
    (rove:ok (sb-thread:join-thread worker :timeout 5 :default nil))
    (rove:ok (null (sb-thread:mutex-owner mutex)))
    (rove:ok (null *backend-mutex-spins*))))

(rove:deftest test-transaction-ending-statement-classifier
    (dolist (query '("COMMIT" "END" "ROLLBACK" "ABORT"))
      (rove:ok (some #'transaction-ending-statement-p (parse-statements query))
               (format nil "transaction-ending AST recognized: ~a" query)))
  (let* ((statements (parse-statements "; ; SELECT 1; COMMIT; SELECT 2"))
         (ending-position (position-if #'transaction-ending-statement-p
                                       statements)))
    (rove:ok (= ending-position 1)
             "AST classifier finds a terminal after a nonterminal prefix")
    (rove:ok (= (length statements) 3)
             "the full simple-query message is parsed before dispatch"))
  (rove:ok (simple-query-payload-starts-with-transaction-end-p
            (frontend-message-payload
             (test-query-message "COMMIT; CHECKPOINT")))
           "a transaction-ending first command may enter drain admission")
  (dolist (query (list "/* leading comment */ COMMIT"
                       (format nil "-- leading comment~%ROLLBACK")
                       "; ; COMMIT"))
    (rove:ok (simple-query-payload-starts-with-transaction-end-p
              (frontend-message-payload (test-query-message query)))
             (format nil "SQL trivia before a transaction end is ignored: ~a"
                     query)))
  (rove:ok (not (simple-query-payload-starts-with-transaction-end-p
                 (frontend-message-payload
                  (test-query-message "SELECT 1; COMMIT"))))
           "work before COMMIT cannot enter drain admission")
  (rove:ok (not (simple-query-payload-starts-with-transaction-end-p
                 (frontend-message-payload
                  (test-query-message "SELECT 'COMMIT'"))))
           "a transaction keyword inside a string cannot enter drain admission")
  (rove:ok (handler-case
               (progn (parse-statements "COMMIT; SELECT (") nil)
             (pg-error (condition) (equal (pg-error-sqlstate condition) "42601")))
           "a syntax error after COMMIT is detected while parsing the full message"))
