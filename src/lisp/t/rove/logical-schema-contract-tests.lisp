;;;; logical-schema-contract-tests.lisp -- Logical bootstrap, schema contracts, and catalog replay.

(in-package #:pg)

(rove:deftest test-logical-replication-bootstrap-definitions
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (db (make-database :name "postgres" :oid 7))
           (table
             (make-pg-class
              :oid 301 :name "bootstrap_rows" :relfilenode 1301
              :columns
              (vector (make-pg-column :name "id" :type :int4 :typmod -1
                                      :attnum 1 :notnull t)
                      (make-pg-column :name "amount" :type :int8 :typmod -1
                                      :attnum 2 :notnull nil
                                      :default-sequence-name "bootstrap_seq"))
              :indexes '(401 402)))
           (primary
             (make-pg-index :oid 401 :name "bootstrap_rows_pkey"
                            :relfilenode 1401 :table-oid 301 :columns '(1)
                            :unique-p t :primary-p t :constraint-p t :valid-p t))
           (standalone
             (make-pg-index :oid 402 :name "bootstrap_rows_amount_idx"
                            :relfilenode 1402 :table-oid 301 :columns '(2)
                            :unique-p t :nulls-not-distinct-p t :valid-p t))
           (sequence
             (make-pg-sequence :oid 501 :name "bootstrap_seq" :increment -2
                               :start-value -1 :min-value +int8-min+
                               :max-value -1 :last-value -9 :called-p t)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) db
            (gethash "bootstrap_rows" (database-tables db)) table
            (gethash "bootstrap_rows_pkey" (database-indexes db)) primary
            (gethash "bootstrap_rows_amount_idx" (database-indexes db)) standalone
            (gethash "bootstrap_seq" (database-sequences db)) sequence)
      (let* ((bootstrap (catalog-replication-bootstrap-data db))
             (sequence-snapshot
               (make-snapshot-struct
                :sequence-database-oid 7 :sequence-state-captured-p t
                :sequence-states (getf bootstrap :sequences)))
             (table-sql (getf (first (getf bootstrap :tables)) :sql))
             (index-entry (first (getf bootstrap :indexes)))
             (sequence-entry (first (getf bootstrap :sequences))))
        (rove:ok (and (search "CREATE TABLE IF NOT EXISTS" table-sql)
                      (search "DEFAULT nextval('bootstrap_seq')" table-sql)
                      (search "CONSTRAINT \"bootstrap_rows_pkey\" PRIMARY KEY" table-sql)
                      (not (search "bootstrap_rows_amount_idx" table-sql)))
                 "bootstrap table definition retains defaults and only constraint indexes")
        (rove:ok (and (string= (getf index-entry :name) "bootstrap_rows_amount_idx")
                      (string= (getf index-entry :table-name) "bootstrap_rows")
                      (search "CREATE UNIQUE INDEX IF NOT EXISTS" (getf index-entry :sql))
                      (search "NULLS NOT DISTINCT" (getf index-entry :sql)))
                 "bootstrap emits standalone btree indexes as separate SQL")
        (rove:ok (and (search (format nil "INCREMENT BY -2 MINVALUE ~d MAXVALUE -1 START WITH -1"
                                      +int8-min+)
                              (getf sequence-entry :definition))
                      (= (getf (getf sequence-entry :state) :last) -9)
                      (getf (getf sequence-entry :state) :called))
                 "bootstrap preserves sequence increment, bounds, start, and state")
        ;; The exported snapshot keeps its sequence state from the slot boundary,
        ;; even though PostgreSQL sequences are not MVCC-visible.
        (setf (pg-sequence-last-value sequence) -11)
        (let* ((captured-bootstrap
                 (catalog-replication-bootstrap-data db sequence-snapshot))
               (captured-sequence
                 (first (getf captured-bootstrap :sequences))))
          (rove:ok (= (getf (getf captured-sequence :state) :last) -9)
                   "bootstrap uses the sequence state captured with the slot boundary")))))

(rove:deftest test-logical-bootstrap-constraint-order-stable
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 7))
           (table
             (make-pg-class
              :oid 801 :name "orders" :relfilenode 1801
              :columns
              (vector (make-pg-column :name "id" :type :int4 :typmod -1
                                      :attnum 1 :notnull t)
                      (make-pg-column :name "account_id" :type :int4 :typmod -1
                                      :attnum 2 :notnull t))
              :indexes '(901 902)))
           (primary
             (make-pg-index :oid 901 :name "orders_pkey"
                            :relfilenode 1901 :table-oid 801 :columns '(1)
                            :unique-p t :primary-p t :constraint-p t :valid-p t))
           (unique
             (make-pg-index :oid 902 :name "orders_account_key"
                            :relfilenode 1902 :table-oid 801 :columns '(2)
                            :unique-p t :constraint-p t :valid-p t)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "orders" (database-tables database)) table
            (gethash "orders_pkey" (database-indexes database)) primary
            (gethash "orders_account_key" (database-indexes database)) unique)
      (let* ((primary-first (catalog-table-definition-sql table))
             (account-position
               (search "CONSTRAINT \"orders_account_key\" UNIQUE" primary-first))
             (primary-position
               (search "CONSTRAINT \"orders_pkey\" PRIMARY KEY" primary-first)))
        (setf (pg-class-indexes table) '(902 901))
        (rove:ok (string= primary-first (catalog-table-definition-sql table))
                 "schema contracts serialize multiple constraints independently of catalog order")
        (rove:ok (and account-position primary-position
                      (< account-position primary-position))
                 "table constraints serialize in stable name order"))))

(rove:deftest test-logical-ddl-publication-boundary
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (*logical-event-schema-contract* nil)
           (database (make-database :name "postgres" :oid 7))
           (table (make-pg-class
                   :oid 701 :name "publication_rows" :relfilenode 1701
                   :columns (vector (make-pg-column
                                     :name "id" :type :int4 :typmod -1
                                     :attnum 1 :notnull t))))
           (ast '(:type :alter-table :table "publication_rows" :actions ()))
           (called nil))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "publication_rows" (database-tables database)) table)
      (rove:ok
       (handler-case
           (progn
             (call-with-logical-ddl-publication-under-lock
              ast (lambda () (setf called t)))
             nil)
         (error (condition)
           (and (not called)
                (search "requires write and catalog locks" (princ-to-string condition)))))
       "publication rejects missing locks before running a mutation")
      (with-write-lock
        (rove:ok
         (handler-case
             (progn
               (call-with-logical-ddl-publication-under-lock
                ast (lambda () (setf called t)))
               nil)
           (error (condition)
             (and (not called)
                  (search "requires write and catalog locks" (princ-to-string condition)))))
         "holding only the write lock is insufficient"))
      (with-catalog-lock
        (rove:ok
         (handler-case
             (progn
               (call-with-logical-ddl-publication-under-lock
                ast (lambda () (setf called t)))
               nil)
           (error (condition)
             (and (not called)
                  (search "requires write and catalog locks" (princ-to-string condition)))))
         "holding only the catalog lock is insufficient"))
      (let ((stale (logical-current-schema-contract)))
        ;; Model an unrelated publication during detached preparation.
        (setf (pg-column-notnull (aref (pg-class-columns table) 0)) nil)
        (let ((*logical-source-schema-precondition* stale)
              (fresh (logical-current-schema-contract)))
          (with-write-catalog-locks
            (multiple-value-bind (result second)
                (call-with-logical-ddl-publication-under-lock
                 ast
                 (lambda ()
                   (rove:ok (equal *logical-source-schema-precondition* fresh)
                            "publication captures current shape instead of an outer stale image")
                   (setf (pg-column-notnull (aref (pg-class-columns table) 0)) t)
                   (let* ((ddl (logical-catalog-event-for-ast ast))
                          (bytes (funcall (pending-catalog-event-encode ddl)))
                          (change (logical-decode-catalog-event bytes))
                          (envelope (logical-read-data-string
                                     (logical-change-event-payload change))))
                     (rove:ok (equal (getf envelope :schema-before) fresh)
                              "the event starts at the preceding publication")
                     (rove:ok (equal (getf envelope :schema-after) stale)
                              "the event ends at the mutation's new catalog shape"))
                   (values :published :second)))
              (rove:ok (and (eq result :published) (eq second :second))
                       "publication preserves the callback's multiple values")))
          (rove:ok (eq *logical-source-schema-precondition* stale)
                   "publication restores the outer dynamic binding")
          (setf (pg-column-notnull (aref (pg-class-columns table) 0)) nil)
          (let ((*logical-event-schema-contract* (list :schema-before stale)))
            (with-write-catalog-locks
              (rove:ok
               (handler-case
                   (progn
                     (call-with-logical-ddl-publication-under-lock
                      ast (lambda () (setf called t)))
                     nil)
                 (error (condition)
                   (and (not called)
                        (search "subscriber schema differs" (princ-to-string condition)))))
               "subscriber drift discovered after preparation rejects before mutation")))
          (let ((*logical-event-schema-contract* (list :schema-before fresh)))
            (with-write-catalog-locks
              (rove:ok
               (handler-case
                   (progn
                     (call-with-logical-ddl-publication-under-lock
                      '(:type :drop-table :names ("pg_lisp_subscription_progress"))
                      (lambda () (setf called t)))
                     nil)
                 (error (condition)
                   (and (not called)
                        (search "cannot target subscriber metadata" (princ-to-string condition)))))
               "protected subscriber metadata is checked without reacquiring the write lock")
              (rove:ok
               (eq :accepted
                   (call-with-logical-ddl-publication-under-lock
                    ast (lambda () :accepted)))
               "matching subscriber shape admits a supported mutation")))))))

(rove:deftest test-logical-schema-contract-strictness
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (db (make-database :name "postgres" :oid 7))
           (table
             (make-pg-class
              :oid 701 :name "contract_rows" :relfilenode 1701
              :columns
              (vector (make-pg-column :name "id" :type :int4 :typmod -1
                                      :attnum 1 :notnull t))))
           (sequence
             (make-pg-sequence :oid 702 :name "contract_seq" :start-value 1
                               :increment 1 :min-value 1 :max-value +int8-max+
                               :last-value 4 :called-p t)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) db
            (gethash "contract_rows" (database-tables db)) table
            (gethash "contract_seq" (database-sequences db)) sequence)
      (let* ((before (logical-current-schema-contract))
             (empty '(:tables () :indexes () :sequences ()))
             (ddl
               (let ((*logical-source-schema-precondition* before))
                 (logical-catalog-event-for-ast
                  '(:type :alter-table :name "contract_rows" :actions ()))))
             (event-bytes (funcall (pending-catalog-event-encode ddl)))
             (event (logical-decode-catalog-event event-bytes))
             (envelope
               (logical-validate-ddl-event-envelope
                (logical-read-data-string
                 (logical-change-event-payload event)))))
        (rove:ok (logical-schema-contract-valid-p before)
                 "supported catalog objects produce a valid schema contract")
        (rove:ok (logical-schema-contract-subset-compatible-p before empty)
                 "an empty subscriber schema can be bootstrapped")
        (rove:ok (and (equal (getf envelope :schema-before) before)
                      (equal (getf envelope :schema-after) before)
                      (eql (getf envelope :schema-contract-version) 1))
                 "DDL events carry versioned before and after schema contracts")
        (logical-validate-schema-contract before :before)
        ;; Sequence values are not schema, as nextval() is non-MVCC state.
        (setf (pg-sequence-last-value sequence) 99)
        (rove:ok (equal before (logical-current-schema-contract))
                 "sequence advancement does not invalidate schema compatibility")
        (let ((target-with-extra
                (list :tables (append (copy-tree (getf before :tables))
                                      '((:name "local_only" :sql "CREATE TABLE local_only ()")))
                      :indexes (copy-tree (getf before :indexes))
                      :sequences (copy-tree (getf before :sequences)))))
          (rove:ok (not (logical-schema-contract-subset-compatible-p
                         before target-with-extra))
                   "an extra target table is treated as schema drift"))
        (rove:ok (not (logical-schema-contract-valid-p
                       (append (copy-tree before) '(:unexpected t))))
                 "schema contracts reject unknown or duplicate top-level keys")
        (let ((duplicate-objects (copy-tree before)))
          (setf (getf duplicate-objects :tables)
                (append (copy-tree (getf duplicate-objects :tables))
                        (copy-tree (getf duplicate-objects :tables))))
          (rove:ok (not (logical-schema-contract-valid-p duplicate-objects))
                   "schema contracts reject duplicate object names"))
        (let ((sequence-drift (copy-tree before)))
          (setf (getf (first (getf sequence-drift :sequences)) :definition)
                "CREATE SEQUENCE contract_seq INCREMENT BY 2")
          (rove:ok (not (logical-schema-contract-subset-compatible-p
                         before sequence-drift))
                   "sequence definition drift is rejected"))
        (let ((source-with-index (copy-tree before))
              (target-with-index-drift (copy-tree before)))
          (setf (getf source-with-index :indexes)
                '((:name "contract_idx" :sql "CREATE INDEX contract_idx"))
                (getf target-with-index-drift :indexes)
                '((:name "contract_idx" :sql "CREATE UNIQUE INDEX contract_idx")))
          (rove:ok (not (logical-schema-contract-subset-compatible-p
                         source-with-index target-with-index-drift))
                   "index definition drift is rejected"))
        (let ((malformed-envelope (copy-tree envelope)))
          (setf (getf malformed-envelope :ast)
                '(:type :drop-table :names ("one")
                  :type :drop-sequence :names ("two")))
          (rove:ok (handler-case
                       (progn
                         (logical-validate-ddl-event-envelope malformed-envelope)
                         nil)
                     (error () t))
                   "DDL envelopes reject malformed AST plists"))
        (setf (pg-column-notnull (aref (pg-class-columns table) 0)) nil)
        (rove:ok (not (equal before (logical-current-schema-contract)))
                 "column nullability changes are part of the schema contract")
        (rove:ok (handler-case
                     (progn (logical-validate-schema-contract before :before) nil)
                   (error () t))
                 "strict schema validation rejects target drift"))))

(rove:deftest test-logical-schema-contract-column-shape-drift
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 7))
           (columns
             (vector (make-pg-column :name "id" :type :int4 :typmod -1
                                     :attnum 1 :notnull t)
                     (make-pg-column :name "label" :type :varchar :typmod 20
                                     :attnum 2 :notnull nil)
                     (make-pg-column :name "amount" :type :int8 :typmod -1
                                     :attnum 3 :notnull nil)))
           (table (make-pg-class :oid 703 :name "contract_rows"
                                 :relfilenode 1703 :columns columns)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "contract_rows" (database-tables database)) table)
      (let ((source-contract (logical-current-schema-contract)))
        (setf (pg-column-type (aref columns 1)) :int4)
        (rove:ok (not (logical-schema-contract-subset-compatible-p
                       source-contract (logical-current-schema-contract)))
                 "schema contract rejects column type drift")
        (setf (pg-column-type (aref columns 1)) :varchar
              (pg-column-typmod (aref columns 1)) 36)
        (rove:ok (not (logical-schema-contract-subset-compatible-p
                       source-contract (logical-current-schema-contract)))
                 "schema contract rejects varchar typmod drift")
        (setf (pg-column-typmod (aref columns 1)) 20
              (pg-class-columns table)
              (vector (aref columns 1) (aref columns 0) (aref columns 2)))
        (rove:ok (not (logical-schema-contract-subset-compatible-p
                       source-contract (logical-current-schema-contract)))
                 "schema contract rejects column order drift"))))

(rove:deftest test-logical-capture-application-headroom
    (let* ((catalog (make-catalog))
           (database (make-database :name "postgres" :oid 7))
           (table
             (make-pg-class
              :oid 702 :name "logical_rows"
              :columns (vector (make-pg-column :name "id" :type :int4
                                               :typmod -1 :attnum 1 :notnull t)
                               (make-pg-column :name "label" :type :varchar
                                               :typmod -1 :attnum 2 :notnull nil)))))
      (setf (gethash "postgres" (catalog-databases catalog)) database
            (gethash "logical_rows" (database-tables database)) table)
      (multiple-value-bind (sample-accepted event-bytes)
          (logical-test-capture-row-change catalog table "postgres" 0)
        (rove:ok sample-accepted
                 "a small source change fits the ordinary transaction budget")
        (labels ((check-boundary (application limit label)
                   (dolist (delta '(-1 0 1))
                     (let* ((expected (+ limit delta))
                            (initial (- expected event-bytes)))
                       (multiple-value-bind (accepted total)
                           (logical-test-capture-row-change
                            catalog table application initial)
                         (rove:ok (= (if accepted total (+ initial event-bytes)) expected)
                                  (format nil "~a accounts for encoded event bytes" label))
                         (rove:ok accepted
                                  (format nil "~a accepts a small event after prior bytes" label)))))))
          (check-boundary "postgres" +max-logical-transaction-bytes+
                          "ordinary source transaction")
          (check-boundary "pg-lisp-subscribe-apply"
                          +max-logical-wal-transaction-bytes+
                          "subscriber apply transaction")))))

(rove:deftest test-logical-truncate-capture-headroom
    (let* ((catalog (make-catalog))
           (database (make-database :name "postgres" :oid 7)))
      (setf (gethash "postgres" (catalog-databases catalog)) database)
      (multiple-value-bind (sample-accepted event-bytes)
          (logical-test-capture-truncate-event catalog 0)
        (rove:ok sample-accepted
                 "a small TRUNCATE utility event fits the source transaction budget")
        (dolist (delta '(-1 0 1))
          (let* ((expected (+ +max-logical-transaction-bytes+ delta))
                 (initial (- expected event-bytes)))
            (multiple-value-bind (accepted total)
                (logical-test-capture-truncate-event catalog initial)
              (rove:ok (= (if accepted total (+ initial event-bytes)) expected)
                       "TRUNCATE capture accounts for encoded utility-event bytes")
              (rove:ok accepted
                       "TRUNCATE accepts a small event after prior transaction bytes")))))))

(rove:deftest test-logical-catalog-terminal-validation
    (let ((catalog-event (make-logical-change :kind :ddl :database-oid 7))
          (row-change (logical-test-change :insert 7 701 :new-values #(1 2 "a")))
          (commit (make-wal-record :type +wal-record-commit+ :xid 9 :end 100
                                   :payload (wal-encode-commit-timestamp 0)))
          (catalog-terminal
            (make-wal-record :type +wal-record-catalog+ :xid 0 :end 100)))
      (rove:ok (handler-case
                   (progn
                     (wal-logical-reader-finish-batch
                      (make-logical-reader-state :database-oid 7 :batch-open-p t
                                                 :changes (list catalog-event))
                      commit)
                     nil)
                 (error (condition) (search "catalog events are attached" (princ-to-string condition))))
               "catalog events cannot become visible at a row commit terminal")
      (rove:ok (handler-case
                   (progn
                     (wal-logical-reader-finish-batch
                      (make-logical-reader-state :database-oid 7 :batch-open-p t
                                                 :changes (list row-change))
                      catalog-terminal)
                     nil)
                 (error () t))
               "row changes cannot become visible at a catalog terminal")
      (rove:ok (handler-case
                   (progn
                     (wal-check-batch-logical-terminal :commit 9 nil t nil)
                     nil)
                 (error () t))
               "WAL recovery rejects a catalog event followed by a row commit")
      (rove:ok (handler-case
                   (progn
                     (wal-check-batch-logical-terminal :catalog 0 nil nil 1)
                     nil)
                 (error () t))
               "WAL recovery rejects row changes followed by a catalog terminal")))

(rove:deftest test-wal-logical-catalog-event-slot-gating
    (let* ((*wal-replication-slots* (make-hash-table :test #'equal))
           (*wal-logical-catalog-event-interests* (make-hash-table :test #'eq))
           (slot (make-wal-replication-slot :name "catalog_event_slot"
                                            :database-oid 7)))
      (sb-thread:with-mutex (*wal-lock*)
        (rove:ok (not (wal-logical-catalog-event-needed-under-lock-p 7))
                 "catalog state before logical slot creation needs no stream event")
        (setf (gethash "catalog_event_slot" *wal-replication-slots*) slot)
        (rove:ok (wal-logical-catalog-event-needed-under-lock-p 7)
                 "catalog changes are recorded for a live database slot")
        (rove:ok (not (wal-logical-catalog-event-needed-under-lock-p 8))
                 "catalog events are scoped to the slot database")
        (setf (wal-replication-slot-wal-status slot) :lost)
        (rove:ok (not (wal-logical-catalog-event-needed-under-lock-p 7))
                 "a lost slot no longer requires catalog stream events"))))

(rove:deftest ddl-encoding-follows-catalog-interest
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*wal-level* :replica)
              (*wal-catalog-flush-generation* 0)
              (*wal-logical-catalog-event-interests* (make-hash-table :test #'eq))
              (encoder (symbol-function 'logical-encode-catalog-ddl))
              (event '(:schema-contract-version 1 :database-oid 7 :ast (:type :create-table :name "items")
                       :schema-before (:tables () :indexes () :sequences ())
                       :schema-after (:tables () :indexes () :sequences ())))
              (calls 0) (writes 0) (last-start nil) (events nil))
         (flet ((publish ()
                  (wal-commit-catalog #(1 2 3) (lambda (image) (declare (ignore image)) (incf writes))
                                      :logical-event (defer-logical-catalog-ddl event))))
           (unwind-protect
                (progn
                  (setf (symbol-function 'logical-encode-catalog-ddl)
                        (lambda (oid envelope)
                          (incf calls)
                          (assert (not (sb-thread:holding-mutex-p *wal-lock*)))
                          (case calls
                            (1 (error "injected encoding failure"))
                            (2 (wal-release-logical-catalog-event-interest :snapshot)))
                          (funcall encoder oid envelope)))
                  (publish)
                  (rove:ok (zerop calls))
                  (setf (gethash :snapshot *wal-logical-catalog-event-interests*) 7)
                  (let ((end *wal-end-lsn*))
                    (rove:ok (rove:signals (publish) 'simple-error))
                    (rove:ok (and (= end *wal-end-lsn*) (= writes 1) (not *wal-poisoned*))))
                  (publish)
                  (rove:ok (= calls 2))
                  (setf last-start *wal-end-lsn*)
                  (let ((*wal-level* :logical)) (publish))
                  (rove:ok (= calls 3)))
             (setf (symbol-function 'logical-encode-catalog-ddl) encoder)))
         (rove:ok (= writes *wal-catalog-flush-generation* 3))
         (wal-scan (lambda (record)
                     (when (= (wal-record-type record) +wal-record-logical-catalog-event+)
                       (rove:ok (>= (wal-record-start record) last-start))
                       (push (wal-record-payload record) events))))
         (rove:ok (equalp events (list (funcall encoder 7 event))))))))

(rove:deftest test-logical-wal-recovery-byte-boundaries
    (let* ((record (logical-test-chunk-record 9902 1 2))
           (change-bytes
             (nth-value 3
                        (wal-decode-logical-change-chunk
                         (wal-record-payload record))))
           (limit +max-logical-wal-transaction-bytes+)
           (expected-xid 9902)
           (expected-count 2)
           (expected-index 1))
      (labels ((accepted-total-p (prior-bytes expected-total)
                 (multiple-value-bind (xid count next-index total)
                     (wal-advance-logical-change-chunk
                      record expected-xid expected-count expected-index prior-bytes)
                   (and (= xid expected-xid)
                        (= count expected-count)
                        (= next-index (1+ expected-index))
                        (= total expected-total))))
               (rejected-p (prior-bytes)
                 (handler-case
                     (progn
                       (wal-advance-logical-change-chunk
                        record expected-xid expected-count expected-index prior-bytes)
                       nil)
                   (error () t))))
        (rove:ok (accepted-total-p (- limit change-bytes 1) (1- limit))
                 "WAL recovery accepts 65 MiB minus one byte")
        (rove:ok (accepted-total-p (- limit change-bytes) limit)
                 "WAL recovery accepts exactly 65 MiB")
        (rove:ok (not (rejected-p (1+ (- limit change-bytes))))
                 "WAL recovery permits aggregate bytes above the event cap"))))

(rove:deftest test-unpinned-snapshot-release-preserves-wal-pin-map
    ;; Snapshot release follows snapmgr.c:AtEOXact_Snapshot for the MVCC
    ;; registration; only a published WAL pin may be removed under *wal-lock*.
    ;; This impossible registration/map mismatch is an adversarial sentinel that
    ;; catches accidental pin-map mutation in the unpinned path.
    (let* ((*active-snapshots* 0)
           (*active-snapshot-set* (make-hash-table :test #'eq))
           (*wal-snapshot-retention-pins* (make-hash-table :test #'eq))
           (registration (make-snapshot-registration))
           (snapshot (make-snapshot-struct :xmin 10 :xmax 20 :xip '() :curcid 1))
           (sentinel :test-only-unpublished-pin))
      (unwind-protect
           (progn
             (sb-thread:with-mutex (*xid-lock*)
               (register-active-snapshot snapshot registration))
             (sb-thread:with-mutex (*wal-lock*)
               (setf (gethash registration *wal-snapshot-retention-pins*) sentinel))
             (rove:ok (null (snapshot-registration-wal-retention-lsn registration))
                      "test pin-map sentinel has no published registration LSN")
             (release-snapshot-registration registration)
             (rove:ok (and (zerop *active-snapshots*)
                           (not (snapshot-registration-releasing-p registration)))
                      "unpinned release retires the active snapshot registration")
             (rove:ok (eq sentinel
                          (sb-thread:with-mutex (*wal-lock*)
                            (gethash registration *wal-snapshot-retention-pins*)))
                      "unpinned release does not mutate WAL pin state without *wal-lock*"))
        (release-snapshot-registration registration)
        (sb-thread:with-mutex (*wal-lock*)
          (remhash registration *wal-snapshot-retention-pins*)))))
