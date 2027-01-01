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
        (format nil "standard|~a|~a|~a|~a|~:{~a.~a.~a.~a/~}"
                (aref identity 0) (aref database 0)
                (logical-subscription-options-publication options)
                (logical-subscription-options-filter-signature options)
                (logical-subscription-options-publication-members options))))))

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

(defun logical-standard-table-oid (client table)
  (let ((relations (pg-client-query
                    client
                    (format nil "SELECT c.oid FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ~
                                 ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relname=~a"
                            (logical-sql-literal table)))))
    (unless (= 1 (length relations))
      (error "standard table ~a is missing or ambiguous" table))
    (parse-integer (aref (first relations) 0))))

(defun logical-standard-key-signature (client table &optional (oid (logical-standard-table-oid client table)))
  "Return the identity signature used by apply and the only names a copy filter may reference."
  (let* ((index (first (pg-client-query
                        client
                        (format nil "SELECT i.indkey,i.indnkeyatts FROM pg_catalog.pg_index i ~
                                     WHERE i.indexrelid=pg_catalog.pg_get_replica_identity_index(~d) ~
                                     AND i.indisprimary AND i.indisvalid" oid))))
         (keys (and index (logical-standard-key-attnums (aref index 0) (parse-integer (aref index 1)))))
         (attributes (and keys (pg-client-query
                                client
                                (format nil "SELECT attnum,attnotnull,attname FROM pg_catalog.pg_attribute ~
                                             WHERE attrelid=~d AND attnum>0 ORDER BY attnum" oid)))))
    (unless keys (error "standard table ~a requires a valid non-null primary key" table))
    (values (format nil "~{~d~^,~}" keys)
            (loop for key in keys
                  for row = (find key attributes :key (lambda (item) (parse-integer (aref item 0))))
                  unless (and row (equal "t" (aref row 1)) (stringp (aref row 2)))
                    do (error "missing or nullable primary key column in table ~a" table)
                  collect (aref row 2)))))

(defun logical-standard-copy-schema (source target table)
  (let ((columns (logical-table-schema source table t))
        (target-columns (logical-table-schema target table t)))
    (logical-validate-client-schema table columns target-columns)
    (unless (and columns
                 (equal (logical-standard-key-signature source table)
                        (logical-standard-key-signature target table)))
      (error "source and target primary keys differ for table ~a" table))
    columns))

(defun logical-standard-copy-filter (sql keys)
  "Rebuild a limited primary-key predicate from one pg_get_expr result.
The subscriber has no local publisher catalog for the cooked-expression
deparser. Never splice remote SQL into a copy query. Bound parsing, quote
each key and literal, and refuse unsupported nodes before target reset."
  (unless (and (stringp sql) (<= 1 (length sql) 8192) (not (find #\\ sql)))
    (error "unsupported standard publication filter text"))
  (let ((parser (make-sql-parser :tokens (tokenize sql))))
    (when (> (length (sql-parser-tokens parser)) 256)
      (error "standard publication filter is too complex"))
    (labels ((unsupported () (error "unsupported standard publication filter expression"))
             (literal (value)
               (cond ((eq value +null+) "NULL")
                     ((typep value '(signed-byte 64)) (format nil "~d" value))
                     ((stringp value) (logical-sql-literal value))
                     (t (unsupported))))
             (comparison (operator)
               (unless (member operator '("=" "<>" "<" "<=" ">" ">=") :test #'equal) (unsupported))
               operator)
             (render (node)
               (let ((a (second node)) (b (third node)) (c (fourth node)))
                 (case (first node)
                   (:column
                    (unless (and (null b) (member a keys :test #'equal)) (unsupported))
                    (catalog-sql-quote-ident a))
                   (:const (literal a))
                   (:bool (if a "TRUE" "FALSE"))
                   (:cast
                    ;; Narrowing a key could fail only after resetting the target.
                    ;; Keep typed literals and unbounded text relabels.
                    (unless (and (eql c -1)
                                 (or (and (member (first a) '(:const :bool))
                                          (member b '(:int2 :int4 :int8 :bool :text :varchar :uuid)))
                                     (and (eq (first a) :column) (member b '(:text :varchar)))))
                      (unsupported))
                    ;; C stores integer casts without necessarily folding them.
                    (when (and (eq (first a) :const) (integerp (second a)) (member b '(:int2 :int4 :int8)))
                      (sql-cast-value (second a) :int8 b -1))
                    (format nil "~a::~a" (render a) (catalog-expression-type-sql b c)))
                   (:binop
                    (unless (and (equal a "%") (eq (first c) :const)
                                 (integerp (second c)) (plusp (second c)))
                      (comparison a))
                    (format nil "(~a ~a ~a)" (render b) a (render c)))
                   ((:and :or)
                    (format nil "(~a ~a ~a)" (render a) (if (eq (first node) :and) "AND" "OR") (render b)))
                   (:not (format nil "(NOT ~a)" (render a)))
                   (:is-null (format nil "(~a IS ~:[~;NOT ~]NULL)" (render a) b))
                   (:is-bool
                    (format nil "(~a IS ~:[~;NOT ~]~a)" (render a) b
                            (ecase c ((t) "TRUE") ((nil) "FALSE") (:unknown "UNKNOWN"))))
                   (:in (format nil "(~a ~:[~;NOT ~]IN (~{~a~^, ~}))" (render a) c (mapcar #'render b)))
                   ((:any :all)
                    (unless (eq (first c) :array-literal) (unsupported))
                    (format nil "(~a ~a ~a (ARRAY[~{~a~^, ~}]))"
                            (render b) (comparison a) (if (eq (first node) :any) "ANY" "ALL")
                            (mapcar #'render (second c))))
                   (otherwise (unsupported))))))
      (let ((expression (parse-expr parser)))
        (unless (at-eof-p parser) (unsupported))
        (render expression)))))

(defun logical-standard-publication-row-supported-p (row)
  (and (= 12 (length row))
       (aref row 10) (aref row 11)
       (equal "public" (aref row 0)) (equal "r" (aref row 2))
       (equal "d" (aref row 3)) (equal "f" (aref row 7))
       ;; A missing deparse must never turn a filtered copy into a full one.
       (if (equal "t" (aref row 5))
           (null (aref row 8))
           (and (equal "f" (aref row 5)) (stringp (aref row 8)) (plusp (length (aref row 8)))))
       (equal (aref row 4)
              (format nil "~{~d~^ ~}"
                      (loop for i from 1 to (parse-integer (aref row 6)) collect i)))))

(defun logical-standard-table-query (source row)
  "Prepare a source-only SELECT inside the slot's snapshot, as in tablesync.c.
Reject dropped and generated columns before SELECT * could silently diverge
from the projection in pgoutput Relation messages."
  (let ((table (aref row 1))
        (filter (aref row 8))
        (oid (parse-integer (aref row 9))))
    (when (pg-client-query
           source
           (format nil "SELECT attnum FROM pg_catalog.pg_attribute ~
                        WHERE attrelid=~d AND attnum>0 AND (attisdropped OR attgenerated!='')" oid))
      (error "standard source table ~a has unsupported dropped/generated columns" table))
    (let ((sql (format nil "SELECT * FROM ONLY public.~a~@[ WHERE ~a~]"
                       (catalog-sql-quote-ident table)
                       (when filter
                         (logical-standard-copy-filter filter (nth-value 1 (logical-standard-key-signature source table oid)))))))
      ;; Plan the actual predicate before reset, including publisher type
      ;; resolution and constant folding. LIMIT 0 never scans the source.
      (when filter (pg-client-query source (concatenate 'string sql " LIMIT 0")))
      sql)))

(defun logical-standard-bind-filters (options queries)
  "Pin the same filter set at startup, inside the copy snapshot and on resume.
Use the existing OpenSSL SHA-256 binding so target progress stores no predicate
literals. A length prefix keeps adjacent queries distinct even with newlines.
Sort a copy by table name so the signature does not depend on copy order."
  (let* ((expected (logical-subscription-options-filter-signature options))
         (signature
           (if queries
               (let ((text (with-output-to-string (stream)
                             (loop for (nil . sql) in (sort (copy-list queries) #'string< :key #'car)
                                   do (format stream "~d ~a" (length sql) sql)))))
                 (ensure-scram-crypto)
                 (format nil "~{~2,'0x~}" (coerce (scram-sha256 (string->bytes text)) 'list)))
               "")))
    (when (and expected (not (equal expected signature)))
      (error "standard publication filter changed"))
    (setf (logical-subscription-options-filter-signature options) signature)))

(defun logical-standard-check-members (options members)
  "Pin the ordered publication, table and membership OIDs with each table name.
A SET TABLE filter change replaces pg_publication_rel even when a later SET
restores the original predicate. Never resume the old target in that case."
  (let ((expected (logical-subscription-options-publication-members options)))
    (unless (and members (or (not expected) (equal expected members)))
      (error "standard publication membership changed"))
    (unless expected
      (setf (logical-subscription-options-publication-members options) members))))

(defun logical-standard-monitor-query (options)
  (format nil "SELECT p.oid,r.prrelid,r.oid,c.relname ~
               FROM pg_catalog.pg_publication p ~
               JOIN pg_catalog.pg_publication_rel r ON r.prpubid=p.oid ~
               JOIN pg_catalog.pg_class c ON c.oid=r.prrelid ~
               JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace ~
               WHERE p.pubname=~a AND p.pubinsert AND p.pubupdate AND p.pubdelete ~
               AND p.pubtruncate AND NOT p.puballtables AND NOT p.pubviaroot ~
               AND n.nspname='public' AND NOT r.prexcept ORDER BY r.prrelid"
          (logical-sql-literal (logical-subscription-options-publication options))))

(defun logical-standard-check-live-publication (runtime)
  "Check a fresh publisher catalog snapshot before advancing target progress.
pgoutput has no notification for publication edits, including ones which hide
all the affected rows. After slot validation this connection exclusively runs
one SELECT. Rebind it to take a fresh snapshot at each Execute. If the
membership changed, stop before committing the new target position."
  (let* ((options (logical-subscription-runtime-options runtime))
         (source (logical-subscription-runtime-publication-monitor runtime))
         (sql (if (logical-subscription-runtime-publication-check-time runtime)
                  :rebind-unnamed-select
                  (logical-standard-monitor-query options)))
         (rows (pg-client-query source (make-pg-client-select-query sql nil))))
    (logical-standard-check-members options (loop for row in rows collect (coerce row 'list)))))

(defun logical-standard-validate-publication (source options)
  "Validate all tables and return source queries in configured copy order."
  (let* ((publication (logical-sql-literal (logical-subscription-options-publication options)))
         (actions (pg-client-query source
                                   (format nil "SELECT puballtables,pubinsert,pubupdate,pubdelete,pubtruncate,pubviaroot ~
                                                FROM pg_catalog.pg_publication WHERE pubname=~a" publication)))
         (tables (logical-subscription-options-tables options))
         (rows (pg-client-query
                source
                (format nil "SELECT n.nspname,c.relname,c.relkind,c.relreplident,gpt.attrs::text,gpt.qual IS NULL,~
                             c.relnatts,c.relispartition,pg_catalog.pg_get_expr(gpt.qual,gpt.relid),gpt.relid,gpt.pubid,r.oid ~
                             FROM pg_catalog.pg_get_publication_tables(~a) gpt ~
                             JOIN pg_catalog.pg_class c ON c.oid=gpt.relid ~
                             JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace ~
                             LEFT JOIN pg_catalog.pg_publication_rel r ON r.prpubid=gpt.pubid AND r.prrelid=gpt.relid ~
                             ORDER BY gpt.relid" publication))))
    (unless (equalp actions '(#("f" "t" "t" "t" "t" "f")))
      (error "standard mode requires an explicit-table publication with all four publish actions"))
    (dolist (row rows)
      (unless (logical-standard-publication-row-supported-p row)
        (error "unsupported standard publication relation ~a.~a" (aref row 0) (aref row 1))))
    (unless (equal (sort (mapcar (lambda (row) (aref row 1)) rows) #'string<)
                   (sort (copy-list tables) #'string<))
      (error "standard publication tables must match the configured table allowlist"))
    (let ((queries (loop for table in tables
                         for row = (find table rows :key (lambda (r) (aref r 1)) :test #'equal)
                         collect (cons table (logical-standard-table-query source row)))))
      (logical-standard-check-members
       options (loop for row in rows
                     collect (list (aref row 10) (aref row 9) (aref row 11) (aref row 1))))
      (logical-standard-bind-filters options (and (some (lambda (row) (aref row 8)) rows) queries))
      queries)))

(defun logical-standard-resume-slot-safe-p (row marker)
  (and row (= 10 (length row))
       (equal "pgoutput" (aref row 0)) (equal "logical" (aref row 1))
       (equal "t" (aref row 2)) (equal "f" (aref row 3))
       (equal "f" (aref row 4)) (aref row 5) (aref row 6)
       (null (aref row 7)) (equal "f" (aref row 8)) (equal "f" (aref row 9))
       (<= (parse-replication-lsn (aref row 5)) marker)
       (<= (parse-replication-lsn (aref row 6)) marker)))

(defun logical-standard-validate-resume-slot (options marker source)
  ;; logical.c starts at max(requested, confirmed_flush). Never let a replaced
  ;; or advanced source slot move past target durability.
  (logical-standard-validate-publication source options)
  (unless (logical-standard-resume-slot-safe-p
           (logical-standard-remote-slot source options) marker)
    (error "standard source slot cannot safely resume the durable target marker")))

(defun logical-standard-start-command (options marker)
  (format nil "START_REPLICATION SLOT ~a LOGICAL ~a (proto_version '1', publication_names ~a, binary 'false', streaming 'off', messages 'false', origin 'any')"
          (or (logical-subscription-options-actual-slot options)
              (error "standard actual slot was not loaded")) (wal-format-lsn marker)
          (logical-sql-literal (logical-subscription-options-publication options))))
