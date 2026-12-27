;;;; sql-tests.lisp -- SQL evaluation and error cleanup tests.

(in-package #:pg)

(defun test-insert-index-catalog-snapshot-lock ()
  (let ((original-table-indexes (symbol-function 'table-indexes))
        (first-index (make-pg-index :relfilenode 91001))
        (second-index (make-pg-index :relfilenode 91002))
        (table (make-pg-class :toast (make-pg-toast :relfilenode 91004 :index-relfilenode 91003)))
        (lock-held nil))
    (unwind-protect
         (progn
           (setf (symbol-function 'table-indexes)
                 (lambda (table &optional db predicate)
                   (declare (ignore table db predicate))
                   (setf lock-held (sb-thread:holding-mutex-p *write-lock*))
                   (list first-index second-index)))
           (multiple-value-bind (indexes relfilenodes toast toast-nodes)
               (capture-insert-indexes table)
             (check lock-held
                    "INSERT snapshots the shared index catalog under write lock")
             (check (equal indexes (list first-index second-index))
                    "INSERT snapshot preserves the table's index objects")
             (check (equal relfilenodes '(91001 91002 91003))
                    "INSERT snapshot includes the owned TOAST index")
             (check (and (eq toast (pg-class-toast table)) (equal toast-nodes '(91004 91003)))
                    "INSERT captures TOAST identity and both files for revalidation")))
      (setf (symbol-function 'table-indexes) original-table-indexes))))

(defun test-replication-slots-catalog-view ()
  (let* ((*backend* (make-backend))
         (*wal-replication-slots* (make-hash-table :test #'equal))
         (*wal-durable-lsn* 4096)
         (*startup-installed-configuration*
           (let ((*physical-follow-desired* nil) (*physical-recovery-state* nil))
             (let ((*startup-installed-configuration* nil))
               (startup-prepare-installation
                (startup-default-settings "/tmp/catalog-slot-settings/")
                (make-hash-table :test #'equal) (make-hash-table :test #'equal)
                nil))))
         (slot (make-wal-replication-slot
                :name "view_slot" :restart-lsn 1024 :consistent-lsn 2048
                :confirmed-flush-lsn 3072 :active-owner (gensym "OWNER-")
                :wal-status :reserved))
         (ast (first (parse-statements
                      "SELECT slot_name,active,restart_lsn,confirmed_flush_lsn,wal_status,retained_wal_bytes FROM pg_catalog.pg_replication_slots")))
         (plan (plan-select-query ast))
         (relations (getf (query-plan-prepared plan) :relations))
         (rows '()))
    (setf (gethash "view_slot" *wal-replication-slots*) slot)
    (unwind-protect
         (with-registered-select-relations (registered relations)
           (map-query-plan-rows plan registered
                                (lambda (row) (push row rows))))
      (reset-backend-transaction *backend*))
    (setf rows (nreverse rows))
    (check (= (length rows) 1)
           "pg_catalog.pg_replication_slots returns live slot rows")
    (when rows
      (let ((values (caar rows)))
        (check (equal (aref values 0) "view_slot")
               "replication-slot view exposes the slot name")
        (check (eq (aref values 1) t)
               "replication-slot view exposes active state")
        (check (= (aref values 2) 1024)
               "replication-slot view stores restart LSN numerically")
        (check (= (aref values 3) 3072)
               "replication-slot view stores confirmed flush LSN numerically")
        (check (equal (value->text (aref values 2) :pg-lsn) "0/00000400")
               "replication-slot view formats restart LSN")
        (check (equal (value->text (aref values 3) :pg-lsn) "0/00000C00")
               "replication-slot view formats confirmed flush LSN")
        (check (= (aref values 5) 3072)
               "replication-slot view reports retained WAL bytes")
        (check (equal (aref values 4) "reserved")
               "replication-slot view reports WAL status")))))

(defun test-create-table-cleanup-after-fsync-error ()
  (let* ((*catalog* (make-catalog))
         (*backend* (make-backend))
         (db (make-database :name "postgres" :oid 1))
         (original-fsync-index (symbol-function 'fsync-index))
         (caught nil))
    (setf (backend-database *backend*) "postgres"
          (gethash "postgres" (catalog-databases *catalog*)) db)
    (unwind-protect
         (progn
           (setf (symbol-function 'fsync-index)
                 (lambda (index)
                   (declare (ignore index))
                   (error "injected final index fsync failure")))
           (handler-case
               (exec-create-table
                nil
                '(:name "cleanup_test"
                  :columns ((:name "value" :type :int4 :typmod -1 :unique t))))
             (error (condition)
               (setf caught condition)))
           (check (typep caught 'error)
                  "CREATE TABLE re-signals final index fsync failure")
           (check (null (gethash "cleanup_test" (database-tables db)))
                  "CREATE TABLE cleanup removes table after final fsync failure"))
      (setf (symbol-function 'fsync-index) original-fsync-index))))

(defun test-analyze-parser-and-costed-join-order ()
  (check (equal (first (parse-statements "ANALYZE events"))
                '(:type :analyze :table "events" :other-tables nil :only-flags (nil)))
         "ANALYZE includes descendants of its named target by default")
  (check (and (catalog-change-p (first (parse-statements "ANALYZE events")))
              (not (ddl-p (first (parse-statements "ANALYZE events")))))
         "ANALYZE is non-transactional catalog work, not schema DDL")
  (let* ((column-a (make-pg-column :name "id" :type :int4 :typmod -1
                                   :attnum 1 :notnull nil))
         (column-b (make-pg-column :name "id" :type :int4 :typmod -1
                                   :attnum 1 :notnull nil))
         (table-a (make-pg-class
                   :oid 93001 :name "a" :relfilenode 93011
                   :columns (vector column-a) :indexes '(93021)
                   :statistics
                   (make-pg-table-statistics
                    :row-count 100000 :sample-count 1
                    :columns (vector (make-pg-column-statistics
                                      :null-fraction 0.0d0
                                      :distinct-count 100000
                                      :most-common-values nil)))))
         (table-b (make-pg-class
                   :oid 93002 :name "b" :relfilenode 93012
                   :columns (vector column-b) :indexes nil
                   :statistics
                   (make-pg-table-statistics
                    :row-count 100 :sample-count 1
                    :columns (vector (make-pg-column-statistics
                                      :null-fraction 0.0d0
                                      :distinct-count 100
                                      :most-common-values nil)))))
         (index-a (make-pg-index :oid 93021 :name "a_id_idx"
                                 :relfilenode 93031 :table-oid 93001
                                 :columns '(1) :valid-p t))
         (*catalog* (make-catalog))
         (database (make-database :name "postgres"))
         (original-resolver (symbol-function 'select-table-or-error))
         (original-indexes (symbol-function 'table-indexes))
         (original-buf-nblocks (symbol-function 'buf-nblocks)))
    (setf (gethash "postgres" (catalog-databases *catalog*)) database
          (gethash "a" (database-tables database)) table-a
          (gethash "b" (database-tables database)) table-b)
    (unwind-protect
         (progn
           (setf (symbol-function 'select-table-or-error)
                 (lambda (name)
                   (cond ((string= name "a") table-a)
                         ((string= name "b") table-b)
                         (t (error "unexpected test relation ~a" name))))
                 (symbol-function 'table-indexes)
                 (lambda (table)
                   (if (eq table table-a) (list index-a) nil))
                 (symbol-function 'buf-nblocks)
                 (lambda (relfilenode)
                   (case relfilenode
                     (93011 1000) (93012 10) (93031 2) (t 1))))
           (let* ((plan (plan-select-query
                         (first (parse-statements
                                 "SELECT a.id FROM a JOIN b ON a.id = b.id"))))
                  (prepared (query-plan-prepared plan))
                  (relations (getf prepared :relations))
                  (path-a (getf (first relations) :path))
                  (path-b (getf (second relations) :path)))
             (check (equal (getf prepared :join-order) '(1 0))
                    "greedy INNER join planning starts with the smaller relation")
             (check (eq (select-scan-path-kind path-b) :seq-scan)
                    "cheapest base input uses a sequential scan")
             (check (and (eq (select-scan-path-kind path-a) :index-scan)
                         (equal (select-scan-path-parameter-expr path-a)
                                '(:col 2 :type :int4 :typmod -1 :notnull nil
                                  :table-oid 93002 :attnum 1)))
                    "join planner chooses an indexed inner path keyed by outer Var")
             (check (find-if (lambda (node)
                               (and (eq (first node) :index-scan)
                                    (= (second node) 0)
                                    (seventh node)))
                             (collect-query-plan-nodes
                              (query-plan-physical plan)))
                    "physical plan retains the parameter expression for execution")))
      (setf (symbol-function 'select-table-or-error) original-resolver
            (symbol-function 'table-indexes) original-indexes
            (symbol-function 'buf-nblocks) original-buf-nblocks))))

(defun test-query-plan-index-lock-order ()
  (let* ((table-high (make-pg-class :oid 93011 :name "high" :relfilenode 93011
                                    :columns #()))
         (table-low (make-pg-class :oid 93012 :name "low" :relfilenode 93012
                                   :columns #()))
         (index-high (make-pg-index :oid 93021 :relfilenode 202
                                    :table-oid 93011 :columns '(1)))
         (index-low (make-pg-index :oid 93022 :relfilenode 101
                                   :table-oid 93012 :columns '(1)))
         (relations
           (list (list :table table-high
                       :path (make-select-scan-path :kind :index-scan
                                                    :index index-high))
                 (list :table table-low
                       :path (make-select-scan-path :kind :index-scan
                                                    :index index-low))))
         (plan
           (%make-query-plan
            :physical
            (list :nested-loop-join
                  (list :type :inner)
                  (list :index-scan 0 93011 93021 '(:bool t :type :bool) #(1))
                  (list :index-scan 1 93012 93022 '(:bool t :type :bool) #(1)))))
         (original-iterator (symbol-function 'make-resumable-query-plan-iterator))
         (expected-locks (mapcar #'btree-relation-lock '(202 101)))
         (executor-ran-under-locks-p nil))
    (unwind-protect
         (progn
           (check (equal (query-plan-index-relfilenodes plan relations) '(101 202))
                  "nested IndexScans resolve to sorted, deduplicated relation IDs")
           (setf (symbol-function 'make-resumable-query-plan-iterator)
                 (lambda (query registered &key projected-only-p borrow-row-values-p wire-text-receiver)
                   (declare (ignore query registered projected-only-p borrow-row-values-p))
                   (check (null wire-text-receiver) "ordinary plan consumers retain decoded SQL values")
                   (setf executor-ran-under-locks-p
                         (and (every #'btree-read-lease-active-p *btree-read-leases*)
                              (equal (mapcar #'btree-read-lease-lock-state *btree-read-leases*)
                                     expected-locks)))
                   (make-sql-iterator (lambda () (values nil nil)))))
           (map-query-plan-rows plan relations #'identity)
           (check executor-ran-under-locks-p
                  "executor starts only after the full sorted index read-lock set"))
      (setf (symbol-function 'make-resumable-query-plan-iterator) original-iterator))))

(defun test-select-toast-reader-domain ()
  (with-test-catalog (db)
    (let* ((toast (make-pg-toast :oid 100 :relfilenode 104 :index-relfilenode 102))
           (table (make-pg-class :oid 101 :name "toast_reader" :relfilenode 101 :columns #() :toast toast))
           (spec (list :table table :columns (pg-class-columns table)
                       :path (make-select-scan-path :kind :seq-scan)))
           (relations (list spec))
           (plan (%make-query-plan :physical '(:result)))
           (*session-toast-index* nil)
           (original-nblocks (symbol-function 'buf-nblocks)))
      (setf (gethash (pg-class-name table) (database-tables db)) table)
      (unwind-protect
           (progn
             (check (equal (select-relation-reader-relfilenodes relations) '(101 104 102))
                    "SELECT captures parent and owned TOAST relations")
             (setf (symbol-function 'buf-nblocks)
                   (lambda (node) (declare (ignore node)) 2))
             (check (equal (query-plan-index-relfilenodes plan relations) '(102))
                    "sequential SELECT includes the TOAST index in its lease domain")
             (with-write-lock
               (revalidate-select-relations relations)
               (setf (pg-toast-index-relfilenode toast) 103)
               (check (equal (getf spec :registered-toast-nodes) '(104 102))
                      "captured TOAST node identities survive catalog mutation")
               (check (signals-sqlstate-p "0A000" (revalidate-select-relations relations))
                      "SELECT rejects a changed TOAST node")
               (check (signals-sqlstate-p "0A000" (revalidate-subquery-relations relations))
                      "DML subqueries reject a changed TOAST node"))
             (setf (symbol-function 'buf-nblocks)
                   (lambda (node) (declare (ignore node)) 1)
                   *session-toast-index* nil)
             (check (signals-sqlstate-p "XX001" (query-plan-index-relfilenodes plan relations))
                    "missing TOAST index is rejected before initialization"))
        (setf (symbol-function 'buf-nblocks) original-nblocks)))))

(defun test-index-scan-limit-stops-duplicate-candidates ()
  (let* ((columns (vector (make-pg-column :name "k" :type :int4 :typmod -1 :attnum 1)
                          (make-pg-column :name "payload" :type :int4 :typmod -1 :attnum 2)))
         (table (make-pg-class :oid 91011 :name "limit_index_test"
                               :relfilenode 91012 :columns columns))
         (index (make-pg-index :oid 91013 :relfilenode 91014
                               :table-oid 91011 :columns '(1)))
         (path (make-select-scan-path :kind :index-scan :index index
                                      :qual '(:bool t :type :bool)
                                      :key #(10)))
         (scan-node (list :index-scan 0 91011 91013
                          '(:bool t :type :bool) #(10)))
         (target (list :expr '(:col 2 :type :int4 :typmod -1)
                       :name "payload" :type :int4 :typmod -1
                       :table-oid 0 :attnum 0))
         (plan (%make-query-plan
                :physical (list :limit 1
                                (list :project (list target)
                                      (list :filter '(:bool t :type :bool)
                                            scan-node)))))
         (registered (list (list :table table :path path)))
         (original-btree-scan (symbol-function 'open-btree-equal-cursor-unlocked))
         (original-next-tid (symbol-function 'btree-cursor-next-tid))
         (*wal-ready* nil)
         (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 4 :curcid 1))
         (scan-calls 0)
         (candidate-visits 0)
         (seen nil))
    (smgr-create (pg-class-relfilenode table))
    (unwind-protect
         (progn
           (let ((page (page-init)))
             (loop for value from 1 to 3
                   do (assert (page-add-item
                               page (form-heap-tuple (vector 10 value) columns +frozen-xid+ 0 0 0 1))))
             (smgr-write (pg-class-relfilenode table) 0 page))
           (setf (symbol-function 'open-btree-equal-cursor-unlocked)
                 (lambda (relfilenode key)
                   (incf scan-calls)
                   (let ((cursor (make-btree-equal-cursor :relfilenode relfilenode :key key)))
                     (btree-load-equal-leaf
                      cursor (btree-page-build (loop for offset from 1 to 3 collect (list key 0 offset)) nil))
                     cursor))
                 (symbol-function 'btree-cursor-next-tid)
                 (lambda (cursor &optional scratch)
                   (incf candidate-visits)
                   (funcall original-next-tid cursor scratch)))
           (map-query-plan-rows
            plan registered
            (lambda (row) (push (aref (car row) 0) seen)))
           (check (and (equal seen '(1)) (= candidate-visits 1) (= scan-calls 1))
                  "LIMIT stops a duplicate-key cursor after its first candidate"))
      (setf (symbol-function 'open-btree-equal-cursor-unlocked) original-btree-scan
            (symbol-function 'btree-cursor-next-tid) original-next-tid)
      (smgr-forget (pg-class-relfilenode table) :delete t))
    (let* ((logical-scan
             (select-scan-plan-form 0 (list :table table) path nil))
           (physical-scan
             (select-scan-plan-form 0 (list :table table) path t))
           (metadata (make-plan-node-metadata
                      :selection-rule :equality-index))
           (plan (%make-query-plan
                  :physical (list :project nil
                                  (list :filter '(:bool t :type :bool)
                                        physical-scan)))))
      (setf (gethash physical-scan (query-plan-metadata plan)) metadata)
      (check (eq (first logical-scan) :scan)
             "logical plans keep the access method abstract")
      (check (eq (first physical-scan) :index-scan)
             "physical plans expose the selected IndexScan")
      (let* ((wrong-table (make-pg-class :oid 91015 :name "other_table"
                                         :relfilenode 91016 :columns #()))
             (caught nil))
        (handler-case
            (physical-scan-relation
             physical-scan (list (list :table wrong-table)))
          (error (condition) (setf caught condition)))
        (check caught
               "physical scans reject a registered table with a mismatched OID"))
      (let* ((wrong-index (make-pg-index :oid 91013 :relfilenode 91017
                                         :table-oid 91015 :columns '(1)))
             (wrong-path (make-select-scan-path
                          :kind :index-scan :index wrong-index
                          :qual '(:bool t :type :bool) :key #(10)))
             (index-node (select-scan-plan-form
                          0 (list :table table) path t))
             (caught nil))
        (handler-case
            (physical-scan-path
             index-node (list :table table :path wrong-path))
          (error (condition) (setf caught condition)))
        (check caught
               "physical IndexScan rejects an index owned by another table")
        (setf caught nil)
        (handler-case
            (format-query-plan
             (%make-query-plan :physical index-node)
             (list (list :table table :path wrong-path)))
          (error (condition) (setf caught condition)))
        (check caught
               "EXPLAIN formatting rejects an index path inconsistent with its node"))
      (reconcile-query-plan-access-paths
       plan (list (list :table table
                        :path (make-select-scan-path :kind :seq-scan))))
      (check (eq (first physical-scan) :seq-scan)
             "index replacement rewrites the executable plan to SeqScan")
      (check (eq (plan-node-metadata-selection-rule metadata)
                 :sequential-fallback)
             "plan metadata records a stale-index fallback"))))

(defun test-relation-build-own-xid ()
  (let ((relfilenode 987653)
        (xid 987654))
    (setf (gethash relfilenode *relation-writers*) (list xid))
    (let ((token (acquire-relation-build-lock relfilenode xid)))
      (check (eq token (gethash relfilenode *relation-builders*))
             "relation build ignores its own writer XID")
      (release-relation-build-lock relfilenode token))
    (remhash relfilenode *relation-writers*)))

(defun test-parse-error-aborts-transaction ()
  (let ((path (merge-pathnames "parse-error.out" *pgdata*)))
    (setf (backend-state *backend*) :in-progress
          (backend-explicit *backend*) t
          (backend-command-id *backend*) 0)
    (with-open-file (stream path
                            :direction :output
                            :if-exists :supersede
                            :if-does-not-exist :create
                            :element-type '(unsigned-byte 8))
      (exec-simple-query stream "select from;"))
    (check (eq (backend-state *backend*) :aborted)
           "a parse error aborts an explicit transaction")
    (with-open-file (stream path
                            :direction :output
                            :if-exists :supersede
                            :if-does-not-exist :create
                            :element-type '(unsigned-byte 8))
      (exec-simple-query stream "select 1;"))
    (check (eq (backend-state *backend*) :aborted)
           "aborted transaction stays aborted")
    (abort-transaction)
    (check (eq (backend-state *backend*) :idle)
           "abort clears the transaction state")))
