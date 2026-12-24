;;;; Unit tests for startup packet parsing, framing classification, and CLI argument validation.
(in-package #:pg)

(defun pgtest-startup-packet (pairs &key (terminate t) (trailing nil))
  (let* ((buf (make-array 64 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    ;; Protocol version 3.0 (196608) in network byte order.
    (dolist (b '(#x00 #x03 #x00 #x00))
      (vector-push-extend b buf))
    (dolist (pair pairs)
      (loop for b across (string->bytes (car pair)) do (vector-push-extend b buf))
      (vector-push-extend 0 buf)
      (loop for b across (string->bytes (cdr pair)) do (vector-push-extend b buf))
      (vector-push-extend 0 buf))
    (when terminate (vector-push-extend 0 buf))
    (dolist (b trailing) (vector-push-extend b buf))
    (coerce buf '(simple-array (unsigned-byte 8) (*)))))

(rove:deftest postgres-startup-params-and-replication-mode
    ;; Valid multi-parameter startup packet.
    (let ((pkt (pgtest-startup-packet '(("user" . "alice")
                                        ("database" . "mydb")
                                        ("application_name" . "psql")))))
      (rove:ok (equal '(("user" . "alice") ("database" . "mydb") ("application_name" . "psql"))
                      (parse-startup-params pkt))))

  ;; Missing terminator.
  (rove:ok (signals-sqlstate-p "08P01"
                               (parse-startup-params (pgtest-startup-packet '(("user" . "alice")) :terminate nil))))
  ;; Extra trailing bytes after terminator.
  (rove:ok (signals-sqlstate-p "08P01"
                               (parse-startup-params (pgtest-startup-packet '(("user" . "alice")) :trailing '(1 2)))))
  ;; Unterminated key.
  (rove:ok (signals-sqlstate-p "08P01"
                               (parse-startup-params
                                (make-array 7 :element-type '(unsigned-byte 8)
                                              :initial-contents '(#x00 #x03 #x00 #x00 97 98 99)))))
  ;; Unterminated value.
  (rove:ok (signals-sqlstate-p "08P01"
                               (parse-startup-params
                                (make-array 8 :element-type '(unsigned-byte 8)
                                              :initial-contents '(#x00 #x03 #x00 #x00 97 0 98 99)))))

  ;; Replication parameter precedence: database stays selected across later physical=true.
  (rove:ok (null (startup-replication-parameters-mode nil)))
  (rove:ok (null (startup-replication-parameters-mode '(("replication" . "false")))))
  (rove:ok (eq :physical (startup-replication-parameters-mode '(("replication" . "true")))))
  (rove:ok (eq :database (startup-replication-parameters-mode '(("replication" . "database")))))
  (rove:ok (eq :database (startup-replication-parameters-mode '(("replication" . "database")
                                                                ("replication" . "true")))))
  (rove:ok (null (startup-replication-parameters-mode '(("replication" . "database")
                                                        ("replication" . "false")))))

  ;; Cancel key comparison.
  (rove:ok (cancel-key-matches-p #x12345678 #x12345678))
  (rove:ok (not (cancel-key-matches-p #x12345678 #x12345679))))

(rove:deftest postgres-framing-and-cli-helpers
    ;; Transaction-ending statement classification.
    (rove:ok (transaction-ending-statement-p '(:type :commit)))
  (rove:ok (transaction-ending-statement-p '(:type :rollback)))
  (rove:ok (not (transaction-ending-statement-p '(:type :select))))

  ;; Extended frontend frame classification.
  (dolist (code (list (char-code #\P) (char-code #\B) (char-code #\D)
                      (char-code #\E) (char-code #\C) (char-code #\S) (char-code #\H)))
    (rove:ok (extended-frontend-frame-p code)))
  (rove:ok (not (extended-frontend-frame-p (char-code #\Q))))

  ;; Simple query first-word and replication payload classifiers.
  (flet ((cstr (s)
           (let ((b (string->bytes s)))
             (concatenate '(vector (unsigned-byte 8)) b #(0)))))
    (rove:ok (simple-query-payload-starts-with-transaction-end-p (cstr "COMMIT")))
    (rove:ok (simple-query-payload-starts-with-transaction-end-p (cstr "  /* c */ rollback;")))
    (rove:ok (not (simple-query-payload-starts-with-transaction-end-p (cstr "SELECT 1"))))
    (rove:ok (replication-query-payload-p (cstr "  IDENTIFY_SYSTEM")))
    (rove:ok (replication-query-payload-p (cstr "START_REPLICATION 0/0")))
    (rove:ok (not (replication-query-payload-p (cstr "/* comment */ IDENTIFY_SYSTEM"))))
    (rove:ok (not (replication-query-payload-p (cstr "SELECT 1")))))

  ;; CLI parsers.
  (rove:ok (= 5432 (parse-port-arg "--port" "5432")))
  (rove:ok (rove:signals (parse-port-arg "--port" "0") 'simple-error))
  (rove:ok (rove:signals (parse-port-arg "--port" "70000") 'simple-error))
  (rove:ok (null (parse-query-temp-file-limit-bytes "-1")))
  (rove:ok (= 1024 (parse-query-temp-file-limit-bytes "1024")))
  (rove:ok (rove:signals (parse-query-temp-file-limit-bytes "-2") 'simple-error))
  (rove:ok (null (parse-query-sort-arena-limit-bytes "-1")))
  (rove:ok (= 65536 (parse-query-sort-arena-limit-bytes "65536")))
  (rove:ok (rove:signals (parse-query-sort-arena-limit-bytes "4096") 'simple-error))
  (rove:ok (null (parse-slot-wal-keep-bytes "-1")))
  (rove:ok (= 2048 (parse-slot-wal-keep-bytes "2048")))
  (rove:ok (equal "127.0.0.1" (parse-bind-address-arg "--host" "127.0.0.1")))
  (rove:ok (rove:signals (parse-bind-address-arg "--host" "") 'simple-error))
  (rove:ok (equal #P"/tmp/pg-dir/" (directory-pathname "/tmp/pg-dir"))))

(rove:deftest extended-query-cursor-and-format-helpers
    ;; scroll-cursor-bounds across directions and boundaries.
    (multiple-value-bind (start end step) (scroll-cursor-bounds 0 :forward 2 5)
      (rove:ok (and (= 1 start) (= 2 end) (= 1 step))))
  (multiple-value-bind (start end step) (scroll-cursor-bounds 2 :forward :all 5)
    (rove:ok (and (= 3 start) (null end) (= 1 step))))
  (multiple-value-bind (start end step) (scroll-cursor-bounds 5 :backward 2 5)
    (rove:ok (and (= 4 start) (= 3 end) (= -1 step))))
  (multiple-value-bind (start end step) (scroll-cursor-bounds 3 :relative 2 5)
    (rove:ok (and (= 5 start) (= 5 end) (= 1 step))))
  (multiple-value-bind (start end step) (scroll-cursor-bounds 0 :absolute 3 5)
    (rove:ok (and (= 3 start) (= 3 end) (= 1 step))))
  (multiple-value-bind (start end step) (scroll-cursor-bounds 0 :absolute -1 5)
    (rove:ok (and (= 5 start) (= 5 end) (= 1 step))))

  ;; extended-binary-type-p / extended-binary-output-type-p.
  (dolist (ty '(:int2 :int4 :int8 :float4 :float8 :bool :text :bytea :numeric :date :timestamp :uuid :inet))
    (rove:ok (extended-binary-type-p ty))
    (rove:ok (extended-binary-output-type-p ty)))
  (rove:ok (extended-binary-output-type-p :pg-node-tree))
  (rove:ok (not (extended-binary-type-p :pg-node-tree)))
  (rove:ok (not (extended-binary-type-p :unknown-type-xyz)))

  ;; extended-initial-parameter-types preserves explicit OIDs and leaves 0/UNKNOWNOID inferable.
  (let* ((ast (first (parse-statements "SELECT $1, $2, $3")))
         (types (extended-initial-parameter-types ast '(23 0 705))))
    (rove:ok (equalp #(:int4 nil nil) types)))

  ;; extended-session-setting-statement-p and extended-catalog-ddl-p.
  (rove:ok (extended-session-setting-statement-p (first (parse-statements "SET work_mem = '8MB'"))))
  (rove:ok (not (extended-session-setting-statement-p (first (parse-statements "SELECT 1")))))
  (rove:ok (extended-catalog-ddl-p (first (parse-statements "CREATE TABLE ddl_probe (id int)"))))
  (rove:ok (not (extended-catalog-ddl-p (first (parse-statements "SELECT 1")))))

  ;; extended-empty-parameter-type resolves exact types and rejects unknown OIDs.
  (rove:ok (eq :int4 (extended-empty-parameter-type 23)))
  (rove:ok (eq :text (extended-empty-parameter-type 705)))
  (rove:ok (signals-sqlstate-p "XX000" (extended-empty-parameter-type 999999))))

(rove:deftest startup-config-extra-edge-cases-coverage
    ;; recovery_target_timeline error rejections.
    (rove:ok (rove:signals (startup-parse-recovery-timeline "0") 'simple-error))
  (rove:ok (rove:signals (startup-parse-recovery-timeline (format nil "1~c2" (code-char 0)))
                         'simple-error))

  ;; Boolean GUC rejects trailing whitespace and empty string.
  (rove:ok (rove:signals (startup-parse-boolean-setting "off ") 'simple-error))
  (rove:ok (rove:signals (startup-parse-boolean-setting "") 'simple-error))

  ;; wal_level deprecated aliases and rejection.
  (rove:ok (equal "replica" (startup-parse-wal-level "archive")))
  (rove:ok (equal "replica" (startup-parse-wal-level "hot_standby")))
  (rove:ok (rove:signals (startup-parse-wal-level "bogus") 'simple-error))

  ;; startup-setting-text for disabled archive_command and boolean settings.
  (rove:ok (equal "(disabled)" (startup-setting-text "archive_command" "true" "off")))
  (rove:ok (equal "on" (startup-setting-text "hot_standby" t)))
  (rove:ok (equal "off" (startup-setting-text "hot_standby" nil)))

  ;; Extra config identifier edges and escape decoding.
  (rove:ok (startup-config-name-p "_leading"))
  (rove:ok (not (startup-config-name-p "")))
  (rove:ok (not (startup-config-name-p "bad-name")))
  (multiple-value-bind (ch next) (startup-config-escape "nrest" 0)
    (rove:ok (char= #\Newline ch))
    (rove:ok (= 1 next)))
  (multiple-value-bind (ch next) (startup-config-escape "041!" 0)
    (rove:ok (char= #\! ch))
    (rove:ok (= 3 next))))
