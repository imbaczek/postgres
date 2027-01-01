;;;; Database identity, standalone DDL and durable publication.

(in-package #:pg)

(cl-spec:defproperty database-lookup-preserves-absence
    ((suffix (range integer 0 999999)) (next (range integer 16384 4294967294)))
  (:about get-database)
  (:trials (:normal 128))
  (with-test-catalog (db)
    (let ((name (format nil "typo_~d" suffix)))
      (setf (catalog-next-oid *catalog*) next)
      (and (signals-sqlstate-p "3D000" (get-database name))
           (= 1 (hash-table-count (catalog-databases *catalog*)))
           (eq db (current-database))
           (= next (catalog-next-oid *catalog*))))))

(cl-spec:defproperty database-creation-needs-pristine-source
    ((mask (range integer 0 255)))
  (:about database-empty-p)
  (:trials (:normal 256))
  (let ((db (make-database :name "source" :oid 17000)))
    (index-database-routines db)
    (loop for get-map in (list #'database-tables #'database-indexes #'database-routines
                               #'database-sequences #'database-publications #'database-language-acls
                               #'database-native-routine-namespaces #'database-applied-logical-event-ids)
          for bit from 0
          when (logbitp bit mask) do (setf (gethash bit (funcall get-map db)) nil))
    (eq (zerop mask) (not (null (database-empty-p db))))))

(cl-spec:defproperty database-probes-follow-portal-values
    ((offset (range integer 0 64)) (i (range integer 0 2)))
  (:about select-catalog-row-source)
  (:trials (:normal 96))
  (let* ((*catalog* (make-bootstrap-catalog))
         (*backend* (make-backend :database "postgres"))
         (rel (make-sql-system-relation (sql-system-relation-definition 1262)))
         (source (list :row-source 'sql-database-rows :columns (pg-class-columns rel) :offset offset))
         (all (sql-database-rows))
         (expected (nth i all))
         (name (list :col (+ offset 2) :type :name))
         (oid (list :col (1+ offset) :type :oid))
         (current '(:func "current_database" nil :type :name :builtin-argument-types nil)))
    (flet ((scan (left right)
             (select-catalog-row-source source (list :binop "=" left right :type :bool))))
      (let ((by-name (scan '(:parameter 1 :type :name) name))
            (by-oid (scan oid (list :const (svref expected 0) :type :oid)))
            (by-session (scan name current))
            (shadow (scan name (append current '(:routine-oid 17000)))))
        (and (equalp (funcall by-oid) (list expected))
             (let ((*query-parameter-values* (vector (svref expected 1))))
               (equalp (funcall by-name) (list expected)))
             (let ((*query-parameter-values* (vector "absent"))) (null (funcall by-name)))
             (let ((*query-parameter-values* (vector +null+))) (equalp (funcall by-name) all))
             (equalp (funcall shadow) all)
             (loop for row in all
                   always (let ((*backend* (make-backend :database (svref row 1))))
                            (equalp (funcall by-session) (list row)))))))))

(rove:deftest database-lookup-is-read-only
    (unit-check-property 'database-lookup-preserves-absence :seed 3617))

(rove:deftest database-checks-all-local-objects
    (unit-check-property 'database-creation-needs-pristine-source :seed 3618))

(rove:deftest database-probes-resolve-at-execution
    (unit-check-property 'database-probes-follow-portal-values :seed 3627))

(rove:deftest startup-admits-known-databases-only
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (next (catalog-next-oid *catalog*)))
      (flet ((denied (name state)
               (handler-case (progn (startup-database name) nil)
                 (pg-error (e) (and (fatal-error-p e) (equal (pg-error-sqlstate e) state))))))
        (rove:ok (denied "typo" "3D000"))
        (rove:ok (denied "template0" "55000"))
        (rove:ok (null (backend-database-oid *backend*)))
        (rove:ok (= next (catalog-next-oid *catalog*)))
        (rove:ok (= 3 (hash-table-count (catalog-databases *catalog*))))
        (rove:ok (eq (current-database) (startup-database "postgres")))
        (rove:ok (= 5 (backend-database-oid *backend*))))))

(rove:deftest database-name-reuse-does-not-redirect-an-admitted-backend
    (with-test-catalog (db :database "reused" :oid 17000)
      (let ((databases (catalog-databases *catalog*)))
        (rove:ok (eq db (startup-database "reused")))
        (remhash "reused" databases)
        (rove:ok (signals-sqlstate-p "57P04" (current-database)))
        (setf (gethash "reused" databases) (make-database :name "reused" :oid 17001))
        (rove:ok (signals-sqlstate-p "57P04" (current-database))))))

(rove:deftest database-ddl-needs-bootstrap-administration
    (let ((*catalog* (make-bootstrap-catalog))
          (*backend* (make-backend :startup-user "restricted" :database "template1")))
      (rove:ok (signals-sqlstate-p "42501" (publish-database-change '(:type :create-database :name "never"))))
      (rove:ok (signals-sqlstate-p "42501" (publish-database-change '(:type :drop-database :name "postgres"))))
      (setf (backend-startup-user *backend*) "postgres")
      (rove:ok (signals-sqlstate-p "0A000" (publish-database-change '(:type :drop-database :name "postgres"))))
      (rove:ok (= 3 (hash-table-count (catalog-databases *catalog*))))))

(rove:deftest database-drop-guards-logical-ownership
    (let* ((*catalog* (make-bootstrap-catalog)) (*backend* (make-backend))
                                                (*wal-replication-slots* (make-hash-table))
                                                (*wal-logical-catalog-event-interests* (make-hash-table))
                                                (db (make-database :oid 17000 :name "target")))
      (setf (gethash "target" (catalog-databases *catalog*)) db)
      (setf (gethash :export *wal-logical-catalog-event-interests*) 17000)
      (rove:ok (signals-sqlstate-p "55006" (check-database-drop db)))
      (clrhash *wal-logical-catalog-event-interests*)
      (dolist (status '(:reserved :lost))
        (setf (gethash :slot *wal-replication-slots*) (make-wal-replication-slot :database-oid 17000
                                                                                 :wal-status status))
        (rove:ok (signals-sqlstate-p "55006" (check-database-drop db))))
      (setf (gethash :slot *wal-replication-slots*) (make-wal-replication-slot :database-oid 17001))
      (dolist (name +logical-private-schema-table-names+)
        (setf (gethash name (database-tables db)) (make-pg-class :name name))
        (rove:ok (signals-sqlstate-p "55006" (check-database-drop db)))
        (remhash name (database-tables db)))
      (rove:ok (null (check-database-drop db)))))

(rove:deftest database-drop-fences-a-deferred-chunked-image
    (let* ((*catalog* (make-bootstrap-catalog))
           (*physical-recovery-state* (list :timeline-policy (list :target 1)))
           (*physical-receive-store* (%make-physical-store))
           (*last-replay-lsn* 64)
           (*backend* (make-backend))
           (payload (wal-encode-catalog-payload (catalog-image-bytes) nil))
           (chunk (make-wal-record :type +wal-record-catalog-chunk+ :xid 0
                                   :payload (wal-encode-catalog-chunk-payload payload 0 1)))
           (terminal (make-wal-record :type +wal-record-catalog-commit+ :xid 30
                                      :payload (wal-encode-catalog-transaction-commit 42 payload)))
           (db (make-database :name "old" :oid 17777)))
      (setf (gethash "old" (catalog-databases *catalog*)) db)
      (with-physical-replay-staging ()
        (wal-recovery-reset-batch t)
        (wal-recovery-stage-batch-record chunk #'error)
        (physical-row-replay-check-database-conflict terminal))
      (rove:ok (eq db (get-database "old")))
      (rove:ok (= 64 *last-replay-lsn*))
      (rove:ok (signals-sqlstate-p "3D000" (startup-database "old")))
      (rove:ok (not (physical-row-replay-probe-catalog-p chunk)))
      (let ((*last-replay-lsn* 96))
        (rove:ok (null (physical-deferred-catalog-fence))))
      (let ((*physical-receive-store* (%make-physical-store)))
        (rove:ok (null (physical-deferred-catalog-fence))))
      (setf (getf *physical-recovery-state* :timeline-policy) (list :target 2))
      (rove:ok (eq db (startup-database "old")))))

(rove:deftest database-drop-protects-internal-workers
    (let* ((*catalog* (make-bootstrap-catalog))
           (db (make-database :oid 17000 :name "target"))
           (caller (make-backend)))
      (setf (gethash "target" (catalog-databases *catalog*)) db)
      (rove:ok (eq :tested
                   (catch 'done
                     (call-with-maintenance-backend
                      db "vacuum"
                      (lambda ()
                        (rove:ok (eq db (current-database)))
                        (let ((*backend* caller))
                          (rove:ok (signals-sqlstate-p "55006" (check-database-drop db))))
                        (throw 'done :tested))))))
      (rove:ok (zerop (database-maintenance-users db)))
      (setf (gethash "target" (catalog-databases *catalog*)) (make-database :oid 17001 :name "target"))
      (rove:ok (eq :stale (call-with-maintenance-backend db "vacuum" (constantly :wrong))))))

(rove:deftest database-drop-rejects-cross-database-storage
    (let* ((*catalog* (make-bootstrap-catalog)) (*backend* (make-backend))
                                                (db (make-database :oid 17000 :name "target"))
                                                (original (catalog-databases *catalog*)))
      (setf (gethash "target" original) db
            (gethash "t" (database-tables (current-database))) (make-pg-class :name "t" :relfilenode 17002)
            (gethash "i" (database-indexes db)) (make-pg-index :name "i" :relfilenode 17002))
      (rove:ok (signals-sqlstate-p "XX001" (publish-database-change '(:type :drop-database :name "target"))))
      (rove:ok (eq original (catalog-databases *catalog*)))
      (rove:ok (eq db (get-database "target")))))
