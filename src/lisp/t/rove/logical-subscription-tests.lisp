;;;; logical-subscription-tests.lisp -- Logical catalog events and subscription configuration.

(in-package #:pg)

(rove:deftest test-logical-catalog-event-codec-and-parser
    (let* ((ast (list :type :alter-sequence :name "counter" :restart 19))
           (bytes (logical-encode-catalog-event 7 ast))
           (change (logical-decode-catalog-event bytes))
           (envelope (logical-read-data-string
                      (logical-change-event-payload change)))
           (sql (format nil "APPLY LOGICAL EVENT ~a 12345 ~a"
                        (logical-sql-literal "source:7:slot")
                        (logical-sql-literal
                         (catalog-readable-data-string envelope))))
           (apply-ast (first (parse-statements sql))))
      (rove:ok (and (eq (logical-change-kind change) :ddl)
                    (= (logical-change-database-oid change) 7)
                    (= (getf envelope :database-oid) 7)
                    (equal (getf envelope :ast) ast))
               "catalog event preserves its source database and supported DDL AST")
      (rove:ok (and (eq (getf apply-ast :type) :apply-logical-event)
                    (string= (getf apply-ast :event-key) "source:7:slot")
                    (= (getf apply-ast :event-lsn) 12345)
                    (string= (getf apply-ast :payload)
                             (catalog-readable-data-string envelope)))
               "private APPLY LOGICAL EVENT SQL parses the idempotent event envelope")
      (rove:ok (handler-case
                   (progn (logical-read-data-string "(:type :ddl) (:type :drop-table)") nil)
                 (error () t))
               "logical event parser rejects trailing S-expression payloads")
      (rove:ok (handler-case
                   (progn (logical-read-data-string "#.(error \"unsafe\")") nil)
                 (error () t))
               "logical event parser disables reader evaluation")))

(rove:deftest logical-alter-table-autovacuum-event-validation
    (dolist (sql '("ALTER TABLE policy SET (autovacuum_enabled = false, toast.autovacuum_freeze_max_age = 100000)"
                   "ALTER TABLE policy RESET (autovacuum_enabled, toast.autovacuum_freeze_max_age)"))
      (let* ((ast (let ((parsed (first (parse-statements sql))))
                    (remf parsed :if-exists)
                    parsed))
             (change (logical-decode-catalog-event (logical-encode-catalog-event 7 ast)))
             (envelope (logical-read-data-string (logical-change-event-payload change))))
        (rove:ok (logical-transaction-ddl-ast-p ast))
        (rove:ok (equal ast (getf envelope :ast)))))
  (rove:ok (not (logical-transaction-ddl-ast-p
                 '(:type :alter-table :table "policy" :action :reset-autovacuum-options
                   :autovacuum-options (:unrecognized)))))
  (rove:ok (not (logical-transaction-ddl-ast-p
                 '(:type :alter-table :table "policy" :action :set-autovacuum-options
                   :autovacuum-options (:toast.autovacuum_freeze_max_age 99999))))))

(rove:deftest logical-create-table-preserves-toast-freeze-age
    (let* ((ast (first (parse-statements
                        "CREATE TABLE toast_policy (payload text) WITH (toast.autovacuum_freeze_max_age = 100000)")))
           (change (logical-decode-catalog-event (logical-encode-catalog-event 7 ast)))
           (envelope (logical-read-data-string (logical-change-event-payload change))))
      (rove:ok (logical-transaction-ddl-ast-p ast))
      (rove:ok (equal (getf envelope :ast) ast))
      (rove:ok (not (logical-ddl-autovacuum-options-p
                     '(:toast.autovacuum_freeze_max_age 99999))))))

(rove:deftest test-logical-bootstrap-private-index-projection
    (let* ((progress-name "pg_lisp_subscription_progress")
           (config-name "pg_lisp_subscription_config")
           (ordinary-name "logical_guard_rows")
           (progress-source-index "publisher_progress_source_lsn_idx")
           (config-source-index "publisher_config_source_port_idx")
           (ordinary-index "logical_guard_rows_label_idx")
           (ordinary-lookalike-index
             "pg_lisp_subscription_progress_label_idx")
           (source
             (list :database-oid 7
                   :tables
                   (list (list :name progress-name
                               :sql "CREATE TABLE pg_lisp_subscription_progress (source_lsn varchar)")
                         (list :name config-name
                               :sql "CREATE TABLE pg_lisp_subscription_config (source_port integer)")
                         (list :name ordinary-name
                               :sql "CREATE TABLE logical_guard_rows (label varchar)"))
                   :indexes
                   (list (list :table-name progress-name
                               :name progress-source-index
                               :sql "CREATE INDEX publisher_progress_source_lsn_idx ON pg_lisp_subscription_progress (source_lsn)")
                         (list :table-name config-name
                               :name config-source-index
                               :sql "CREATE INDEX publisher_config_source_port_idx ON pg_lisp_subscription_config (source_port)")
                         (list :table-name ordinary-name
                               :name ordinary-index
                               :sql "CREATE INDEX logical_guard_rows_label_idx ON logical_guard_rows (label)")
                         (list :table-name ordinary-name
                               :name ordinary-lookalike-index
                               :sql "CREATE INDEX pg_lisp_subscription_progress_label_idx ON logical_guard_rows (label)"))
                   :sequences nil))
           (target
             (list :database-oid 7
                   :tables
                   (list (list :name progress-name
                               :sql "CREATE TABLE pg_lisp_subscription_progress (source_slot varchar PRIMARY KEY, source_lsn varchar, state varchar NOT NULL, snapshot_token varchar)")
                         (list :name config-name
                               :sql "CREATE TABLE pg_lisp_subscription_config (source_slot varchar PRIMARY KEY, source_host varchar NOT NULL, source_port integer NOT NULL, source_database varchar NOT NULL, table_allowlist varchar NOT NULL)")
                         (list :name ordinary-name
                               :sql "CREATE TABLE logical_guard_rows (label varchar)"))
                   :indexes
                   (list (list :table-name progress-name
                               :name "pg_lisp_subscription_progress_pkey"
                               :sql "CREATE UNIQUE INDEX pg_lisp_subscription_progress_pkey ON pg_lisp_subscription_progress (source_slot)")
                         (list :table-name config-name
                               :name "pg_lisp_subscription_config_pkey"
                               :sql "CREATE UNIQUE INDEX pg_lisp_subscription_config_pkey ON pg_lisp_subscription_config (source_slot)")
                         (list :table-name ordinary-name
                               :name ordinary-index
                               :sql "CREATE INDEX logical_guard_rows_label_idx ON logical_guard_rows (label)")
                         (list :table-name ordinary-name
                               :name ordinary-lookalike-index
                               :sql "CREATE INDEX pg_lisp_subscription_progress_label_idx ON logical_guard_rows (label)"))
                   :sequences nil))
           (source-view (logical-replication-bootstrap-view source))
           (target-view (logical-replication-bootstrap-view target))
           (source-contract (logical-bootstrap-schema-contract source-view))
           (target-contract (logical-bootstrap-schema-contract target-view)))
      (rove:ok (equal (mapcar (lambda (entry) (getf entry :name))
                              (getf source-view :tables))
                      (list ordinary-name))
               "bootstrap projection omits both subscriber-private tables")
      (rove:ok (equal (mapcar (lambda (entry) (getf entry :name))
                              (getf source-view :indexes))
                      (list ordinary-index ordinary-lookalike-index))
               "bootstrap projection filters private indexes by owning table")
      (rove:ok (and (equal source-contract target-contract)
                    (logical-schema-contract-subset-compatible-p
                     source-contract target-contract))
               "private table and index differences are outside the schema contract")
      (let ((private-source (copy-tree source))
            (private-target (copy-tree target)))
        (setf (getf private-source :tables)
              (subseq (getf private-source :tables) 0 2)
              (getf private-source :indexes)
              (subseq (getf private-source :indexes) 0 2)
              (getf private-target :tables)
              (subseq (getf private-target :tables) 0 2)
              (getf private-target :indexes)
              (subseq (getf private-target :indexes) 0 2))
        (rove:ok (handler-case
                     (progn
                       (logical-validate-existing-replication-bootstrap
                        nil nil
                        (logical-replication-bootstrap-view private-source)
                        (logical-replication-bootstrap-view private-target)
                        (make-logical-subscription-options))
                       t)
                   (error () nil))
                 "private table schema differences bypass copy-schema validation"))
      (dolist (malformed-index
               (list '(:name "missing_owner_idx" :sql "CREATE INDEX missing_owner_idx")
                     '(:table-name 7 :name "non_string_owner_idx"
                       :sql "CREATE INDEX non_string_owner_idx")
                     '(:table-name "missing_table" :name "unknown_owner_idx"
                       :sql "CREATE INDEX unknown_owner_idx")
                     '(:table-name "logical_guard_rows" :name "duplicate_owner_idx"
                       :sql "CREATE INDEX duplicate_owner_idx"
                       :table-name "pg_lisp_subscription_progress")))
        (let ((malformed (copy-tree source)))
          (setf (getf malformed :indexes) (list malformed-index))
          (rove:ok (handler-case
                       (progn (logical-replication-bootstrap-view malformed) nil)
                     (error () t))
                   "malformed or unknown bootstrap index owners are rejected")))))

(rove:deftest test-logical-private-metadata-ddl-targets
    (let* ((database (make-database :name "postgres" :oid 7))
           (progress-name (first +logical-private-schema-table-names+))
           (config-name (second +logical-private-schema-table-names+))
           (ordinary-name "logical_guard_rows")
           (progress-index-name "pg_lisp_subscription_progress_pkey")
           (config-index-name "pg_lisp_subscription_config_pkey")
           (ordinary-index-name "logical_guard_rows_pkey")
           (qualified-progress-name (concatenate 'string "public." progress-name))
           (qualified-config-name (concatenate 'string "public." config-name))
           (qualified-progress-index-name
             (concatenate 'string "public." progress-index-name))
           (progress-table
             (make-pg-class :oid 701 :name progress-name :relfilenode 1701))
           (config-table
             (make-pg-class :oid 702 :name config-name :relfilenode 1702))
           (ordinary-table
             (make-pg-class :oid 703 :name ordinary-name :relfilenode 1703))
           (cases nil))
      (setf (gethash progress-name (database-tables database)) progress-table
            (gethash config-name (database-tables database)) config-table
            (gethash ordinary-name (database-tables database)) ordinary-table
            (gethash progress-index-name (database-indexes database))
            (make-pg-index :oid 801 :name progress-index-name
                           :relfilenode 1801 :table-oid 701)
            (gethash config-index-name (database-indexes database))
            (make-pg-index :oid 802 :name config-index-name
                           :relfilenode 1802 :table-oid 702)
            (gethash ordinary-index-name (database-indexes database))
            (make-pg-index :oid 803 :name ordinary-index-name
                           :relfilenode 1803 :table-oid 703))
      (setf cases
            (list
             (list (list :type :create-table :name progress-name :if-not-exists t)
                   progress-name)
             ;; The parser has already stripped one public prefix here; the
             ;; executor's lookup-table strips another before resolving the name.
             (list (list :type :create-table :name qualified-progress-name
                         :if-not-exists t)
                   progress-name)
             (list (list :type :drop-table
                         :names (list ordinary-name config-name) :if-exists t)
                   config-name)
             (list (first (parse-statements (format nil "DROP TABLE public.~a" progress-name)))
                   progress-name)
             (list (first (parse-statements (format nil "ALTER TABLE public.~a ADD COLUMN n int" config-name)))
                   config-name)
             (list (first (parse-statements (format nil "CREATE INDEX probe_idx ON public.~a (n)" config-name)))
                   config-name)
             (list (list :type :drop-table
                         :names (list qualified-progress-name) :if-exists t)
                   nil)
             (list (list :type :alter-table :table progress-name :actions nil)
                   progress-name)
             (list (list :type :alter-table :table qualified-progress-name
                         :actions nil)
                   progress-name)
             (list (list :type :create-index :table config-name
                         :name "config_extra_idx")
                   config-name)
             (list (list :type :create-index :table qualified-config-name
                         :name "qualified_config_idx")
                   config-name)
             (list (list :type :create-index :table ordinary-name
                         :name progress-index-name)
                   progress-name)
             (list (list :type :create-index :table ordinary-name
                         :name qualified-progress-index-name)
                   progress-name)
             (list (list :type :drop-index
                         :names (list ordinary-index-name config-index-name))
                   config-name)
             (list (list :type :drop-index
                         :names (list qualified-progress-index-name))
                   nil)
             (list (list :type :alter-index :name progress-index-name
                         :new-name "renamed_progress_idx")
                   progress-name)
             (list (list :type :alter-index :name qualified-progress-index-name
                         :new-name "renamed_progress_idx")
                   progress-name)
             (list (list :type :create-table :name ordinary-name) nil)
             (list (list :type :drop-table :names (list ordinary-name)) nil)
             (list (list :type :alter-table :table ordinary-name :actions nil) nil)
             (list (list :type :create-index :table ordinary-name
                         :name "ordinary_extra_idx")
                   nil)
             (list (list :type :drop-index :names (list ordinary-index-name)) nil)
             (list (list :type :alter-sequence :name "ordinary_seq" :increment 2)
                   nil)))
      (dolist (case cases)
        (rove:ok (equal (logical-private-metadata-ddl-target-name
                         database (first case))
                        (second case))
                 "replicated DDL guard classifies protected table and index targets"))))

(rove:deftest test-logical-scan-budget-override
    (rove:ok (= (logical-scan-budget-limit nil nil nil)
                +max-logical-read-scan-bytes+)
             "logical reader uses the production scan budget by default")
  (rove:ok (= (logical-scan-budget-limit
               "1" "after-scan-progress-before-feedback" "crash")
              1)
           "safe-progress crash tests can narrow the scan budget")
  (dolist (value '("0" "not-a-number"))
    (rove:ok (handler-case
                 (progn
                   (logical-scan-budget-limit
                    value "after-scan-progress-before-feedback" "crash")
                   nil)
               (error () t))
             "logical scan budget rejects invalid values"))
  (rove:ok (handler-case
               (progn
                 (logical-scan-budget-limit
                  (write-to-string (1+ +max-logical-read-scan-bytes+))
                  "after-scan-progress-before-feedback" "crash")
                 nil)
             (error () t))
           "logical scan budget cannot exceed the production limit")
  (dolist (gate '(("after-target-commit-before-feedback" "crash")
                  ("after-scan-progress-before-feedback" "error")))
    (rove:ok (handler-case
                 (progn (apply #'logical-scan-budget-limit "1" gate) nil)
               (error () t))
             "logical scan budget requires its dedicated crash failpoint")))

(rove:deftest test-create-sequence-parser-bounds
    (let* ((explicit
             (first (parse-statements
                     "CREATE SEQUENCE bounded_counter INCREMENT BY -2 MINVALUE -90 MAXVALUE 5 START WITH 4")))
           (default-descending
             (first (parse-statements
                     "CREATE SEQUENCE descending_counter INCREMENT BY -2"))))
      (rove:ok (and (= (getf explicit :increment) -2)
                    (= (getf explicit :min) -90)
                    (= (getf explicit :max) 5)
                    (= (getf explicit :start) 4))
               "CREATE SEQUENCE parses explicit int8 minimum and maximum bounds")
      (rove:ok (and (= (getf default-descending :min) +int8-min+)
                    (= (getf default-descending :max) -1)
                    (= (getf default-descending :start) -1))
               "descending sequence defaults follow sequence.c init_params")
      (rove:ok (handler-case
                   (progn
                     (parse-statements
                      "CREATE SEQUENCE invalid_counter MINVALUE 20 MAXVALUE 10")
                     nil)
                 (error () t))
               "CREATE SEQUENCE rejects bounds that do not contain its start")))

(rove:deftest test-logical-subscription-binary-bytea-option
    (rove:ok (logical-subscription-options-binary-bytea-p
              (parse-logical-subscription-args '("--slot" "s" "--table" "t" "--binary-bytea"))))
  (rove:ok (handler-case
               (progn (parse-logical-subscription-args
                       '("--mode" "standard" "--publication" "p" "--slot" "s" "--table" "t" "--binary-bytea")) nil)
             (error () t))))

(rove:deftest standard-stream-rejects-unconfigured-relation
    (let* ((options (make-logical-subscription-options
                     :mode :standard :tables '("plain")))
           (runtime (make-logical-subscription-runtime :options options))
           (relation (make-pgoutput-relation
                      :namespace "public" :name "plain_leaf")))
      (rove:ok
       (handler-case
           (progn (logical-validate-stream-relation runtime relation) nil)
         (simple-error (condition)
           (search "unconfigured relation plain_leaf"
                   (princ-to-string condition)))))
      (setf (logical-subscription-options-mode options) :extension)
      (rove:ok (null (logical-validate-stream-relation runtime relation)))))

(rove:deftest test-logical-subscription-argument-parser
    (let ((options
            (parse-logical-subscription-args
             '("--slot" "test_slot" "--source-port" "5434"
               "--target-port" "5435" "--table" "first_rows"
               "--table" "second_rows"))))
      (rove:ok (and (= (logical-subscription-options-source-port options) 5434)
                    (= (logical-subscription-options-target-port options) 5435)
                    (equal (logical-subscription-options-tables options)
                           '("first_rows" "second_rows")))
               "subscriber CLI consumes option values and retains repeated tables")
      (rove:ok (handler-case
                   (progn
                     (parse-logical-subscription-args
                      '("--slot" "test_slot" "--table"))
                     nil)
                 (error () t))
               "subscriber CLI rejects an option with no value")
      (dolist (table +logical-private-schema-table-names+)
        (rove:ok (handler-case
                     (progn
                       (parse-logical-subscription-args
                        (list "--slot" "test_slot" "--table" table))
                       nil)
                   (error () t))
                 "subscriber CLI rejects private metadata tables in --table"))))

(rove:deftest test-logical-subscription-resume-config
    (let* ((options (make-logical-subscription-options
                     :source-host "publisher.example" :source-port 5440
                     :source-database "publisher_db"
                     :source-identity "cluster-a"
                     :tables '("z_rows" "a_rows")))
           (config (list :source-host "publisher.example"
                         :source-identity "cluster-a"
                         :source-port 5440
                         :source-database "publisher_db"
                         :table-allowlist "a_rows,z_rows")))
      (rove:ok (string= (fourth (logical-subscription-config-values options))
                        "a_rows,z_rows")
               "subscriber config canonicalizes allowlist ordering")
      (rove:ok (null (logical-validate-resume-config options '(:state "ready") config))
               "matching source and allowlist permit a safe resume")
      (rove:ok (handler-case
                   (progn
                     (logical-validate-resume-config
                      (make-logical-subscription-options
                       :source-host "other.example" :source-port 5440
                       :source-database "publisher_db" :tables '("z_rows" "a_rows"))
                      '(:state "ready") config)
                     nil)
                 (error () t))
               "subscriber config rejects changing the source endpoint")
      (rove:ok (handler-case
                   (progn
                     (logical-validate-resume-config
                      (make-logical-subscription-options
                       :source-host "publisher.example" :source-port 5440
                       :source-database "publisher_db" :tables '("a_rows"))
                      '(:state "ready") config)
                     nil)
                 (error () t))
               "subscriber config rejects changing the table allowlist")
      (rove:ok (handler-case
                   (progn
                     (logical-validate-resume-config options '(:state "ready") nil)
                     nil)
                 (error () t))
               "legacy progress without a saved config cannot resume unsafely")
      (rove:ok (handler-case
                   (progn
                     (logical-validate-resume-config
                      (make-logical-subscription-options
                       :source-host "publisher.example" :source-port 5440
                       :source-database "publisher_db"
                       :source-identity "replacement-cluster"
                       :tables '("z_rows" "a_rows"))
                      '(:state "ready") config)
                     nil)
                 (error () t))
               "a replacement publisher incarnation cannot reuse the old event marker")))

(rove:deftest test-binary-profile-resume-rejects-downgrade
    (let* ((options (make-logical-subscription-options :slot-name "s" :tables '("t")
                                                       :source-identity "cluster"
                                                       :binary-bytea-p t))
           (progress '(:state "ready"))
           (config (list :source-host "127.0.0.1" :source-port 5433
                         :source-database "postgres" :source-identity "cluster"
                         :table-allowlist "t|binary-bytea-v1")))
      (setf (logical-subscription-options-binary-copy-p options) t)
      (rove:ok (not (handler-case (progn (logical-validate-resume-config options progress config) nil)
                      (error () t))))
      (setf (logical-subscription-options-binary-bytea-p options) nil)
      (rove:ok (handler-case (progn (logical-validate-resume-config options progress config) nil)
                 (error () t)))
      (setf (logical-subscription-options-binary-bytea-p options) t
            (logical-subscription-options-binary-copy-p options) nil)
      (rove:ok (handler-case (progn (logical-validate-resume-config options progress config) nil)
                 (error () t)))))
