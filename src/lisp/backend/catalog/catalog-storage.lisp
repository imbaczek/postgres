;;;; catalog-storage.lisp -- Catalog persistence, recovery, and mutation rollback.

(in-package #:pg)

(defun catalog-path ()
  (pgdata-path "global/pg_catalog.dat"))

(defparameter *catalog-relation-images*
  (make-hash-table :test #'eq :weakness :key :synchronized t)
  "Last printed form per live relation. Reload discards the cache.
The key is only a hint. In-place changes and prepared views can share identity.")

(defun catalog-image-snapshot (form)
  "Detach the printable subset used for image reuse. COPY-TREE aliases strings.
Leave unusual arrays and package-dependent objects to the standard printer."
  (labels ((snapshot (value)
             (typecase value
               (cons
                (loop with result
                      while (consp value) do (push (snapshot (pop value)) result)
                      finally (return (nreconc result (snapshot value)))))
               (simple-string (copy-seq value))
               ((or number character keyword boolean) value)
               (t (return-from catalog-image-snapshot nil)))))
    (snapshot form)))

(defconstant +catalog-relation-image-limit+ (* 64 1024)
  "Skip large expressions and statistics so their full trees do not stay live for the catalog lifetime.")

(defun catalog-relation-image (object encoder matcher)
  "Reuse private UTF-8 bytes only after matching the complete encoded relation.
A failed publication may warm this cache but cannot authorize a later hit."
  (let ((prior (gethash object *catalog-relation-images*)))
    (if (and prior (funcall matcher object (car prior)))
        (cdr prior)
        (let* ((form (funcall encoder object))
               (bytes (string->bytes (prin1-to-string form)))
               (snapshot (and (<= (length bytes) +catalog-relation-image-limit+)
                              (catalog-image-snapshot form))))
          (cond (snapshot
                 (setf (gethash object *catalog-relation-images*) (cons snapshot bytes)))
                (prior (remhash object *catalog-relation-images*)))
          bytes))))

(defconstant +catalog-publication-buffer-limit+ (* 1024 1024)
  "Retain at most one MiB of catalog scratch between writes.")

(defvar *catalog-publication-buffer* nil)
(defvar *catalog-publication-buffer-in-use* nil)

(defun catalog-publication-backing (size)
  "Return writer-owned storage for one synchronous publication, or NIL for an oversized image."
  (when (<= size +catalog-publication-buffer-limit+)
    (when (< (length *catalog-publication-buffer*) size)
      (setf *catalog-publication-buffer*
            (make-array (ash 1 (integer-length (1- size))) :element-type '(unsigned-byte 8))))
    *catalog-publication-buffer*))

(defmacro with-catalog-publication-buffer ((allocate) &body body)
  "Lend the first allocation to one local publication under writer exclusion.
Keep the loan until both WAL insertion and file apply finish. The durable
callback runs too early to release it. Nested calls and startup use private
storage. The fresh view hides unused capacity from WAL lengths and checksums."
  (let ((available (gensym "AVAILABLE")))
    `(let ((,available (and (sb-thread:holding-mutex-p *write-lock*)
                            (not *catalog-publication-buffer-in-use*)))
           (*catalog-publication-buffer-in-use* t))
       (flet ((,allocate (size)
                (values (make-array size :element-type '(unsigned-byte 8)
                                         :displaced-to (when (shiftf ,available nil)
                                                         (catalog-publication-backing size)))
                        0)))
         (declare (dynamic-extent #',allocate))
         ,@body))))

(defun catalog-join-image-chunks (chunks size allocate)
  "Copy text fragments and space-separated relation lists into one octet vector."
  (multiple-value-bind (image offset)
      (funcall (or allocate #'make-catalog-octets) size)
    (declare (type (vector (unsigned-byte 8)) image) (type fixnum offset))
    (assert (= (+ offset size) (length image)))
    (sb-kernel:with-array-data ((storage image) (start offset) (end (length image)))
      (let ((cursor start))
        (flet ((put (bytes)
                 (declare (type (simple-array (unsigned-byte 8) (*)) bytes))
                 (replace storage bytes :start1 cursor :end1 end)
                 (incf cursor (length bytes))))
          (dolist (chunk chunks)
            (if (consp chunk)
                (loop for (bytes . more) on chunk
                      do (put bytes)
                         (when more
                           (assert (< cursor end))
                           (setf (aref storage cursor) 32)
                           (incf cursor)))
                (put chunk)))
          ;; REPLACE can silently truncate the last fragment on a size mismatch.
          (assert (= cursor end)))))
    image))

(defun catalog-image-bytes (&optional database-view allocate)
  "Emit the full readable catalog, optionally substituting one detached database.
Given the image size, ALLOCATE must return an octet vector and a starting
offset that leaves exactly that many bytes through the end of the vector.
Use the normal codec for field order and the standard printer for every datum.
Splice relation bytes directly to avoid copying the entire image through a
character stream and UTF-8 encoder on each DDL and statistics publication."
  (with-standard-io-syntax
    (let ((out (make-string-output-stream))
          (chunks nil)
          (size 0))
      (labels ((emit (bytes)
                 (push bytes chunks)
                 (incf size (length bytes)))
               (flush-text ()
                 (emit (string->bytes (get-output-stream-string out))))
               (relations (images)
                 (write-char #\( out)
                 (flush-text)
                 (push images chunks)
                 (incf size (loop for (image . more) on images
                                  sum (+ (length image) (if more 1 0))))
                 (write-char #\) out))
               (fields (plist)
                 (write-char #\( out)
                 (loop for (key value . more) on plist by #'cddr
                       do (prin1 key out)
                          (write-char #\Space out)
                          (cond ((null value) (prin1 nil out))
                                ((eq key :databases)
                                 (write-char #\( out)
                                 (loop for (db . rest) on value
                                       do (fields db) (when rest (write-char #\Space out)))
                                 (write-char #\) out))
                                ((member key '(:tables :indexes)) (relations value))
                                (t (prin1 value out)))
                          (when more (write-char #\Space out)))
                 (write-char #\) out)))
        (fields (catalog-to-sexp
                 *catalog* database-view
                 (lambda (table) (catalog-relation-image table #'class-to-sexp #'class-matches-sexp-p))
                 (lambda (index) (catalog-relation-image index #'index-to-sexp #'index-matches-sexp-p))))
        (terpri out)
        (flush-text)
        (catalog-join-image-chunks (nreverse chunks) size allocate)))))

(defvar *catalog-rename-function* nil)

(defun write-catalog-image (bytes)
  (when *catalog-logical-event-publication-p*
    (logical-test-failpoint :after-catalog-wal-flush-before-file-publication))
  (atomic-replace-file (catalog-path) (pgdata-path "global/pg_catalog.tmp")
                       (pgdata-path "global/") bytes :mode #o600
                       :rename-function (or *catalog-rename-function* #'sb-posix:rename)))

(declaim (inline map-catalog-relfilenodes))

(defun map-catalog-relfilenodes (function catalog)
  "Visit heap, index and table-owned TOAST files of a stable catalog snapshot.
Logical parents and views have no storage. Visits may include duplicates."
  (loop for database being the hash-values of (catalog-databases catalog)
        do (loop for table being the hash-values of (database-tables database)
                 for node = (pg-class-relfilenode table)
                 for toast = (pg-class-toast table)
                 when node do (funcall function node)
                   when toast do (funcall function (pg-toast-relfilenode toast))
                                 (funcall function (pg-toast-index-relfilenode toast)))
           (loop for index being the hash-values of (database-indexes database)
                 for node = (pg-index-relfilenode index)
                 when node do (funcall function node)))
  (values))

(defun catalog-relfilenode-capacity (catalog)
  "A table can own a main file and a TOAST heap and index."
  (loop for db being the hash-values of (catalog-databases catalog)
        sum (+ (* 3 (hash-table-count (database-tables db)))
               (hash-table-count (database-indexes db)))))

(defun catalog-physical-relfilenode-set (catalog &optional target)
  "Index the physical nodes of CATALOG, extending TARGET during recovery."
  (let ((result (or target (make-hash-table :test #'eql :size (catalog-relfilenode-capacity catalog)))))
    (map-catalog-relfilenodes (lambda (node) (setf (gethash node result) t)) catalog)
    result))

(defun catalog-relfilenode-search-vector (catalog)
  "Pack positive file numbers for short-lived membership checks during redo.
Zero padding allows a single allocation even with logical parents. Building
a hash table for every row batch costs more than probing a packed vector."
  (let ((nodes (make-array (catalog-relfilenode-capacity catalog)
                           :element-type '(unsigned-byte 32) :initial-element 0))
        (index 0))
    (map-catalog-relfilenodes (lambda (node)
                                (setf (aref nodes index) node)
                                (incf index))
                              catalog)
    nodes))

(defun catalog-remove-orphan-relations ()
  "Remove unreferenced numeric main and visibility relation files at startup.
Use the complete catalog inventory, including table-owned TOAST nodes.  Forget
each unknown node through storage manager deletion, and sync base/ if any were
removed.  Other names and fork types are not selected by this scan."
  (let ((known (catalog-physical-relfilenode-set *catalog*))
        (base (merge-pathnames "base/" *pgdata*))
        (removed nil))
    (dolist (path (directory (merge-pathnames "*" base)))
      (let ((relfilenode (ignore-errors
                          (and (member (pathname-type path) '(nil "vm") :test #'equal)
                               (parse-integer (pathname-name path))))))
        (when (and relfilenode (not (gethash relfilenode known)))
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

(defun catalog-note-durable-save (freeze-horizons)
  "Invalidate cached plans and name lookups even if local apply failed after flush.
CATALOG-REFRESH-OLDEST-RELFROZENXID would recompute horizons after durability."
  (incf *catalog-durable-generation*)
  (setf *catalog-oldest-relfrozenxid* (first freeze-horizons)
        *catalog-earliest-table-freeze-deadline* (second freeze-horizons)))

(defun publish-catalog-image (bytes deletes event appended final-ddl-p obligation source)
  "Give separately durable SQL publications their own XID. A failure
after this save can still abort the caller's row transaction. Internal
sequence, reservation and maintenance images have no SQL outcome."
  (sb-sys:without-interrupts
    (let ((xid (when (and *wal-ready* final-ddl-p) (assign-xid)))
          (completed nil))
      (unwind-protect
           (sb-sys:with-local-interrupts
             (wal-commit-catalog
              bytes #'write-catalog-image :relation-deletes deletes
              :logical-event event :on-record-appended appended :xid (or xid 0)
              :on-durable
              (when obligation
                (lambda (end)
                  (when xid (clog-set xid +clog-committed+ :fsync t))
                  (if final-ddl-p
                      (record-final-ddl-wal-boundary obligation source end)
                      (record-transaction-wal-boundary obligation source end t)))))
             (setf completed t))
        (when xid
          (unwind-protect
               (unless completed (wal-publish-abort xid))
            (release-xid xid)))))))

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
              (with-catalog-publication-buffer (allocate)
                (publish-catalog-image (catalog-image-bytes nil #'allocate) deferred-relations
                                       logical-event on-record-appended final-ddl-p obligation source)))
            (catalog-note-durable-save freeze-horizons))
        (error (condition)
          (if (> (wal-catalog-flush-generation) wal-generation)
              (progn
                (setf *catalog-save-error-after-durable-p* t)
                (catalog-note-durable-save freeze-horizons))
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

(defstruct index-oid-reservation
  "Unissued OIDs below END, already excluded from the on-disk allocator."
  catalog-reference incarnation next end)

(defvar *index-oid-reservation* nil)

(defun allocate-detached-index-oid ()
  "Reserve storage before a detached index build releases the catalog locks.
Log a range at a time as in GetNewObjectId8. BTREE-INIT can open an existing
file, so wait for durability before using the range. Restart skips its tail.
Other objects use ALLOCATE-OID at or above the exclusive end of the range."
  (assert (and (sb-thread:holding-mutex-p *write-lock*)
               (sb-thread:holding-mutex-p *catalog-lock*)))
  (prevent-recovery-write "index file reservation")
  (let* ((pool *index-oid-reservation*)
         (start (catalog-next-oid *catalog*)))
    (when (and pool
               (eq *catalog* (sb-ext:weak-pointer-value
                              (index-oid-reservation-catalog-reference pool)))
               (eq *wal-storage-incarnation* (index-oid-reservation-incarnation pool))
               (<= (index-oid-reservation-end pool) start)
               (< (index-oid-reservation-next pool) (index-oid-reservation-end pool)))
      ;; A catalog save also settles preceding WAL work. Keep that barrier
      ;; if the reservation would have published more than the allocator.
      (when (wal-index-reservation-needs-save-p)
        (save-catalog :applied-logical-event-id nil))
      (return-from allocate-detached-index-oid
        (prog1 (index-oid-reservation-next pool)
          (incf (index-oid-reservation-next pool)))))
    ;; Limit gaps after frequent restarts. The persisted next OID must
    ;; itself fit the 32-bit physical catalog format.
    (when (>= start #xffffffff)
      (ereport "54000" "no more OIDs available for index storage"))
    (let ((end (min #xffffffff (+ start 64))))
      (setf (catalog-next-oid *catalog*) end)
      (save-catalog :applied-logical-event-id nil)
      (setf *index-oid-reservation*
            (make-index-oid-reservation
             :catalog-reference (sb-ext:make-weak-pointer *catalog*)
             :incarnation *wal-storage-incarnation* :next (1+ start) :end end))
      start)))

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

(defvar *maintenance-field-batch* nil
  "Bind for manual VACUUM and ANALYZE to publish all leaf fields together.")

(defvar *maintenance-field-owner* nil
  "Owning heap while a manual batch queues TOAST fields.")

(defvar *maintenance-field-dependencies* nil
  "Sampled leaf incarnations required by inherited parent statistics.")

(defstruct maintenance-field-change
  accessor old new)

(defstruct maintenance-field-batch
  (targets (make-hash-table :test #'eq)))

(defstruct maintenance-owner-token
  table node generation toast toast-nodes)

(defstruct maintenance-field-target
  object owner dependencies (fields (make-hash-table :test #'eq)) reports)

(defun capture-maintenance-owner (table)
  "Freeze the owner and both TOAST files before releasing maintenance gates."
  (let ((toast (pg-class-toast table)))
    (make-maintenance-owner-token
     :table table :node (table-admission-node table)
     :generation (pg-class-heap-generation table)
     :toast toast :toast-nodes (toast-storage-nodes toast))))

(defun maintenance-owner-token-same-p (left right)
  (and (eq (maintenance-owner-token-table left) (maintenance-owner-token-table right))
       (eql (maintenance-owner-token-node left) (maintenance-owner-token-node right))
       (eql (maintenance-owner-token-generation left) (maintenance-owner-token-generation right))
       (eq (maintenance-owner-token-toast left) (maintenance-owner-token-toast right))
       (equal (maintenance-owner-token-toast-nodes left) (maintenance-owner-token-toast-nodes right))))

(defun maintenance-owner-token-current-p (token)
  "Reject a replaced descriptor, in-place heap reset, or changed TOAST storage."
  (let ((table (maintenance-owner-token-table token)))
    (and (eq table (lookup-table-by-name (pg-class-name table)))
         (eql (maintenance-owner-token-node token) (table-admission-node table))
         (eql (maintenance-owner-token-generation token) (pg-class-heap-generation table))
         (toast-storage-current-p table (maintenance-owner-token-toast token)
                                  (maintenance-owner-token-toast-nodes token)))))

(defun maintenance-field-target-same-guard-p (target owner dependencies)
  (and (maintenance-owner-token-same-p (maintenance-field-target-owner target) owner)
       (= (length (maintenance-field-target-dependencies target)) (length dependencies))
       (every #'maintenance-owner-token-same-p
              (maintenance-field-target-dependencies target) dependencies)))

(defun maintenance-field-target-current-p (target)
  (let* ((object (maintenance-field-target-object target))
         (owner (maintenance-field-target-owner target))
         (table (maintenance-owner-token-table owner)))
    (and (maintenance-owner-token-current-p owner)
         (if (pg-class-p object)
             (eq object table)
             (eq object (pg-class-toast table)))
         (every #'maintenance-owner-token-current-p
                (maintenance-field-target-dependencies target))
         (loop for change being the hash-values of (maintenance-field-target-fields target)
               always (eql (maintenance-field-change-old change)
                           (maintenance-field-value change object))))))

(defun ensure-maintenance-field-target (object)
  "Merge by descriptor and owner incarnation; replace stale queued work."
  (let* ((batch *maintenance-field-batch*)
         (owner-table (or *maintenance-field-owner*
                          (and (pg-class-p object) object)
                          (error "TOAST maintenance requires its owning heap")))
         (owner (capture-maintenance-owner owner-table))
         (dependencies *maintenance-field-dependencies*)
         (prior (gethash object (maintenance-field-batch-targets batch))))
    (if (and prior
             (maintenance-field-target-same-guard-p
              prior owner dependencies))
        prior
        (setf (gethash object (maintenance-field-batch-targets batch))
              (make-maintenance-field-target
               :object object :owner owner :dependencies dependencies)))))

(defun queue-maintenance-field-change (target accessor old new)
  (let ((change (gethash accessor (maintenance-field-target-fields target))))
    (if change
        (setf (maintenance-field-change-new change) new)
        (setf (gethash accessor (maintenance-field-target-fields target))
              (make-maintenance-field-change
               :accessor accessor :old old :new new))))
  t)

(defun maintenance-field-value (change object)
  (funcall (symbol-function (maintenance-field-change-accessor change)) object))

(defun set-maintenance-field-value (change object value)
  (funcall (fdefinition (list 'setf (maintenance-field-change-accessor change)))
           value object))

(defun flush-maintenance-field-batch (batch)
  "Publish one catalog image for current owners, then report completed analyses.
Each field and its report share an owner guard. A changed heap generation,
TOAST owner, or sampled leaf invalidates that target before publication."
  (let ((targets (maintenance-field-batch-targets batch)))
    (when (plusp (hash-table-count targets))
      (wal-test-pause :before-manual-maintenance-batch-flush)
      (with-write-catalog-locks
        (let ((accepted nil))
          (maphash (lambda (object target)
                     (declare (ignore object))
                     (when (maintenance-field-target-current-p target)
                       (push target accepted)))
                   targets)
          (flet ((apply-fields (value-fn)
                   (dolist (target accepted)
                     (maphash
                      (lambda (accessor change)
                        (declare (ignore accessor))
                        (set-maintenance-field-value
                         change (maintenance-field-target-object target)
                         (funcall value-fn change)))
                      (maintenance-field-target-fields target)))))
            (when accepted
              (call-with-catalog-durability-rollback-under-lock
               (lambda () (apply-fields #'maintenance-field-change-old))
               (lambda ()
                 (apply-fields #'maintenance-field-change-new)
                 (wal-test-pause :before-manual-maintenance-catalog-save)
                 (save-catalog)))))
          (dolist (target accepted)
            (dolist (report (nreverse (maintenance-field-target-reports target)))
              (destructuring-bind (node automatic-p start completed-at through) report
                (report-analyze node automatic-p start
                                :completed-at completed-at :through through)))))))))

(defmacro with-maintenance-field-batch (&body body)
  "Group manual heap/TOAST and inherited ANALYZE fields; workers save at once."
  `(let ((*maintenance-field-batch* (make-maintenance-field-batch)))
     (multiple-value-prog1 (progn ,@body)
       (flush-maintenance-field-batch *maintenance-field-batch*))))

(defun report-analyze-after-maintenance-save (table node automatic-p start)
  "Bind a completion watermark to this target's queued statistics image."
  (if *maintenance-field-batch*
      (let ((target (gethash table
                             (maintenance-field-batch-targets *maintenance-field-batch*))))
        (unless (and target
                     (gethash 'pg-class-statistics
                              (maintenance-field-target-fields target)))
          (error "ANALYZE report has no queued statistics"))
        (multiple-value-bind (through completed-at)
            (capture-analyze-report-watermark node)
          (push (list node automatic-p start completed-at through)
                (maintenance-field-target-reports target))))
      (report-analyze node automatic-p start)))

(defmacro save-maintenance-fields-under-lock (descriptor &body updates)
  "Save one descriptor normally, or queue its fields for manual batch publication.
The batch keeps new values private until all heap and TOAST scans finish;
automatic and visibility-only paths retain their existing durability boundary."
  (let ((object (gensym "DESCRIPTOR-"))
        (target (gensym "TARGET-"))
        (saved (loop repeat (length updates) collect (gensym "OLD-"))))
    `(let* ((,object ,descriptor)
            ,@(loop for (accessor) in updates for old in saved
                    collect `(,old (,accessor ,object))))
       (if *maintenance-field-batch*
           (let ((,target (ensure-maintenance-field-target ,object)))
             ,@(loop for (accessor value) in updates for old in saved
                     collect `(queue-maintenance-field-change
                               ,target ',accessor ,old ,value))
             t)
           (call-with-catalog-durability-rollback-under-lock
            (lambda ()
              (setf ,@(loop for (accessor) in updates for old in saved
                            append `((,accessor ,object) ,old))))
            (lambda ()
              (setf ,@(loop for (accessor value) in updates
                            append `((,accessor ,object) ,value)))
              (save-catalog)))))))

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
