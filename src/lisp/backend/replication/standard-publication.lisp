;;;; Verify standard source identity, replica keys, publication and slot state.

(in-package #:pg)

(defun logical-standard-source-identity (options source)
  "Bind standard progress to the publisher cluster, database OID, and publication."
  (with-pg-client (replication (logical-startup-replication-client options))
    (let ((identity (first (pg-client-query replication "IDENTIFY_SYSTEM"))))
      (unless (and identity (= (length identity) 4) (aref identity 0))
        (error "invalid IDENTIFY_SYSTEM result"))
      (let ((database (first (pg-client-query source
                                              "SELECT oid FROM pg_catalog.pg_database WHERE datname=current_database()"))))
        (unless database (error "source database has no durable OID"))
        (format nil "standard|~a|~a|~a" (aref identity 0) (aref database 0)
                (logical-subscription-options-publication options))))))

(defun logical-standard-key-attnums (text count)
  "Use only indnkeyatts entries; indkey's trailing INCLUDE attributes are not keys."
  (let ((start 0) (values nil))
    (loop for end = (position #\Space text :start start)
          do (push (parse-integer text :start start :end end :junk-allowed nil) values)
          while end do (setf start (1+ end)))
    (setf values (nreverse values))
    (unless (and (plusp count) (<= count (length values)) (every #'plusp values))
      (error "invalid primary index key metadata"))
    (sort (subseq values 0 count) #'<)))

(defun logical-standard-key-signature (client table)
  (let* ((relations (pg-client-query
                     client
                     (format nil "SELECT c.oid FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relname=~a"
                             (logical-sql-literal table))))
         (oid (and (= 1 (length relations)) (parse-integer (aref (first relations) 0))))
         (index (and oid (first (pg-client-query client
                                                 (format nil "SELECT i.indkey,i.indnkeyatts FROM pg_catalog.pg_index i WHERE i.indexrelid=pg_catalog.pg_get_replica_identity_index(~d) AND i.indisprimary AND i.indisvalid" oid)))))
         (keys (and index (logical-standard-key-attnums (aref index 0) (parse-integer (aref index 1)))))
         (attributes (and keys (pg-client-query client
                                                (format nil "SELECT attnum,attnotnull FROM pg_catalog.pg_attribute WHERE attrelid=~d AND attnum>0 ORDER BY attnum" oid)))))
    (unless (and keys
                 (every (lambda (key)
                          (let ((row (find key attributes :key (lambda (row) (parse-integer (aref row 0))))))
                            (and row (equal "t" (aref row 1)))))
                        keys))
      (error "standard table ~a requires a valid non-null primary key" table))
    (format nil "~{~d~^,~}" keys)))

(defun logical-standard-copy-schema (source target table)
  (let ((columns (logical-table-schema source table t))
        (target-columns (logical-table-schema target table t)))
    (logical-validate-client-schema table columns target-columns)
    (unless (and columns
                 (equal (logical-standard-key-signature source table)
                        (logical-standard-key-signature target table)))
      (error "source and target primary keys differ for table ~a" table))
    columns))

(defun logical-standard-publication-row-supported-p (row)
  (and (= 8 (length row))
       (equal "public" (aref row 0)) (equal "r" (aref row 2))
       (equal "d" (aref row 3)) (equal "t" (aref row 5))
       (equal "f" (aref row 7))
       (equal (aref row 4)
              (format nil "~{~d~^ ~}"
                      (loop for i from 1 to (parse-integer (aref row 6)) collect i)))))

(defun logical-standard-validate-publication (source options)
  "Validate the complete selected publication before mutating the target."
  (let* ((publication (logical-subscription-options-publication options))
         (actions (pg-client-query source
                                   (format nil "SELECT puballtables,pubinsert,pubupdate,pubdelete,pubtruncate,pubviaroot FROM pg_catalog.pg_publication WHERE pubname=~a"
                                           (logical-sql-literal publication))))
         (rows (pg-client-query
                source
                (format nil "SELECT n.nspname,c.relname,c.relkind,c.relreplident,gpt.attrs::text,gpt.qual IS NULL,c.relnatts,c.relispartition FROM pg_catalog.pg_get_publication_tables(~a) gpt JOIN pg_catalog.pg_class c ON c.oid=gpt.relid JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace"
                        (logical-sql-literal publication))))
         (names nil))
    (unless (equalp actions '(#("f" "t" "t" "t" "t" "f")))
      (error "standard mode requires an explicit-table publication with all four publish actions"))
    (dolist (row rows)
      (unless (logical-standard-publication-row-supported-p row)
        (error "unsupported standard publication relation ~a.~a" (aref row 0) (aref row 1)))
      (pushnew (aref row 1) names :test #'equal))
    (setf names (sort names #'string<))
    (unless (equal names
                   (sort (copy-list (logical-subscription-options-tables options)) #'string<))
      (error "standard publication tables must match the configured table allowlist"))
    ;; Reject generated/dropped columns before SELECT * can silently change its
    ;; projection relative to Relation messages.
    (dolist (table names)
      (let* ((relations (pg-client-query
                         source
                         (format nil "SELECT c.oid FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relname=~a"
                                 (logical-sql-literal table))))
             (oid (and (= 1 (length relations))
                       (parse-integer (aref (first relations) 0) :junk-allowed nil))))
        (unless oid (error "standard source table ~a is missing or ambiguous" table))
        (when (pg-client-query
               source
               (format nil "SELECT attnum FROM pg_catalog.pg_attribute WHERE attrelid=~d AND attnum>0 AND (attisdropped OR attgenerated!='')" oid))
          (error "standard source table ~a has unsupported dropped/generated columns" table))))))

(defun logical-standard-resume-slot-safe-p (row marker)
  (and row (= 10 (length row))
       (equal "pgoutput" (aref row 0)) (equal "logical" (aref row 1))
       (equal "t" (aref row 2)) (equal "f" (aref row 3))
       (equal "f" (aref row 4)) (aref row 5) (aref row 6)
       (null (aref row 7)) (equal "f" (aref row 8)) (equal "f" (aref row 9))
       (<= (parse-replication-lsn (aref row 5)) marker)
       (<= (parse-replication-lsn (aref row 6)) marker)))

(defun logical-standard-validate-resume-slot (options marker)
  ;; logical.c starts at max(requested, confirmed_flush). Never let a replaced
  ;; or advanced source slot move past target durability.
  (with-pg-client (source (logical-startup-source-client options))
    (logical-standard-validate-publication source options)
    (unless (logical-standard-resume-slot-safe-p
             (logical-standard-remote-slot source options) marker)
      (error "standard source slot cannot safely resume the durable target marker"))))

(defun logical-standard-start-command (options marker)
  (format nil "START_REPLICATION SLOT ~a LOGICAL ~a (proto_version '1', publication_names ~a, binary 'false', streaming 'off', messages 'false', origin 'any')"
          (or (logical-subscription-options-actual-slot options)
              (error "standard actual slot was not loaded")) (wal-format-lsn marker)
          (logical-sql-literal (logical-subscription-options-publication options))))
