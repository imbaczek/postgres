;;;; Replication status functions, slots, publications and membership.

(in-package #:pg)

(defun sql-wal-sender-row (snapshot)
  "Convert a detached sender snapshot to C's twelve-column status record.
Report its captured priority and synchronous state; unknown positions and lag are NULL."
  (flet ((nullable-position (key)
           (let ((value (getf snapshot key)))
             (if (or (null value) (zerop value)) +null+ value))))
    (vector (getf snapshot :pid) (getf snapshot :state)
            (nullable-position :sent-lsn) (nullable-position :write-lsn)
            (nullable-position :flush-lsn) (nullable-position :replay-lsn)
            +null+ +null+ +null+ (getf snapshot :sync-priority)
            (getf snapshot :sync-state) (nullable-position :reply-time))))

(defun make-wal-sender-result-iterator ()
  (make-sql-record-iterator +wal-sender-result-fields+
                            (mapcar #'sql-wal-sender-row (wal-sender-snapshots))))

(defun wal-receiver-result ()
  "Return C's nullable receiver record; show only PID without pg_read_all_stats.
The conninfo includes a passfile path for Patroni, so its status fields need C's
role gate. The native pin is not a physical slot."
  (let ((statistics (physical-follow-statistics))
        (privileged-p (nth-value 1 (activity-viewer))))
    (when statistics
      (flet ((value (key &optional zero-is-null)
               (let ((value (getf statistics key)))
                 (if (or (not privileged-p) (null value)
                         (and zero-is-null (zerop value)))
                     +null+ value))))
        (return-from wal-receiver-result
          (make-sql-record
           :fields +wal-receiver-result-fields+
           :values (vector (or (getf statistics :pid) +null+) (value :status)
                           (value :receive-start-lsn t) (value :receive-start-tli)
                           (value :written-lsn t) (value :flushed-lsn t) (value :received-tli)
                           (value :last-send-time t) (value :last-receipt-time t)
                           (value :latest-end-lsn t) (value :latest-end-time t)
                           (value :public-slot) (value :host) (value :port) (value :conninfo))))))
    +null+))

(defun publication-table-result-rows (names &optional (relation-id nil relation-p))
  "Match the variadic SRF and C20's missing-publication-tolerant relation overload."
  (when (or (eq names +null+) (and relation-p (eq relation-id +null+)))
    (return-from publication-table-result-rows nil))
  (when (sql-array-p names)
    (unless (eq (sql-array-element-type-id names) :text)
      (ereport "42804" "publication names must be a text array"))
    (setf names (sql-array-elements names)))
  (unless (and (vectorp names) (not (stringp names)))
    (ereport "42804" "publication names must be a text array"))
  (with-write-lock
    (let* ((database (current-database))
           (publications (catalog-transaction-publications
                          (and *backend* (backend-catalog-transaction *backend*)) database))
           (rows nil))
      (when (and relation-p (not (find-table-by-oid relation-id)))
        (return-from publication-table-result-rows nil))
      (when (find +null+ names :test #'eq)
        (ereport "22004" "null array element not allowed"))
      (loop for name across names
            for publication = (gethash name publications)
            do (unless (or publication relation-p)
                 (ereport "42704" "publication ~s does not exist" name))
               (when publication
                 (unless (pg-publication-oid publication)
                   (error "Publication has no durable OID"))
                 (dolist (table
                          (sort (loop for table-name in
                                                     (publication-selected-table-names publication database)
                                      for table = (gethash table-name (database-tables database))
                                      when (or (not relation-p) (= relation-id (pg-class-oid table)))
                                        collect table)
                                #'< :key #'pg-class-oid))
                   (let ((entry (publication-table-entry publication (pg-class-name table))))
                     (when (getf entry :filter)
                       (ereport "0A000" "publication row-filter pg_node_tree output is not supported"))
                     (push (make-sql-record
                            :fields +publication-table-result-fields+
                            :values (vector
                                     (pg-publication-oid publication) (pg-class-oid table)
                                     (let ((attnums (loop for column across (pg-class-columns table)
                                                          unless (pg-column-dropped-p column)
                                                            collect (pg-column-attnum column))))
                                       (if attnums (coerce attnums 'vector) +null+))
                                     +null+))
                           rows)))))
      (nreverse rows))))

(defun make-publication-table-result-iterator (names &optional (relation-id nil relation-p))
  (let ((rows (if relation-p (publication-table-result-rows names relation-id)
                  (publication-table-result-rows names))))
    (lambda ()
      (if rows (values (pop rows) t) (values nil nil)))))

(defun sql-replication-slot-row (row)
  "Adapt the private logical WAL snapshot to typed SQL values and column order."
  (flet ((lsn (slot)
           (let ((value (aref row slot)))
             (if (eq value +null+) value (sql-pg-lsn-input value)))))
    (vector (aref row 0) (aref row 1) (lsn 2) (lsn 3) (aref row 5) (aref row 4)
            (aref row 6) "logical" (aref row 7) nil
            (if (string= (aref row 5) "lost") "wal_removed" +null+) nil nil)))

(defun sql-public-replication-slot-row (slot policy keep-mb)
  "Build a public view row while the caller holds write and WAL locks.
Lost slots expose NULL restart while retaining their saved floor internally.
The retained-byte extension measures from the durable or flushed endpoint."
  (let* ((physical (wal-physical-slot-p slot))
         (restart (wal-replication-slot-restart-lsn slot))
         (lost (eq :lost (wal-replication-slot-wal-status slot)))
         (horizons (when (and physical (not lost)) (physical-slot-horizons slot)))
         (xmin (first horizons))
         (catalog-xmin (unless lost
                         (if physical (second horizons) (wal-replication-slot-catalog-xmin slot))))
         (database-oid (wal-replication-slot-database-oid slot))
         (database (when database-oid
                     (loop for database being the hash-values of (catalog-databases *catalog*)
                           when (eql database-oid (database-oid database))
                             return (database-name database))))
         (backend (wal-replication-slot-active-owner-backend slot))
         (inactive (wal-replication-slot-inactive-since slot))
         (durable (if (recovery-in-progress-p) (physical-slot-recovery-durable-lsn) *wal-durable-lsn*)))
    (flet ((nullable (value) (if (null value) +null+ value)))
      (vector (wal-replication-slot-name slot) (nullable (wal-replication-slot-plugin slot))
              (if physical "physical" "logical") (nullable database-oid) (nullable database)
              (wal-replication-slot-temporary-p slot)
              (not (null (wal-replication-slot-active-owner slot)))
              (if backend (backend-pid backend) +null+)
              (if xmin (xid32-of xmin) +null+)
              (if catalog-xmin (xid32-of catalog-xmin) +null+)
              (if lost +null+ (nullable restart))
              (nullable (wal-replication-slot-confirmed-flush-lsn slot))
              (wal-slot-catalog-status slot policy keep-mb)
              (wal-slot-safe-wal-bytes slot policy keep-mb)
              nil +null+ (if (zerop inactive) +null+ inactive)
              (if physical +null+ nil) (if lost "wal_removed" +null+)
              nil nil +null+ (if (or lost (null restart)) 0 (max 0 (- durable restart)))))))

(declaim (ftype function startup-retention-inputs))

(defun sql-replication-slot-rows ()
  "Snapshot both slot kinds under write-before-WAL locking.
Capture policy and keep size once for every row in the snapshot."
  (with-write-lock
    (sb-thread:with-mutex (*wal-lock*)
      (multiple-value-bind (policy keep-mb) (startup-retention-inputs)
        (loop for slot being the hash-values of *wal-replication-slots*
              collect (sql-public-replication-slot-row slot policy keep-mb))))))

(defun make-replication-slot-result-iterator ()
  "Project the public snapshot to the 21 columns of pg_get_replication_slots."
  (let ((rows (sql-replication-slot-rows))
        (positions (mapcar (lambda (field)
                             (position (first field) +sql-replication-slot-fields+
                                       :key #'first :test #'string=))
                           +replication-slot-result-fields+)))
    (lambda ()
      (if rows
          (let ((row (pop rows)))
            (values (make-sql-record
                     :fields +replication-slot-result-fields+
                     :values (map 'vector (lambda (position) (aref row position)) positions))
                    t))
          (values nil nil)))))

(defun sql-replica-identity-index (oid)
  (with-write-lock
    (let ((relation (sql-public-relation-by-oid oid (current-database))))
      (etypecase relation
        (pg-class
         (let ((index (find-if (lambda (index)
                                 (and (pg-index-primary-p index) (pg-index-valid-p index)))
                               (table-indexes relation))))
           (if index (pg-index-oid index) +null+)))
        (pg-sequence +null+)
        (pg-index
         (ereport "42809" "cannot open relation \"~a\"" (pg-index-name relation)
                  :detail "This operation is not supported for indexes."))
        (null
         (if (sql-system-relation-definition oid)
             +null+
             (ereport "XX000" "could not open relation with OID ~a" oid)))))))

(defun sql-publication-sequence-rows ()
  "Expose selected sequence objects; owned-column bootstrap is a separate extension."
  (with-write-lock
    (let* ((database (current-database))
           (publications (catalog-transaction-publications
                          (and *backend* (backend-catalog-transaction *backend*)) database))
           (visible (catalog-visible-sequences database)))
      (loop for publication in
                            (sort (loop for pub being the hash-values of publications collect pub)
                                  #'string< :key #'pg-publication-name)
            append
            (let ((sequences
                    (if (eq (pg-publication-sequences publication) :all)
                        (loop for sequence being the hash-values of visible collect sequence)
                        (remove nil (mapcar (lambda (name) (gethash name visible))
                                            (pg-publication-sequences publication))))))
              (loop for sequence in (sort sequences #'string< :key #'pg-sequence-name)
                    collect (vector (pg-publication-name publication) "public"
                                    (pg-sequence-name sequence))))))))

(defun sql-relation-is-publishable (oid)
  "Return whether an existing relation is eligible for logical publication."
  (let ((row (find oid (sql-class-rows) :key (lambda (row) (aref row 0)))))
    (if row
        (and (eql (aref row 2) 2200)
             (not (null (member (code-char (aref row 3)) '(#\r #\S)))))
        +null+)))

(defun sql-publication-relation-rows ()
  "Expose explicit table membership. All-table publications have no member rows."
  (with-write-lock
    (let* ((database (current-database))
           (publications (catalog-transaction-publications
                          (and *backend* (backend-catalog-transaction *backend*)) database)))
      (loop for publication being the hash-values of publications
            unless (pg-publication-all-tables-p publication)
              append (loop for entry in (pg-publication-tables publication)
                           for table = (lookup-table-by-name (getf entry :name))
                           for oid = (getf entry :table-oid)
                           when (and table (not (pg-class-view-definition table))
                                     (or (null oid) (= oid (pg-class-oid table))))
                             collect (vector (pg-publication-oid publication)
                                             (pg-class-oid table) nil
                                             (sql-publication-filter-display entry table)
                                             +null+))))))

(defun sql-publication-rows ()
  "Snapshot the publication catalog in C column order."
  (with-write-lock
    (let* ((database (current-database))
           (publications (loop for pub being the hash-values of
                                                             (catalog-transaction-publications
                                                              (and *backend* (backend-catalog-transaction *backend*)) database)
                               collect pub)))
      (loop for publication in (sort publications #'string< :key #'pg-publication-name)
            for actions = (pg-publication-publish-actions publication)
            collect (vector
                     (or (pg-publication-oid publication) +null+)
                     (pg-publication-name publication)
                     +bootstrap-role-oid+
                     (not (null (pg-publication-all-tables-p publication)))
                     (eq (pg-publication-sequences publication) :all)
                     (not (null (member :insert actions)))
                     (not (null (member :update actions)))
                     (not (null (member :delete actions)))
                     (not (null (member :truncate actions)))
                     ;; Unsupported partition/generated-column options cannot be set.
                     nil (char-code #\n))))))
