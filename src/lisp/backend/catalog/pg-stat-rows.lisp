;;;; Backend activity, session visibility and statement statistics.

(in-package #:pg)

(defun activity-viewer ()
  "Snapshot the viewer's role and inherited grants for one activity scan."
  (multiple-value-bind (viewer superuser-p) (sql-current-role-identity)
    (if (or superuser-p (null viewer))
        (values viewer superuser-p nil)
        ;; Role commits replace the catalog map, so this traversal can keep
        ;; its snapshot without taking a write lock during a view scan.
        (let ((memberships (sql-role-memberships)))
          (values viewer
                  (or (eql viewer +pg-read-all-stats-role-oid+)
                      (sql-role-membership-p viewer +pg-read-all-stats-role-oid+ :usage memberships))
                  memberships)))))

(defun activity-details-visible-p (owner viewer privileged-p memberships)
  "Apply the viewer's inherited role privileges to one activity owner."
  (or privileged-p
      (and viewer (integerp owner)
           (or (eql viewer owner) (sql-role-membership-p viewer owner :usage memberships)))))

(defun activity-client-inet (address)
  (if address
      (make-sql-inet :address address :prefix (* 8 (length address)))
      +null+))

(defun make-activity-result-iterator (pid)
  "Snapshot activity for the selected backend, or all for SQL NULL."
  (make-sql-record-iterator
   +activity-result-fields+
   (sql-activity-snapshot-rows (if (eql pid -1) +null+ pid)
                               #'sql-native-activity-row :include-starting-p t)))

(defun write-sql-statement-phase (row offset phase)
  (let ((count (statement-phase-statistics-count phase)))
    (setf (aref row offset) count
          (aref row (+ offset 1)) (statement-phase-statistics-total phase)
          (aref row (+ offset 2)) (statement-phase-statistics-minimum phase)
          (aref row (+ offset 3)) (statement-phase-statistics-maximum phase)
          (aref row (+ offset 4)) (statement-phase-statistics-mean phase)
          (aref row (+ offset 5))
          (if (> count 1)
              (sqrt (/ (max 0.0d0 (statement-phase-statistics-m2 phase)) count))
              0.0d0))))

(defun sql-lisp-runtime-stats-rows ()
  "Sample process-wide SBCL counters without running a collection."
  (let ((revision (startup-setting-show-value "pg_lisp.build_revision")))
    (list (vector (internal-time-ticks->milliseconds sb-ext:*gc-run-time*)
                  (sb-ext:get-bytes-consed)
                  (sb-kernel:dynamic-usage)
                  (if (and revision (plusp (length revision))) revision +null+)))))

(defmacro sql-statement-resource-row ((usage errors cancellations) &rest prefix)
  "Emit the SQL-STATEMENT-RESOURCE-FIELDS suffix without an intermediate vector."
  (let* ((data (gensym "USAGE"))
         (columns (sql-statement-resource-projection data errors cancellations)))
    `(let ((,data ,usage))
       (vector ,@prefix ,@(mapcar #'second columns)))))

(defun sql-statement-statistics-shard-row (shard index totals-p)
  "Sample one shard under its mutex. Walk the FIFO so that a large store
after a reset costs only as much as its live entries."
  (let ((calls 0) (rows 0) (milliseconds 0.0d0) (errors 0) (canceled 0)
                  (capacity (statement-statistics-shard-capacity shard))
                  (budget (statement-statistics-shard-text-budget shard))
                  (usage (when totals-p (make-statement-resource-usage))))
    (multiple-value-bind (count bytes evictions)
        (sb-thread:with-mutex ((statement-statistics-shard-mutex shard))
          (when totals-p
            (loop for entry = (statement-statistics-shard-oldest shard)
                    then (statement-statistics-entry-next entry)
                  while entry
                  when (third (statement-statistics-entry-key entry))
                    do (let ((phase (statement-statistics-entry-execution entry))
                             (resources (statement-statistics-entry-resources entry)))
                         (incf calls (statement-phase-statistics-count phase))
                         (incf rows (statement-statistics-entry-rows entry))
                         (incf milliseconds (statement-phase-statistics-total phase))
                         (incf errors (statement-statistics-entry-execution-errors entry))
                         (incf canceled (statement-statistics-entry-execution-cancellations entry))
                         (when resources (add-statement-resource-usage usage resources)))))
          (values (hash-table-count (statement-statistics-shard-entries shard))
                  (statement-statistics-shard-text-bytes shard)
                  (statement-statistics-shard-evictions shard)))
      (if totals-p
          (sql-statement-resource-row (usage errors canceled)
                                      index count capacity bytes budget evictions calls rows milliseconds)
          (vector index count capacity bytes budget evictions)))))

(defun sql-statement-statistics-shard-rows (&optional (totals-p t))
  "Capacity covers the whole shard. Execution totals count only top-level statements.
Totals cover retained entries and can decrease after eviction or reset.
As in SNAPSHOT-STATEMENT-STATISTICS, shards are sampled independently."
  (unless (nth-value 1 (activity-viewer))
    (ereport "42501" "permission denied to read statement shard statistics"))
  (loop for shard across (or *statement-statistics-store* #())
        for index from 0
        do (check-for-interrupts)
        collect (sql-statement-statistics-shard-row shard index totals-p)))

(defun sql-statement-statistics-pressure-rows ()
  "Read only occupancy, text charge and evictions. Selecting fewer columns
from the full view still walks every retained statement."
  (sql-statement-statistics-shard-rows nil))

(defun sql-statement-statistics-info-rows ()
  (let ((store *statement-statistics-store*))
    (when store
      (multiple-value-bind (evictions reset-time) (statement-statistics-info store)
        (list (vector evictions (or reset-time +null+)))))))

(defun make-statement-statistics-info-iterator ()
  (make-sql-record-iterator +statement-statistics-info-fields+
                            (sql-statement-statistics-info-rows)))

(defun sql-statement-statistics-reset (&optional (userid 0) (dbid 0) (queryid 0) minmax-only)
  "Clear cumulative statistics and return the PostgreSQL timestamp of the reset."
  (let* ((name (and *backend* (backend-startup-user *backend*)))
         (role (and name *catalog* (gethash name (catalog-roles *catalog*))))
         (store *statement-statistics-store*))
    (unless (if role (pg-role-superuser-p role) (equal name "postgres"))
      (ereport "42501" "permission denied for function pg_stat_statements_reset"))
    (if store
        (reset-statement-statistics store (lambda () (sql-current-local-microseconds nil nil))
                                    userid dbid queryid minmax-only)
        +null+)))

(defun sql-statement-statistics-resource-rows ()
  "Report completed execution resources in native units."
  (let ((store *statement-statistics-store*))
    (when store
      (multiple-value-bind (userid superuser-p) (sql-current-role-identity)
        (loop with empty-usage = (make-statement-resource-usage)
              for entry in (snapshot-statement-statistics store nil)
              for resources = (statement-statistics-entry-resources entry)
              for usage = (or resources empty-usage)
              for errors = (statement-statistics-entry-execution-errors entry)
              for cancellations = (statement-statistics-entry-execution-cancellations entry)
              when (or resources (plusp errors) (plusp cancellations))
                collect
                (destructuring-bind (owner database toplevel queryid)
                    (statement-statistics-entry-key entry)
                  (sql-statement-resource-row (usage errors cancellations)
                                              owner database toplevel
                                              (if (or superuser-p (eql userid owner)) queryid +null+))))))))

(defun sql-statement-statistics-rows (&optional (showtext t))
  "Adapt detached cumulative entries to the supported pg_stat_statements columns."
  (let ((store *statement-statistics-store*))
    (when store
      (multiple-value-bind (userid superuser-p) (sql-current-role-identity)
        (loop for entry in (snapshot-statement-statistics store showtext)
              when (or (plusp (statement-phase-statistics-count
                               (statement-statistics-entry-planning entry)))
                       (plusp (statement-phase-statistics-count
                               (statement-statistics-entry-execution entry))))
                collect
                (destructuring-bind (owner database toplevel queryid)
                    (statement-statistics-entry-key entry)
                  (let* ((visible-p (or superuser-p (eql userid owner)))
                         (row (make-array (length +sql-statement-statistics-fields+)
                                          :initial-element +null+)))
                    (setf (aref row 0) owner
                          (aref row 1) database
                          (aref row 2) toplevel
                          (aref row 3) (if visible-p queryid +null+)
                          (aref row 4) (cond ((not showtext) +null+)
                                             (visible-p
                                              (or (statement-statistics-entry-text entry) +null+))
                                             (t "<insufficient privilege>"))
                          (aref row 17) (statement-statistics-entry-rows entry)
                          (aref row 52) (statement-statistics-entry-stats-since entry)
                          (aref row 53) (statement-statistics-entry-minmax-stats-since entry))
                    (write-sql-statement-phase row 5 (statement-statistics-entry-planning entry))
                    (write-sql-statement-phase row 11 (statement-statistics-entry-execution entry))
                    row)))))))

(defun make-statement-statistics-result-iterator (showtext)
  (make-sql-record-iterator +statement-statistics-result-fields+
                            (unless (eq showtext +null+)
                              (sql-statement-statistics-rows showtext))))

(defun backend-wait-event-labels (event)
  "Return the SQL wait class and name for a published backend wait."
  (case event
    (:relation (values "Lock" "relation"))
    (:transactionid (values "Lock" "transactionid"))
    (:btree (values "LWLock" "BtreeRelation"))
    (:client-read (values "Client" "ClientRead"))
    (:client-write (values "Client" "ClientWrite"))
    (:data-file-read (values "IO" "DataFileRead"))
    (:data-file-write (values "IO" "DataFileWrite"))
    (:wal-write (values "IO" "WALWrite"))
    (:wal-sync (values "IO" "WALSync"))
    (:sync-rep (values "IPC" "SyncRep"))
    (otherwise (values +null+ +null+))))

(defun activity-backend-xid-under-lock (backend)
  "Report the low word of an XID still registered to this backend."
  (let ((xid (backend-xid backend)))
    (if (and xid (eq backend (gethash xid *active-xid-backends*)))
        (logand xid +xid-mask+)
        +null+)))

(defun sql-activity-view-row (backend client-address viewer privileged-p memberships &optional client-port xmin
                                                                                       (xid (sb-thread:with-mutex (*xid-lock*)
                                                                                              (activity-backend-xid-under-lock backend))))
  "Capture a coherent activity snapshot before copying and formatting its fields."
  (let* ((name (backend-startup-user backend))
         (role (authentication-committed-role name))
         (userid (cond (role (pg-role-oid role))
                       ((equal name "postgres") +bootstrap-role-oid+)
                       (t +null+)))
         (visible-p (activity-details-visible-p userid viewer privileged-p memberships))
         (database-oid (backend-database-oid backend)))
    (multiple-value-bind (application started query-start state-change wait state queryid query replication)
        (sb-thread:with-mutex (*live-operation-lock*)
          (sb-thread:with-mutex ((backend-frame-lock backend))
            ;; These strings are replaced on publication, so the captured
            ;; references remain valid after releasing the activity mutex.
            (values (backend-application-name backend)
                    (and visible-p (backend-transaction-start-unix-microseconds backend))
                    (and visible-p (backend-activity-query-start backend))
                    (and visible-p (backend-activity-state-change backend))
                    (and visible-p (backend-activity-wait-event backend))
                    (when visible-p
                      (cond ((backend-activity-starting-p backend) "starting")
                            ((backend-executing backend) "active")
                            ((eq (backend-state backend) :aborted) "idle in transaction (aborted)")
                            ((eq (backend-state backend) :in-progress) "idle in transaction")
                            (t "idle")))
                    (and visible-p (backend-activity-queryid backend))
                    (and visible-p (backend-activity-query backend))
                    (backend-replication-mode backend))))
      (multiple-value-bind (wait-type wait-name) (backend-wait-event-labels wait)
        (flet ((timestamp (stamp)
                 (if stamp (sql-current-local-microseconds nil stamp) +null+)))
          (values
           (vector (or database-oid +null+)
                   (if database-oid (backend-database backend) +null+)
                   (backend-pid backend) +null+ userid name
                   (copy-seq (or application ""))
                   (activity-client-inet (and visible-p client-address))
                   (let ((hostname (and visible-p (backend-client-hostname backend))))
                     (if hostname (copy-seq hostname) +null+))
                   (if (and visible-p client-port) client-port +null+)
                   (timestamp (and visible-p (backend-activity-backend-start backend)))
                   (timestamp started) (timestamp query-start) (timestamp state-change)
                   wait-type wait-name (or state +null+)
                   xid
                   (if xmin (logand xmin +xid-mask+) +null+)
                   (or queryid +null+)
                   (cond (query (copy-seq query))
                         (visible-p +null+)
                         (t "<insufficient privilege>"))
                   (if visible-p (if replication "walsender" "client backend") +null+))
           visible-p))))))

(defun sql-native-activity-row (row visible-p)
  "Project a captured activity row in pg_stat_get_activity OUT order."
  (let ((transport-flag (if visible-p nil +null+)))
    (vector (aref row 0) (aref row 2) (aref row 4) (aref row 6)
            (aref row 16) (aref row 20) (aref row 14) (aref row 15)
            (aref row 11) (aref row 12) (aref row 10) (aref row 13)
            (aref row 7) (aref row 8) (aref row 9) (aref row 17) (aref row 18)
            (aref row 21) transport-flag +null+ +null+ +null+ +null+ +null+ +null+
            transport-flag +null+ transport-flag transport-flag (aref row 3) (aref row 19))))

(defun sql-activity-snapshot-rows (pid project &key include-starting-p)
  "Copy backend membership before sampling activity and applying its visibility policy."
  (multiple-value-bind (viewer privileged-p memberships) (activity-viewer)
    (let ((backends
            (sb-thread:with-mutex (*backend-registry-lock*)
              (loop for backend being the hash-values of *backend-registry*
                    for admitted = (gethash backend *backend-admission-classes*)
                    when (and (or admitted include-starting-p)
                              (or (eq pid +null+) (= pid (backend-pid backend))))
                      collect (list backend admitted
                                    (gethash backend *backend-client-addresses*)
                                    (gethash backend *backend-client-ports*))))))
      (multiple-value-bind (xmins xids)
          (sb-thread:with-mutex (*xid-lock*)
            (values (active-snapshot-xmins-by-backend)
                    (mapcar (lambda (entry) (activity-backend-xid-under-lock (car entry)))
                            backends)))
        (mapcar (lambda (entry xid)
                  (destructuring-bind (backend admitted address port) entry
                    (if admitted
                        (multiple-value-bind (row visible-p)
                            (sql-activity-view-row backend address viewer privileged-p memberships port
                                                   (gethash backend xmins) xid)
                          (funcall project row visible-p))
                        ;; A provisional backend has no authenticated catalog identity.
                        (let ((row (make-array (length +sql-activity-view-fields+)
                                               :initial-element +null+)))
                          (setf (aref row 2) (backend-pid backend)
                                (aref row 6) (copy-seq (or (backend-application-name backend) "")))
                          (funcall project row nil)))))
                backends xids)))))

(defun sql-activity-view-rows ()
  (sql-activity-snapshot-rows +null+
                              (lambda (row visible-p)
                                (declare (ignore visible-p))
                                row)))

(defun sql-table-analyze-rows (include-toast-p)
  "Snapshot analysis counters for visible heaps in the current database."
  (with-catalog-read-lock
    (sb-thread:with-mutex (*maintenance-counters-lock*)
      (let ((rows nil))
        (flet ((emit (oid schema name node)
                 (let* ((entry (gethash node *maintenance-counters*))
                        (stats (if entry (maintenance-counters-analyze entry)
                                   (staged-analyze-counters node))))
                   (push (vector oid schema name
                                 (if stats (analyze-counters-changes stats) 0)
                                 (or (and stats (analyze-counters-last stats)) +null+)
                                 (or (and stats (analyze-counters-last-auto stats)) +null+)
                                 (if stats (analyze-counters-count stats) 0)
                                 (if stats (analyze-counters-auto-count stats) 0)
                                 (if stats (float (analyze-counters-total-ms stats) 1d0) 0d0)
                                 (if stats (float (analyze-counters-total-auto-ms stats) 1d0) 0d0))
                         rows))))
          (catalog-map-visible-relations
           (lambda (name table)
             (let ((node (pg-class-relfilenode table))
                   (toast (pg-class-toast table)))
               (when (or node (pg-class-partitioning table))
                 (emit (pg-class-oid table) "public" name
                       (table-admission-node table))
                 (when (and include-toast-p toast)
                   (emit (pg-toast-oid toast) "pg_toast"
                         (format nil "pg_toast_~d" (pg-class-oid table))
                         (pg-toast-relfilenode toast))))))
           (current-database) :table))
        rows))))

(defun sql-user-table-analyze-rows ()
  (sql-table-analyze-rows nil))

(defun sql-all-table-analyze-rows ()
  (sql-table-analyze-rows t))
