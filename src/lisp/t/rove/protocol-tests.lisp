;;;; protocol-tests.lisp -- migrated unit regressions; run with pg-unit-tests.
(in-package #:pg)

(cl-spec:defproperty tracked-point-retains-current-message
    ((key (range integer 0 4294967296)) (batch (member nil t)))
  (:about tracked-point-syntax)
  (:trials (:normal 64))
  (let* ((sql (format nil "SELECT x FROM t WHERE x = ~D" key))
         (message (if batch (concatenate 'string sql "; SELECT 1") sql))
         (ast (first (parse-statements message :collect-statement-text-p :defer
                                               :collect-activity-text-p t)))
         (syntax (tracked-point-syntax ast)))
    (and (equal syntax (first (parse-statements sql)))
         (equal (getf ast :activity-statement-text) (and batch sql))
         (equal (funcall (getf ast :normalized-statement-text))
                "select x from t where x = $1"))))

(rove:deftest tracked-point-templates-exclude-reporting-metadata
    (unit-check-property 'tracked-point-retains-current-message)
  (dolist (qual '("x > 1" "x = 1::bigint" "abs(x) = 1" "x = 2 AND y = 3"))
    (let ((ast (first (parse-statements (concatenate 'string "SELECT x FROM t WHERE " qual)))))
      (rove:ok (null (tracked-point-syntax ast)) qual))))

(rove:deftest buffered-result-flush-boundaries
    ;; Observe the underlying file rather than querying the stream position,
    ;; which can itself flush output.
    (uiop:with-temporary-file (:stream out :pathname path :direction :output
                               :element-type '(unsigned-byte 8))
      (let ((*buffered-select-stream* out))
        (flet ((sent () (sb-posix:stat-size (sb-posix:stat path))))
          (send-row-description out nil)
          (send-command-complete out "SELECT" 0)
          (rove:ok (zerop (sent)))
          (write-message out #\Z #(73))
          (rove:ok (= (sent) (+ 7 14 6)))
          (dolist (kind '(#\E #\N #\G #\s))
            (let ((before (sent)))
              (send-row-description out nil)
              (rove:ok (= before (sent)))
              (write-message out kind #())
              (rove:ok (= (+ before 7 5) (sent)))))))))

(rove:deftest test-swank-arguments
    (multiple-value-bind (host port pgdata control-port control-socket
                          swank-port swank-bind-address)
        (parse-args '("--swank-port=4512" "--swank-bind-address=0.0.0.0"))
      (declare (ignore pgdata control-port control-socket))
      (rove:ok (string= host "127.0.0.1") "default SQL host is unchanged")
      (rove:ok (= port 5433) "default SQL port is unchanged")
      (rove:ok (= swank-port 4512) "Swank port accepts --option=value")
      (rove:ok (string= swank-bind-address "0.0.0.0")
               "Swank bind address accepts --option=value"))
  (multiple-value-bind (host port pgdata control-port control-socket
                        swank-port swank-bind-address)
      (parse-args '("--swank-bind-address" "0.0.0.0"))
    (declare (ignore host port pgdata control-port control-socket))
    (rove:ok (null swank-port) "Swank bind address alone does not enable listener")
    (rove:ok (string= swank-bind-address "0.0.0.0")
             "Swank bind address is preserved without a listener"))
  (rove:ok (handler-case
               (progn (parse-args '("--swank-port=")) nil)
             (error () t))
           "empty Swank port is rejected")
  (rove:ok (handler-case
               (progn (parse-args '("--swank-port")) nil)
             (error () t))
           "missing Swank port is rejected")
  (rove:ok (handler-case
               (progn (parse-args '("--swank-port" "65536")) nil)
             (error () t))
           "out-of-range Swank port is rejected")
  (rove:ok (handler-case
               (progn (parse-args '("--swank-bind-address=")) nil)
             (error () t))
           "empty Swank bind address is rejected")
  (rove:ok (handler-case
               (progn (parse-args '("--swank-bind-address")) nil)
             (error () t))
           "missing Swank bind address is rejected"))

(rove:deftest test-replication-slot-retention-option-parsing
    (multiple-value-bind (host port pgdata control-port control-socket
                          swank-port bind-address temp-limit arena-limit slot-limit)
        (parse-args '("--max-slot-wal-keep-bytes=4096"))
      (declare (ignore host port pgdata control-port control-socket swank-port
                       bind-address temp-limit arena-limit))
      (rove:ok (= slot-limit 4096)
               "slot retention option accepts a finite byte cap"))
  (multiple-value-bind (host port pgdata control-port control-socket
                        swank-port bind-address temp-limit arena-limit slot-limit)
      (parse-args '("--max-slot-wal-keep-bytes" "-1"))
    (declare (ignore host port pgdata control-port control-socket swank-port
                     bind-address temp-limit arena-limit))
    (rove:ok (null slot-limit)
             "slot retention option uses -1 to disable the cap"))
  (rove:ok (handler-case
               (progn (parse-args '("--max-slot-wal-keep-bytes" "-2")) nil)
             (error () t))
           "slot retention option rejects negative values other than -1"))
