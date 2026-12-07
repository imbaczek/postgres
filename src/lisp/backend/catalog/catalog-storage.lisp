;;;; catalog-storage.lisp -- Catalog persistence, recovery, and mutation rollback.

(in-package #:pg)

(defun catalog-path ()
  (pgdata-path "global/pg_catalog.dat"))

(defun catalog-image-bytes (&optional database-view)
  "Serialize the committed cluster, optionally substituting one detached database."
  (string->bytes
   (with-output-to-string (out)
     (with-standard-io-syntax
       (let ((*print-readably* t)
             (*print-pretty* t))
         (prin1 (catalog-to-sexp *catalog* database-view) out)
         (terpri out))))))

(defvar *catalog-rename-function* nil)

(defun write-catalog-image (bytes)
  (when *catalog-logical-event-publication-p*
    (logical-test-failpoint :after-catalog-wal-flush-before-file-publication))
  (with-atomic-output (stream
                       (catalog-path)
                       (pgdata-path "global/pg_catalog.tmp")
                       (pgdata-path "global/")
                       :element-type '(unsigned-byte 8)
                       :mode #o600
                       :rename-function (or *catalog-rename-function*
                                            #'sb-posix:rename))
    ;; Atomic rename keeps the old catalog present until the new image is
    ;; durable, so a crash cannot leave the catalog name missing.
    (write-sequence bytes stream)))

(defun catalog-physical-relfilenodes ()
  "Return catalog-referenced physical nodes, including owned TOAST heap and index.
The legacy WAL inventory supplies table and ordinary index nodes; this adds the
TOAST nodes owned by each table.  The result may contain duplicates."
  (let ((nodes (wal-relation-filennodes)))
    (maphash
     (lambda (name database)
       (declare (ignore name))
       (maphash
        (lambda (name table)
          (declare (ignore name))
          (let ((toast (pg-class-toast table)))
            (when toast
              (push (pg-toast-relfilenode toast) nodes)
              (push (pg-toast-index-relfilenode toast) nodes))))
        (database-tables database)))
     (catalog-databases *catalog*))
    nodes))

(defun catalog-remove-orphan-relations ()
  "Remove unreferenced numeric main and visibility relation files at startup.
Use the complete catalog inventory, including table-owned TOAST nodes.  Forget
each unknown node through storage manager deletion, and sync base/ if any were
removed.  Other names and fork types are not selected by this scan."
  (let ((known (catalog-physical-relfilenodes))
        (base (merge-pathnames "base/" *pgdata*))
        (removed nil))
    (dolist (path (directory (merge-pathnames "*" base)))
      (let ((relfilenode (ignore-errors
                          (and (member (pathname-type path) '(nil "vm") :test #'equal)
                               (parse-integer (pathname-name path))))))
        (when (and relfilenode (not (member relfilenode known :test #'eql)))
          (smgr-forget relfilenode :delete t)
          (setf removed t))))
    (when removed (fsync-directory base)))
  (values))

(defvar *catalog-earliest-table-freeze-deadline* nil
  "Minimum heap or TOAST horizon plus the table's explicit freeze maximum.")

(defun catalog-relation-freeze-horizon (table &optional missing-horizon)
  "Return the older recorded horizon of a heap and its owned TOAST heap."
  (let* ((toast (pg-class-toast table))
         (heap-xid (and (pg-class-relfilenode table)
                        (or (pg-class-relfrozenxid table) missing-horizon)))
         (toast-xid (and toast (or (pg-toast-relfrozenxid toast) missing-horizon))))
    (if (and heap-xid toast-xid) (min heap-xid toast-xid) (or heap-xid toast-xid))))

(defun catalog-relation-freeze-age (table &optional toast-p server-age)
  "Return the explicit age for a heap or its TOAST relation, capped by SERVER-AGE."
  (let ((age (catalog-effective-autovacuum-option
              (pg-class-autovacuum-options table) :autovacuum_freeze_max_age toast-p nil)))
    (if (and age server-age) (min age server-age) (or age server-age))))

(defun catalog-relation-freeze-deadline (table &optional server-age)
  "Return the earliest deadline, then the separate heap and TOAST deadlines."
  (when (pg-class-relfilenode table)
    (flet ((deadline (xid limit)
             (when limit (+ (or xid +first-normal-xid+) limit))))
      (let* ((toast (pg-class-toast table))
             (heap (deadline (pg-class-relfrozenxid table)
                             (catalog-relation-freeze-age table nil server-age)))
             (owned (and toast (deadline (pg-toast-relfrozenxid toast)
                                         (catalog-relation-freeze-age table t server-age)))))
        (values (if (and heap owned) (min heap owned) (or heap owned))
                heap owned)))))

(defun catalog-compute-oldest-relfrozenxid (&optional database-view)
  "Return the oldest recorded heap horizon across all databases, or NIL.
Include each owned TOAST heap because its tuples can retain transaction IDs
independently of the parent heap.  Like PostgreSQL's vac_update_datfrozenxid,
the minimum covers both ordinary and TOAST relations; this catalog computes a
cluster-wide minimum directly. Treat missing metadata on physical relations
as the first normal XID so the scheduler admits the same candidates as its
full catalog scan."
  (let ((oldest nil) (earliest-deadline nil))
    (when *catalog*
      (maphash
       (lambda (database-name database)
         (declare (ignore database-name))
         (maphash
          (lambda (table-name table)
            (declare (ignore table-name))
            (let ((relfrozenxid (catalog-relation-freeze-horizon table +first-normal-xid+))
                  (deadline (catalog-relation-freeze-deadline table)))
              (when (and relfrozenxid
                         (or (null oldest) (< relfrozenxid oldest)))
                (setf oldest relfrozenxid))
              (when (and deadline
                         (or (null earliest-deadline) (< deadline earliest-deadline)))
                (setf earliest-deadline deadline))))
          (database-tables (if (and database-view
                                    (eql (database-oid database) (database-oid database-view)))
                               database-view database))))
       (catalog-databases *catalog*)))
    (values oldest earliest-deadline)))

(defun catalog-refresh-oldest-relfrozenxid ()
  (multiple-value-setq (*catalog-oldest-relfrozenxid* *catalog-earliest-table-freeze-deadline*)
    (catalog-compute-oldest-relfrozenxid)))

(defun catalog-oldest-relfrozenxid ()
  (or *catalog-oldest-relfrozenxid*
      (catalog-compute-oldest-relfrozenxid)))

(defun save-catalog (&key deferred-relations logical-event on-record-appended final-ddl-p
                       (applied-logical-event-id *logical-event-apply-id*))
  "Persist the catalog and any deferred relation drops.
FINAL-DDL-P marks an explicit final DDL save using a prepared backend context.
Its durable callback records publication even when no WAL end exists. Reservation,
cleanup, ordinary sequence and maintenance saves do not use this marker."
  (prevent-recovery-write "catalog persistence")
  (when final-ddl-p
    (unless (and *backend* (eq (backend-state *backend*) :in-progress)
                 (backend-wal-obligation *backend*)
                 (transaction-wal-obligation-ddl-prepared-p (backend-wal-obligation *backend*)))
      (error "Final DDL publication requires a prepared backend context"))
    (validate-catalog-foreign-key-dependencies (current-database)))
  ;; Do fallible derived-state work before publication. Once WAL commits, the
  ;; generation update and cache assignment below must not signal: callers use
  ;; the generation to distinguish rollback-safe failures from durable ones.
  ;; Only an active backend transaction captures this catalog terminal.
  ;; Startup saves and maintenance outside a transaction are excluded.
  (multiple-value-bind (obligation source)
      (when (and (or *wal-ready* final-ddl-p) *backend* (eq (backend-state *backend*) :in-progress))
        (prepare-backend-wal-obligation *backend*))
    (let* ((event-key (car applied-logical-event-id))
           (event-lsn (cdr applied-logical-event-id))
           (database (and event-key *backend* (current-database)))
           (previous-event-lsn (and database
                                    (gethash event-key
                                             (database-applied-logical-event-ids
                                              database))))
           (previous-event-present-p
             (and database
                  (nth-value 1
                             (gethash event-key
                                      (database-applied-logical-event-ids database)))))
           (wal-generation (wal-catalog-flush-generation))
           (freeze-horizons (multiple-value-list (catalog-compute-oldest-relfrozenxid))))
      (when database
        (setf (gethash event-key (database-applied-logical-event-ids database))
              event-lsn))
      (handler-case
          (progn
            (when (and logical-event *logical-event-schema-contract*)
              (logical-validate-schema-contract-under-write-lock
               (getf *logical-event-schema-contract* :schema-after) :after))
            (when logical-event
              (logical-test-failpoint :before-catalog-event-wal-terminal))
            (let ((*catalog-logical-event-publication-p*
                    (not (null logical-event))))
              (wal-commit-catalog
               (catalog-image-bytes) #'write-catalog-image
               :relation-deletes deferred-relations
               :logical-event logical-event
               :on-record-appended on-record-appended
               :on-durable (when obligation
                             (lambda (end)
                               (if final-ddl-p
                                   (record-final-ddl-wal-boundary obligation source end)
                                   (record-transaction-wal-boundary obligation source end t))))))
            (incf *catalog-durable-generation*)
            (setf *catalog-oldest-relfrozenxid* (first freeze-horizons)
                  *catalog-earliest-table-freeze-deadline* (second freeze-horizons)))
        (error (condition)
          (if (> (wal-catalog-flush-generation) wal-generation)
              (setf *catalog-save-error-after-durable-p* t
                    *catalog-oldest-relfrozenxid* (first freeze-horizons)
                    *catalog-earliest-table-freeze-deadline* (second freeze-horizons))
              (when database
                (if previous-event-present-p
                    (setf (gethash event-key
                                   (database-applied-logical-event-ids database))
                          previous-event-lsn)
                    (remhash event-key
                             (database-applied-logical-event-ids database)))))
          (error condition)))
      (when logical-event
        ;; The catalog terminal is now durable. Crashing here leaves a replayable
        ;; standalone event, matching the subscriber's target-commit/feedback gap.
        (logical-test-failpoint :after-catalog-event-wal-terminal))
      (values))))

(defun load-catalog ()
  (with-physical-image-input (s (catalog-path) :direction :input)
    (with-standard-io-syntax
      (let ((*read-eval* nil))
        (catalog-from-sexp (read s))))))

(defun allocate-oid ()
  (prog1 (catalog-next-oid *catalog*)
    (incf (catalog-next-oid *catalog*))))

(defun catalog-init (&key initialize)
  (setf *catalog* (if initialize (make-catalog) (load-catalog)))
  (check-primary-catalog-identity *catalog* *wal-control-metadata*)
  (unless (gethash "postgres" (catalog-databases *catalog*))
    (let ((db (make-database :name "postgres" :oid (allocate-oid))))
      (setf (gethash "postgres" (catalog-databases *catalog*)) db)
      (save-catalog)))
  (catalog-refresh-oldest-relfrozenxid)
  (values))

(defun freeze-all-heap-xids (old-epoch
                             &key (fsync-function #'smgr-fsync)
                               after-page-function)
  "Incrementally freeze catalog relations before reusing 32-bit XIDs.

The all-frozen visibility-map bit lets prior VACUUM work skip pages that no
longer contain transaction-status references."
  (let ((boundary (+ (* (1+ old-epoch) +xid-cycle+)
                     +first-normal-xid+)))
    (vacuum-all-relations-for-xid-wraparound
     boundary :fsync-function fsync-function
     :after-page-function after-page-function)))

(defun get-database (name)
  (or (gethash name (catalog-databases *catalog*))
      (let ((db (make-database :name name :oid (allocate-oid))))
        (setf (gethash name (catalog-databases *catalog*)) db)
        db)))

(defun current-database ()
  (get-database (backend-database *backend*)))

(defun strip-schema (name)
  (if (and (> (length name) 7)
           (string= name "public." :end1 7))
      (subseq name 7)
      name))

(defun lookup-table-by-name (name &optional database)
  (let ((transaction (backend-catalog-transaction *backend*)))
    (if transaction (catalog-transaction-lookup transaction :table name)
        (gethash name (database-tables (or database (current-database)))))))

(defun lookup-table (name)
  (lookup-table-by-name (strip-schema name)))

(defun ensure-current-table (class)
  "Raise 42P01 when CLASS was dropped or replaced after it was resolved."
  (unless (eq class (lookup-table (pg-class-name class)))
    (ereport "42P01" "relation \"~a\" does not exist" (pg-class-name class)))
  class)

(defun lookup-index (name)
  (let ((name (strip-schema name))
        (transaction (backend-catalog-transaction *backend*)))
    (if transaction (catalog-transaction-lookup transaction :index name)
        (gethash name (database-indexes (current-database))))))

(defun lookup-sequence (name)
  (let ((name (strip-schema name))
        (transaction (and *backend* (backend-catalog-transaction *backend*))))
    (if transaction
        (catalog-transaction-lookup transaction :sequence name)
        (gethash name (database-sequences (current-database))))))

(defun lookup-publication (name)
  (gethash name (database-publications (current-database))))

(defun sequence-value-range-p (value)
  (and (integerp value) (<= +int8-min+ value +int8-max+)))

(defun sequence-default-limits (increment)
  "Return direction-sensitive int8 bounds as sequence.c:init_params() does."
  (if (minusp increment)
      (values +int8-min+ -1)
      (values 1 +int8-max+)))

(defstruct catalog-mutation-snapshot
  database next-oid table-entries index-entries sequence-entries
  publication-entries applied-event-entries table-states index-states
  sequence-states publication-states pending-relation-deletes)

(defun catalog-mutation-hash-entries (table)
  (loop for key being the hash-keys of table using (hash-value value)
        collect (cons key value)))

(defun catalog-capture-mutation-snapshot (database)
  (let ((tables (catalog-mutation-hash-entries (database-tables database)))
        (indexes (catalog-mutation-hash-entries (database-indexes database)))
        (sequences (catalog-mutation-hash-entries
                    (database-sequences database)))
        (publications (catalog-mutation-hash-entries
                       (database-publications database))))
    (make-catalog-mutation-snapshot
     :database database
     :next-oid (catalog-next-oid *catalog*)
     :table-entries tables
     :index-entries indexes
     :sequence-entries sequences
     :publication-entries publications
     :applied-event-entries
     (catalog-mutation-hash-entries
      (database-applied-logical-event-ids database))
     :table-states
     (mapcar (lambda (entry)
               (cons (cdr entry) (catalog-mutation-copy-class (cdr entry))))
             tables)
     :index-states
     (mapcar (lambda (entry)
               (cons (cdr entry) (catalog-mutation-copy-index (cdr entry))))
             indexes)
     :sequence-states
     (mapcar (lambda (entry)
               (cons (cdr entry) (catalog-mutation-copy-sequence (cdr entry))))
             sequences)
     :publication-states
     (mapcar (lambda (entry)
               (cons (cdr entry)
                     (catalog-mutation-copy-publication (cdr entry))))
             publications)
     :pending-relation-deletes
     (sb-thread:with-mutex (*wal-lock*)
       (copy-list *wal-pending-deletes*)))))

(defun catalog-mutation-restore-hash (table entries)
  (clrhash table)
  (dolist (entry entries)
    (setf (gethash (car entry) table) (cdr entry))))

(defun catalog-restore-mutation-snapshot (snapshot)
  (let ((database (catalog-mutation-snapshot-database snapshot)))
    (catalog-mutation-restore-hash
     (database-tables database)
     (catalog-mutation-snapshot-table-entries snapshot))
    (catalog-mutation-restore-hash
     (database-indexes database)
     (catalog-mutation-snapshot-index-entries snapshot))
    (catalog-mutation-restore-hash
     (database-sequences database)
     (catalog-mutation-snapshot-sequence-entries snapshot))
    (catalog-mutation-restore-hash
     (database-publications database)
     (catalog-mutation-snapshot-publication-entries snapshot))
    (catalog-mutation-restore-hash
     (database-applied-logical-event-ids database)
     (catalog-mutation-snapshot-applied-event-entries snapshot))
    (dolist (state (catalog-mutation-snapshot-table-states snapshot))
      (catalog-mutation-restore-class (car state) (cdr state)))
    (dolist (state (catalog-mutation-snapshot-index-states snapshot))
      (catalog-mutation-restore-index (car state) (cdr state)))
    (dolist (state (catalog-mutation-snapshot-sequence-states snapshot))
      (catalog-mutation-restore-sequence (car state) (cdr state)))
    (dolist (state (catalog-mutation-snapshot-publication-states snapshot))
      (catalog-mutation-restore-publication (car state) (cdr state)))
    (setf (catalog-next-oid *catalog*)
          (catalog-mutation-snapshot-next-oid snapshot))
    (sb-thread:with-mutex (*wal-lock*)
      (setf *wal-pending-deletes*
            (copy-list
             (catalog-mutation-snapshot-pending-relation-deletes snapshot)))))
  (values))

(defun call-with-catalog-durability-rollback-under-lock (rollback function)
  (let ((*catalog-save-error-after-durable-p* nil)
        (durable-generation *catalog-durable-generation*))
    (handler-case
        (funcall function)
      (error (condition)
        (unless (or *catalog-save-error-after-durable-p*
                    (> *catalog-durable-generation* durable-generation))
          (funcall rollback))
        (error condition)))))

(defun call-with-catalog-mutation-rollback-under-lock (database function)
  ;; tablecmds.c rolls catalog changes back with the surrounding transaction.
  ;; This project has no catalog transaction manager, so snapshot the supported
  ;; catalog maps and pending relfile deletes through the same WAL boundary.
  (let ((snapshot (catalog-capture-mutation-snapshot database)))
    (call-with-catalog-durability-rollback-under-lock
     (lambda () (catalog-restore-mutation-snapshot snapshot))
     function)))

(defun assign-foreign-key-trigger-oids (constraint)
  "Allocate identities for a new constraint's four referential hooks under the catalog lock."
  (setf (pg-foreign-key-trigger-oids constraint)
        (loop repeat 4 collect (allocate-oid)))
  constraint)

(defun migrate-legacy-catalog-oids ()
  "Allocate missing catalog object identities on a writable primary."
  (with-write-catalog-locks
    (let ((legacy nil) (legacy-row-types nil))
      (maphash (lambda (name database)
                 (declare (ignore name))
                 (maphash (lambda (name table)
                            (declare (ignore name))
                            (unless (and (pg-class-row-type-oid table)
                                         (pg-class-row-array-type-oid table)
                                         (pg-class-row-array-name table))
                              (push (list database table (pg-class-row-type-oid table)
                                          (pg-class-row-array-type-oid table) (pg-class-row-array-name table))
                                    legacy-row-types))
                            (let ((checks (pg-class-checks table))
                                  (columns (pg-class-columns table))
                                  (foreign-keys (pg-class-foreign-keys table)))
                              (when (or (some (complement #'pg-foreign-key-trigger-oids) foreign-keys)
                                        (some (lambda (check) (null (getf check :oid))) checks)
                                        (some (lambda (column)
                                                (and (pg-column-notnull column)
                                                     (not (pg-column-dropped-p column))
                                                     (null (pg-column-not-null-constraint column))))
                                              columns))
                                (push (list database table checks columns foreign-keys) legacy))))
                          (database-tables database)))
               (catalog-databases *catalog*))
      (when (or legacy legacy-row-types)
        (let ((next-oid (catalog-next-oid *catalog*)))
          (call-with-catalog-durability-rollback-under-lock
           (lambda ()
             (setf (catalog-next-oid *catalog*) next-oid)
             (dolist (entry legacy)
               (destructuring-bind (database table checks columns foreign-keys) entry
                 (declare (ignore database))
                 (setf (pg-class-checks table) checks
                       (pg-class-columns table) columns
                       (pg-class-foreign-keys table) foreign-keys)))
             (dolist (entry legacy-row-types)
               (destructuring-bind (database table row-type array-type array-name) entry
                 (declare (ignore database))
                 (setf (pg-class-row-type-oid table) row-type
                       (pg-class-row-array-type-oid table) array-type
                       (pg-class-row-array-name table) array-name))))
           (lambda ()
             (dolist (entry legacy)
               (destructuring-bind (database table checks columns foreign-keys) entry
                 (setf (pg-class-checks table)
                       (mapcar (lambda (check)
                                 (if (getf check :oid) check (list* :oid (allocate-oid) check)))
                               checks)
                       (pg-class-columns table) (copy-seq columns)
                       (pg-class-foreign-keys table)
                       (mapcar (lambda (constraint)
                                 (if (pg-foreign-key-trigger-oids constraint)
                                     constraint
                                     (assign-foreign-key-trigger-oids (copy-pg-foreign-key constraint))))
                               foreign-keys))
                 (loop for column across columns for index from 0
                       when (and (pg-column-notnull column) (not (pg-column-dropped-p column))
                                 (null (pg-column-not-null-constraint column)))
                         do (let ((copy (copy-pg-column column)))
                              (setf (aref (pg-class-columns table) index) copy)
                              (catalog-set-column-not-null table copy t nil nil database)))))
             (dolist (entry legacy-row-types)
               (destructuring-bind (database table row-type array-type array-name) entry
                 (unless array-type (setf (pg-class-row-array-type-oid table) (allocate-oid)))
                 (unless row-type (setf (pg-class-row-type-oid table) (allocate-oid)))
                 (unless array-name
                   (setf (pg-class-row-array-name table)
                         (catalog-row-array-name database (pg-class-name table))))))
             (save-catalog)))))))
  (values))

(defmacro with-catalog-mutation-rollback ((database) &body body)
  `(call-with-catalog-mutation-rollback-under-lock
    ,database
    (lambda () ,@body)))

                                        ; errors after the WAL terminal leave its state published.

(defun call-with-catalog-durability-rollback (rollback function)
  "Run a catalog mutation and undo pre-durable failures under the catalog locks.

Holding both locks through the failure decision prevents another catalog writer
from advancing the shared WAL generation between a failed save and rollback."
  (with-write-catalog-locks
    (call-with-catalog-durability-rollback-under-lock rollback function)))
