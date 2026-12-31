;;;; Primary WAL catalog publication and deferred relation deletion.

(in-package #:pg)

(defun wal-append-catalog-slice (type payload prefix &optional (start 0) (end (length payload)) (xid 0))
  "Give CRC and stream I/O the simple backing span of an exact-length catalog view."
  (sb-kernel:with-array-data ((storage payload) (base start) (limit end))
    (wal-append-record type xid storage base limit nil prefix)))

(defun wal-append-catalog-chunks (payload count)
  "Append slices of a serialized catalog. The caller still materializes the
complete payload. Streaming serialization into a temporary file would bound
writer memory, as recovery already does for incomplete batches."
  (loop for index from 0 below count
        for start = (* index +wal-catalog-chunk-size+)
        for end = (min (length payload) (+ start +wal-catalog-chunk-size+))
        for prefix = (wal-encode-catalog-chunk-payload nil index count)
        do (wal-append-catalog-slice +wal-record-catalog-chunk+ payload prefix start end))
  (values))

(defun wal-defer-relation-delete (relfilenode)
  (when *wal-ready*
    (sb-thread:with-mutex (*wal-lock*)
      (pushnew relfilenode *wal-pending-deletes* :test #'eql)))
  (values))

(defun wal-catalog-flush-generation ()
  "Return the number of catalog WAL commits known to have reached durable WAL."
  (sb-thread:with-mutex (*wal-lock*)
    *wal-catalog-flush-generation*))

(defun wal-live-logical-slot-for-database-p (slot database-oid)
  (and (wal-logical-slot-p slot)
       (eql database-oid (wal-replication-slot-database-oid slot))
       (not (eq (wal-replication-slot-wal-status slot) :lost))))

(defun wal-logical-catalog-event-needed-under-lock-p (database-oid)
  "Whether a live slot or in-flight snapshot needs DATABASE-OID catalog events.

Call while holding *WAL-LOCK*. Provisional interests close the gap between
snapshot capture under *WRITE-LOCK* and durable slot publication."
  (or (wal-logical-capture-required-under-lock-p)
      (loop for interested-database being the hash-values of
            *wal-logical-catalog-event-interests*
              thereis (= database-oid interested-database))
      (loop for slot being the hash-values of *wal-replication-slots*
              thereis (wal-live-logical-slot-for-database-p slot database-oid))))

(defun wal-transactional-ddl-mode-under-lock (database-oid)
  "Classify durable and provisional interests before staging or publishing DDL."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (when (loop for oid being the hash-values of *wal-logical-catalog-event-interests*
                thereis (= oid database-oid))
    (return-from wal-transactional-ddl-mode-under-lock :incompatible))
  (let ((capable-p nil))
    (loop for slot being the hash-values of *wal-replication-slots*
          when (wal-live-logical-slot-for-database-p slot database-oid)
            do (unless (wal-transactional-ddl-slot-plugin-p (wal-replication-slot-plugin slot))
                 (return-from wal-transactional-ddl-mode-under-lock :incompatible))
               (setf capable-p t))
    (cond (capable-p :transactional)
          ((wal-logical-capture-required-under-lock-p) :incompatible))))

(defun wal-register-logical-catalog-event-interest-under-writer-lock
    (registration database-oid)
  "Protect sequence/DDL events after a snapshot boundary until slot publish."
  ;; WAL loads before the snapshot structure is defined, so keep validation
  ;; independent of its generated predicates. Callers pass the active
  ;; registration created by snapshot capture.
  (unless (and registration
               (integerp database-oid) (<= 1 database-oid #xFFFFFFFF))
    (error "logical catalog event interest requires a snapshot and database"))
  ;; The capture caller still holds *WRITE-LOCK*: taking *WAL-LOCK* here follows
  ;; the write -> WAL order and makes the interest visible before writers resume.
  (sb-thread:with-mutex (*wal-lock*)
    (setf (gethash registration *wal-logical-catalog-event-interests*)
          database-oid))
  registration)

(defun wal-release-logical-catalog-event-interest (registration)
  (when registration
    (sb-thread:with-mutex (*wal-lock*)
      (remhash registration *wal-logical-catalog-event-interests*)))
  (values))

(defun wal-prepare-logical-catalog-event-under-lock (event)
  "Validate EVENT and return it only if a slot or in-flight snapshot needs it.
Call with the WAL lock held, before beginning publication."
  (when event
    (when (< (length event) 4)
      (wal-invalid-input "invalid WAL logical catalog event envelope"))
    (when (wal-logical-catalog-event-needed-under-lock-p (wal-u32 event 0))
      (when (< (length event) 8)
        (wal-invalid-input "invalid WAL logical catalog event envelope"))
      (when (> (+ +wal-header-size+ (length event)) +wal-segment-size+)
        (wal-invalid-input "WAL logical catalog event exceeds the segment size"))
      event)))

(defun wal-catalog-preflight-under-lock ()
  "Settle earlier page publications and CLOG work before a catalog change."
  (wal-settle-page-publications-under-lock)
  (wal-require-no-pending-storage))

(defun wal-visibility-batch-p (node)
  "Check whether the current WAL batch contains only NODE's visibility pages.
This is a cost check under writer exclusion. Catalog publication still
settles its predecessors and takes a fresh inventory under the WAL lock."
  (sb-thread:with-mutex (*wal-lock*)
    (and *wal-ready* (not *wal-pending-btree-split*) (not *wal-pending-deletes*)
         (not *wal-pending-page-publication*)
         (plusp (hash-table-count *wal-page-cache*))
         (loop for key being the hash-keys of *wal-page-cache*
               always (and (eql (first key) node) (eq (second key) :visibility))))))

(defun wal-index-reservation-needs-save-p ()
  "Run the catalog WAL preflight before using an already reserved file.
Drain queued commits before the build and keep the full publication path
when it would apply pending pages, splits or deletions."
  (if *wal-ready*
      (with-wal-critical
        (wal-catalog-preflight-under-lock)
        (or *wal-pending-btree-split* *wal-pending-deletes*
            (plusp (hash-table-count *wal-page-cache*))))
      (sb-thread:with-mutex (*wal-lock*)
        (wal-require-no-pending-storage)
        nil)))

(defstruct (pending-catalog-event (:constructor make-pending-catalog-event (database-oid encode)))
  "The WAL lock protects interest in DATABASE-OID. ENCODE must run outside it."
  (database-oid nil :read-only t)
  (encode nil :read-only t))

(defun wal-publish-catalog (catalog-bytes write-function relation-deletes logical-event
                            on-record-appended on-durable xid)
  "Return the terminal LSN, or NIL before any effects if DDL needs encoding.
Keep the no-interest decision under the same WAL lock as publication."
  (let ((commit-lsn nil))
    (with-wal-publication-fence (begin-publication)
      (when (pending-catalog-event-p logical-event)
        (when (wal-logical-catalog-event-needed-under-lock-p (pending-catalog-event-database-oid logical-event))
          (return-from wal-publish-catalog nil))
        (setf logical-event nil))
      (wal-catalog-preflight-under-lock)
      (let* ((logical-event (wal-prepare-logical-catalog-event-under-lock logical-event))
             (deletes (sort (remove-duplicates
                             (append (copy-list *wal-pending-deletes*)
                                     (copy-list relation-deletes))
                             :test #'eql)
                            #'<))
             (keys (wal-primary-page-keys deletes))
             (claim-write nil)
             (timestamp (when (plusp xid) (postgres-current-timestamp)))
             (chunked-p (> (+ +wal-header-size+ (if timestamp 8 0) (wal-catalog-prefix-size deletes)
                              (length catalog-bytes))
                           +wal-segment-size+))
             ;; A standalone single record can borrow the immutable catalog bytes.
             ;; Chunk and commit records share one contiguous payload for their CRCs.
             (prefix (unless chunked-p
                       (wal-encode-catalog-prefix (length catalog-bytes) deletes :timestamp timestamp)))
             (catalog-payload (when chunked-p (wal-encode-catalog-payload catalog-bytes deletes)))
             (chunk-count (when chunked-p (wal-catalog-chunk-count catalog-payload)))
             (commit-payload (when chunked-p
                               (if timestamp
                                   (wal-encode-catalog-transaction-commit timestamp catalog-payload)
                                   (wal-encode-catalog-commit-payload catalog-payload chunk-count)))))
        (wal-primary-preflight-page-keys keys)
        (with-wal-primary-page-spool (spool)
          (begin-publication)
          (let ((batch-start (wal-append-batch-start)))
            (wal-primary-record-page-xids keys batch-start)
            (setf claim-write (wal-begin-claim-write nil batch-start keys)))
          (wal-primary-append-pages keys spool :claim-write claim-write)
          (wal-primary-seal-page-spool spool)
          (when keys (wal-test-pause :after-catalog-page-images :sync-output t))
          (when chunked-p
            (wal-append-catalog-chunks catalog-payload chunk-count)
            (when *wal-output-stream* (finish-output *wal-output-stream*))
            (wal-test-pause :after-catalog-chunks))
          (when logical-event
            (wal-append-record +wal-record-logical-catalog-event+ 0 logical-event))
          (when (and *wal-vacuum-full-publication*
                     *wal-test-before-vacuum-full-catalog-record-appended-hook*)
            (funcall *wal-test-before-vacuum-full-catalog-record-appended-hook*))
          (setf commit-lsn
                (if chunked-p
                    (wal-append-record +wal-record-catalog-commit+ xid commit-payload)
                    (wal-append-catalog-slice +wal-record-catalog+ catalog-bytes prefix
                                              0 (length catalog-bytes) xid)))
          (when timestamp (wal-note-outcome-under-lock timestamp))
          (when on-record-appended (funcall on-record-appended))
          (when (and *wal-vacuum-full-publication*
                     *wal-test-pause-at*
                     (string= *wal-test-pause-at* "after-vacuum-full-catalog-wal-append"))
            (finish-output *wal-output-stream*)
            (fsync-stream *wal-output-stream*)
            (when *wal-new-segments*
              (fsync-directory (wal-directory))
              (setf *wal-new-segments* '()))
            (wal-test-pause :after-vacuum-full-catalog-wal-append))
          (when (and *wal-vacuum-full-publication*
                     *wal-test-before-vacuum-full-catalog-flush-hook*)
            (funcall *wal-test-before-vacuum-full-catalog-flush-hook*))
          (wal-flush)
          (incf *wal-catalog-flush-generation*)
          (when on-durable (funcall on-durable commit-lsn))
          (wal-test-pause :after-catalog-wal-flush)
          (when *wal-vacuum-full-publication*
            (wal-test-pause :after-vacuum-full-catalog-wal-flush))
          (when (and *wal-vacuum-full-publication*
                     *wal-test-after-vacuum-full-catalog-flush-hook*)
            (funcall *wal-test-after-vacuum-full-catalog-flush-hook*))
          (wal-primary-apply-page-spool spool)
          (funcall write-function catalog-bytes)
          (dolist (relfilenode deletes) (smgr-forget relfilenode :delete t))
          (setf *wal-pending-deletes*
                (set-difference *wal-pending-deletes* deletes :test #'eql))
          (when deletes (fsync-directory (merge-pathnames "base/" *pgdata*)))
          (wal-publish-claim-anchors claim-write commit-lsn)
          (wal-clear-page-cache)
          (setf *wal-pending-btree-split* nil))))
    commit-lsn))

(defun wal-commit-catalog (catalog-bytes write-function
                           &key relation-deletes logical-event (xid 0)
                             on-record-appended on-durable)
  "Durably publish a full catalog image and any deferred relation drops.
XID is nonzero only for an independent SQL outcome.
With WAL ready, return the exact end LSN of the terminal catalog record after
local apply. ON-RECORD-APPENDED runs after that record is appended; ON-DURABLE
receives its end LSN after the flush and before local page, catalog and drop
application. An incomplete publication fail-stops, retaining the first error.
Without WAL, write the catalog, call ON-DURABLE with NIL, and return no values.
LOGICAL-EVENT may be a pending event or encoded bytes. Check interest under
the WAL lock before making changes. If a reader needs the event, encode
it outside the lock and recheck interest under the lock before publishing."
  (unless *wal-ready*
    (sb-thread:with-mutex (*wal-lock*) (wal-require-no-pending-storage))
    (funcall write-function catalog-bytes)
    (sb-thread:with-mutex (*wal-lock*)
      (incf *wal-catalog-flush-generation*))
    (when on-durable (funcall on-durable nil))
    (return-from wal-commit-catalog (values)))
  (flet ((publish (event)
           (wal-publish-catalog catalog-bytes write-function relation-deletes event
                                on-record-appended on-durable xid)))
    (or (publish logical-event)
        (publish (funcall (pending-catalog-event-encode logical-event))))))
