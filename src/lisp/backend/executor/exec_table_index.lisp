;;;; exec_table_index.lisp -- Table and index creation, validation, and removal.

(in-package #:pg)

(defun check-distinct-constraint-columns (table attnums primary-p)
  (loop for attnum in attnums
        for offset from 0
        when (position attnum attnums :end offset)
          do (ereport "42701" "column \"~a\" appears twice in ~a constraint"
                      (pg-column-name
                       (aref (pg-class-columns table) (1- attnum)))
                      (if primary-p "primary key" "unique"))))

(defun fsync-index (idx)
  (smgr-fsync (pg-index-relfilenode idx)))

(defun index-build-toast-reader (relfilenode function)
  "Read TOAST under the parent build gate and, when needed, an index lease.
The gate has drained writers, so a build already holding the write lock can read
without acquiring the TOAST index lock in the wrong order. Otherwise acquire a
read lease to protect the index lookup."
  (if (sb-thread:holding-mutex-p *write-lock*)
      (funcall function)
      (call-with-btree-relation-read-lock relfilenode function)))

(defun index-build-predicate-columns (index)
  "Collect the predicate's attribute dependencies once per heap scan."
  (let ((predicate (pg-index-predicate index))
        (columns nil))
    (when predicate
      (flet ((visit (node walk)
               (declare (ignore walk))
               (when (eq (first node) :col)
                 (pushnew (second node) columns :test #'eql))
               nil))
        (declare (dynamic-extent #'visit))
        (some-local-plan-expression #'visit predicate)))
    columns))

(defun index-build-external-attributes-p (values columns)
  (some (lambda (attnum) (heap-external-varlena-p (aref values (1- attnum)))) columns))

(defun index-build-physical-values (index tuple)
  "Save compression and external metadata for plain index keys."
  (let ((values (htup-values tuple))
        (compressed (htup-physical-compressed tuple))
        (keys (index-key-specifications index)))
    (when (some (lambda (key)
                  (and (integerp key)
                       (let ((slot (1- key)))
                         (or (and compressed (aref compressed slot))
                             (heap-external-varlena-p (aref values slot))))))
                keys)
      (let ((physical (copy-seq values)))
        (when compressed
          (dolist (key keys)
            (when (integerp key)
              (let ((slot (1- key)))
                (when (aref compressed slot)
                  (setf (aref physical slot) (aref compressed slot)))))))
        physical))))

(defun materialize-index-build-attributes (table tuple snapshot columns)
  (materialize-select-tuple table tuple (statement-protection-snapshot snapshot)
                            :index-reader #'index-build-toast-reader
                            :demand (cons table columns) :retain-external-p t))

(defun index-build-key (index table tuple snapshot &optional (predicate-columns (index-build-predicate-columns index)))
  "Evaluate the predicate before fetching external attributes needed only by the key."
  (let* ((values (htup-values tuple))
         (predicate-external (index-build-external-attributes-p values predicate-columns))
         ;; A predicate can materialize a plain key column in place.
         (physical (when predicate-external (index-build-physical-values index tuple))))
    (when predicate-external
      (materialize-index-build-attributes table tuple snapshot predicate-columns))
    (when (index-tuple-qualifies-p index values)
      (let* ((columns (or (pg-index-referenced-columns index) (pg-index-columns index)))
             (external (index-build-external-attributes-p values columns)))
        (when (and (not predicate-external) (or external (htup-physical-compressed tuple)))
          (setf physical (index-build-physical-values index tuple)))
        (when external
          (materialize-index-build-attributes table tuple snapshot columns))
        (let ((keys (evaluate-index-key index values)))
          (values (index-storage-key index table keys physical) keys))))))

(defun check-index-build-uniqueness (index table snapshot key name)
  "Reject a conflicting version visible to the build horizon."
  (let ((heap (pg-class-relfilenode table))
        (columns (pg-class-columns table)))
    (btree-scan-equal
     (pg-index-relfilenode index) key
     (lambda (tid)
       (let ((candidate (heapam-get-tuple heap (car tid) (cdr tid) columns)))
         (when (and candidate (htup-visible-p candidate snapshot))
           (ereport "23505" "could not create unique index \"~a\"" name)))))))

(defun build-concurrent-index (index table snapshot)
  "Build from one MVCC horizon while table writers still ignore this index."
  (let ((heap (pg-class-relfilenode table))
        (node (pg-index-relfilenode index))
        (columns (pg-class-columns table))
        (predicate-columns (index-build-predicate-columns index)))
    (heapam-scan
     heap columns snapshot
     (lambda (tuple)
       (check-for-interrupts)
       (multiple-value-bind (key values) (index-build-key index table tuple snapshot predicate-columns)
         (when key
           (when (index-key-requires-uniqueness-check-p index values)
             (check-index-build-uniqueness index table snapshot key (pg-index-name index)))
           (btree-insert node key (htup-block tuple) (htup-offnum tuple))))))))

(defun concurrent-index-validation-conflict (table tuple cursor)
  "Return the live conflict or XID wait that can still affect TUPLE's key."
  (let ((wait nil))
    (loop for tid = (btree-cursor-next-tid cursor)
          while tid
          finally (return wait)
          do
             (let ((candidate (heapam-get-tuple (pg-class-relfilenode table)
                                                (car tid) (cdr tid) (pg-class-columns table))))
               (when candidate
                 (let ((status (unique-conflict-status candidate nil)))
                   (cond
                     ((eq status :violation)
                      ;; The source tuple might have been replaced since the
                      ;; validation snapshot. Its successor can live under this key.
                      (let* ((source (heapam-get-tuple (pg-class-relfilenode table)
                                                       (htup-block tuple) (htup-offnum tuple)
                                                       (pg-class-columns table)))
                             (source-status (and source (unique-conflict-status source nil))))
                        (return (if (eq source-status :free) nil source-status))))
                     ((consp status) (setf wait status)))))))))

(defun validate-concurrent-index-tuple (index table tuple key unique)
  "Insert a reference-snapshot TID once, serializing with ordinary index writes."
  (let ((node (pg-index-relfilenode index))
        (block (htup-block tuple))
        (offset (htup-offnum tuple)))
    (loop
      (check-for-interrupts)
      (let ((status
              (with-btree-relation-lock (node)
                (let ((cursor (open-btree-equal-cursor-unlocked node key))
                      (matching nil))
                  (loop for tid = (btree-cursor-next-tid cursor)
                        while tid
                        do (setf matching t)
                           (when (and (= block (car tid)) (= offset (cdr tid)))
                             (return-from validate-concurrent-index-tuple nil)))
                  (with-write-lock
                    (let ((conflict
                            (when (and unique matching)
                              (concurrent-index-validation-conflict
                               table tuple (open-btree-equal-cursor-unlocked node key)))))
                      (unless conflict (btree-insert-unlocked node key block offset))
                      conflict))))))
        (cond
          ((null status) (return))
          ((eq status :violation)
           (ereport "23505" "could not create unique index \"~a\"" (pg-index-name index)))
          (t (wait-for-xid (cdr status))))))))

(defun validate-concurrent-index (index table snapshot built-snapshot)
  "Add missing TIDs visible to the reference snapshot.
Every version visible to BUILT-SNAPSHOT was indexed by the completed build.
The heap maintenance gate keeps these versions and their index entries stable
between scans. Checking the original horizon avoids probing the index for
unchanged rows, even when one key has many entries."
  (let ((predicate-columns (index-build-predicate-columns index)))
    (heapam-scan
     (pg-class-relfilenode table) (pg-class-columns table) snapshot
     (lambda (tuple)
       (check-for-interrupts)
       (unless (htup-visible-p tuple built-snapshot)
         (multiple-value-bind (key values) (index-build-key index table tuple snapshot predicate-columns)
           (when key
             (validate-concurrent-index-tuple index table tuple key
                                              (index-key-requires-uniqueness-check-p index values)))))))))

(defun build-index-entries (idx table &key unique name (removal-horizon (vacuum-data-oldest-xmin)))
  "Populate IDX with heap versions retained by REMOVAL-HORIZON.
The default horizon includes local activity and physical slots.

UNIQUE checks only tuples visible to the fresh statement snapshot.  The caller
holds the table DDL gate, which has drained other writers and maintenance
before this removal horizon is captured."
  ;; As in INSERT SELECT, reuse retired private pages and WAL batch scratch
  ;; between rows.
  (let* ((*wal-dirty-page-recycle-pool*
           (or *wal-dirty-page-recycle-pool* (make-array 2 :fill-pointer 0 :initial-element nil)))
         (*wal-page-batch-scratch* (or *wal-page-batch-scratch* (cons nil nil)))
         (heap-relfilenode (pg-class-relfilenode table))
         (index-relfilenode (pg-index-relfilenode idx))
         (columns (pg-class-columns table))
         (snapshot *current-snapshot*)
         (predicate-columns (index-build-predicate-columns idx)))
    (loop for block below (buf-nblocks heap-relfilenode)
          for page = (buf-read heap-relfilenode block)
          when page
            do (do-live-page-items (page offnum off len)
                 (let ((tuple (heapam-deform-page-item page block offnum off len columns)))
                   (when (and tuple
                              (not (tuple-prunable-p (htup-xmin tuple)
                                                     (htup-xmax tuple)
                                                     removal-horizon)))
                     (multiple-value-bind (key vals) (index-build-key idx table tuple snapshot predicate-columns)
                       ;; Retain recently dead versions for old snapshots, but
                       ;; don't let those versions create unique violations.
                       (when key
                         (when (and (index-key-requires-uniqueness-check-p idx vals unique)
                                    (htup-visible-p tuple snapshot))
                           (check-index-build-uniqueness idx table snapshot key name))
                         (btree-insert index-relfilenode key
                                       (htup-block tuple)
                                       (htup-offnum tuple))))))))
    ;; A missing :VALID field in an older catalog decodes as NIL.  Publish
    ;; the index only after every candidate TID has been inserted.
    (setf (pg-index-valid-p idx) t))
  (values))

(defun build-unique-index (idx table name)
  (build-index-entries idx table :unique t :name name))

(defun check-not-null-existing (table attnums constraint-name)
  (do-table-tuples (tuple table)
    (let ((values (htup-values tuple)))
      (dolist (attnum attnums)
        (when (eq (aref values (1- attnum)) +null+)
          (let ((col (aref (pg-class-columns table) (1- attnum))))
            (ereport "23502"
                     "column \"~a\" of relation \"~a\" contains null values"
                     (pg-column-name col)
                     (or constraint-name (pg-class-name table)))))))))

(defun table-not-null-reserved-names (columns constraints)
  "Names installed in the table catalog pass, before key indexes exist."
  (remove nil
          (append (loop for constraint in constraints
                        when (eq (getf constraint :kind) :check)
                          collect (getf constraint :name))
                  (loop for column in columns
                        append (cons (getf column :notnull-name)
                                     (mapcar (lambda (check) (getf check :name))
                                             (getf column :checks)))))))

(defun table-constraint-reserved-names (columns constraints)
  "Collect explicit names that must be preserved during default index naming."
  (remove nil
          (append (mapcar (lambda (constraint) (getf constraint :name)) constraints)
                  (loop for column in columns
                        append (list* (getf column :notnull-name)
                                      (getf column :primary-name)
                                      (getf column :unique-name)
                                      (mapcar (lambda (check) (getf check :name))
                                              (getf column :checks)))))))

(defun exec-create-table (stream ast)
  (let* ((name (getf ast :name))
         (db nil)
         (existing nil))
    ;; Catalog hash tables are mutated by DDL under the write lock.  Capture a
    ;; consistent existence check before doing any work outside that lock.
    (with-write-lock
      (setf db (current-database)
            existing (relation-name-in-use-p db name)))
    (when existing
      (if (getf ast :if-not-exists)
          (progn
            (send-notice stream
                         (format nil "relation \"~a\" already exists, skipping" name)
                         "NOTICE" "42P07")
            (send-command-complete stream "CREATE TABLE")
            (return-from exec-create-table nil))
          (ereport "42P07" "relation \"~a\" already exists" name)))
    (let ((cols (getf ast :columns))
          (constraints (getf ast :constraints)))
      (let ((names (mapcar (lambda (c) (getf c :name)) cols)))
        (when (/= (length names)
                  (length (remove-duplicates names :test #'string=)))
          (ereport "42701" "column specified more than once")))
      (let ((pk-count (+ (count-if (lambda (c) (getf c :primary)) cols)
                         (count-if (lambda (c) (eq (getf c :kind) :primary))
                                   constraints))))
        (when (> pk-count 1)
          (ereport "42P16"
                   "multiple primary keys for table \"~a\" are not allowed"
                   name)))
      (with-logical-ddl-publication (ast)
        (let* ((*catalog-save-error-after-durable-p* nil)
               (reserved-names (table-constraint-reserved-names cols constraints))
               (array-owner (catalog-row-array-relation db name))
               (prior-array-name (when array-owner (pg-class-row-array-name array-owner)))
               (class (create-table* db name cols reserved-names (getf ast :autovacuum-options)
                                     (table-not-null-reserved-names cols constraints)))
               (durable-generation *catalog-durable-generation*)
               (terminal-appended nil))
          ;; Once the terminal catalog WAL record is appended, recovery owns the
          ;; outcome even if a later flush or catalog image write fails. Do not
          ;; drop the table or its owned relations after that point.
          (with-error-cleanup
              (e (unless (or terminal-appended *catalog-save-error-after-durable-p*
                             (> *catalog-durable-generation* durable-generation))
                   (progn
                     ;; CREATE TABLE is one statement. A failed constraint
                     ;; build must not leave earlier indexes published.
                     (when (eq class (lookup-table name))
                       (drop-table* db name))
                     (when array-owner
                       (setf (pg-class-row-array-name array-owner) prior-array-name))
                     (save-catalog :applied-logical-event-id nil))))
            (install-table-expressions class cols constraints)
            (dolist (c (remove-if (lambda (c) (eq (getf c :kind) :check)) constraints))
              (let ((attnums (resolve-attnums class (getf c :columns))))
                (check-distinct-constraint-columns class attnums
                                                   (eq (getf c :kind) :primary))
                (case (getf c :kind)
                  (:primary
                   (dolist (attnum attnums)
                     (catalog-set-column-not-null class (aref (pg-class-columns class) (1- attnum)) t))
                   (let ((idx (create-index*
                               db
                               (or (getf c :name)
                                   (generate-index-name db name "pkey" reserved-names))
                               class attnums :unique t :primary t
                               :constraint t)))
                     (build-unique-index idx class (pg-index-name idx))
                     (fsync-index idx)))
                  (:unique
                   (let ((idx (create-index*
                               db
                               (or (getf c :name)
                                   (generate-unique-index-name
                                    db name class attnums reserved-names))
                               class attnums :unique t
                               :constraint t
                               :nulls-not-distinct
                               (getf c :nulls-not-distinct))))
                     (build-unique-index idx class (pg-index-name idx))
                     (fsync-index idx))))))
            (dolist (idx (table-indexes class))
              ;; CREATE TABLE starts with an empty heap; table-level indexes
              ;; have been built above and inline indexes are empty here.
              (setf (pg-index-valid-p idx) t)
              (fsync-index idx))
            (save-catalog :final-ddl-p t :logical-event
                          (logical-catalog-event-for-ast ast)
                          :on-record-appended (lambda () (setf terminal-appended t)))
            (let ((toast (pg-class-toast class)))
              (note-maintenance-created-heaps (pg-class-relfilenode class)
                                              (when toast (pg-toast-relfilenode toast)))))))
      (send-command-complete stream "CREATE TABLE"))))

(defun check-no-dependent-view (relation relations)
  (multiple-value-bind (oid kind name)
      (etypecase relation
        (pg-class (values (pg-class-oid relation) "table" (pg-class-name relation)))
        (pg-index (values (pg-index-oid relation) "index" (pg-index-name relation))))
    (let ((dependent (first (dependent-views relations oid))))
      (when dependent
        (ereport "2BP01" "cannot drop ~a ~s because view ~s depends on it"
                 kind name (pg-class-name dependent))))))

(defun exec-drop-table (stream ast)
  (let* ((names (getf ast :names))
         (if-exists (getf ast :if-exists))
         (db nil)
         (relations nil)
         (relfilenodes nil)
         (dropped-names nil))
    (with-write-lock
      (setf db (current-database)
            relations
            (remove-duplicates
             (mapcar (lambda (reference)
                       (let ((class (lookup-sql-user-relation reference))
                             (name (sql-relation-base-name reference)))
                         (unless (or class if-exists)
                           (ereport "42P01" "table \"~a\" does not exist" name))
                         (cons name class)))
                     names)
             :test (lambda (left right)
                     (and (eq (cdr left) (cdr right))
                          (equal (car left) (car right))))
             :from-end t)
            relfilenodes
            (loop for entry in relations
                  for class = (cdr entry)
                  when class collect (pg-class-relfilenode class))))
    (with-relation-build-locks (relfilenodes t)
      (with-logical-ddl-publication (ast)
        ;; A concurrent DROP/CREATE may have replaced a name while we waited.
        ;; Never delete a relation whose gate was not part of this operation.
        (dolist (entry relations)
          (let* ((name (car entry))
                 (original (cdr entry))
                 (current (gethash name (database-tables db))))
            (when (and original
                       (not (eq original current))
                       (not if-exists))
              (if current
                  (ereport "55000" "table \"~a\" changed while waiting for lock"
                           name)
                  (ereport "42P01" "table \"~a\" does not exist" name)))))
        (let ((tables (loop for (name . original) in relations
                            when (and original (eq original (gethash name (database-tables db))))
                              collect original)))
          (check-stored-regclass-drop-dependencies
           db (append tables (loop for table in tables append (table-indexes table)))))
        (with-catalog-mutation-rollback (db)
          (dolist (entry relations)
            (let* ((name (car entry))
                   (original (cdr entry))
                   (current (gethash name (database-tables db))))
              (if (and original (eq original current))
                  (progn
                    (check-no-dependent-view current (database-tables db))
                    (dolist (index (table-indexes current))
                      (check-no-dependent-view index (database-tables db)))
                    (drop-table* db name)
                    (push name dropped-names))
                  (send-notice stream
                               (format nil "table \"~a\" does not exist, skipping"
                                       name)))))
          (cond (dropped-names
                 (let ((replay (copy-list ast)))
                   (setf (getf replay :names) (nreverse dropped-names))
                   (save-catalog :final-ddl-p t :logical-event
                                 (logical-catalog-event-for-ast replay))))
                (*logical-event-schema-contract*
                 (logical-validate-schema-contract-under-write-lock
                  (getf *logical-event-schema-contract* :schema-after) :after))))))
    (send-command-complete stream "DROP TABLE")))

(defun drop-index-relation-lock-set (entries table-lookup)
  "Return each index and owning heap relfilenode from captured ENTRIES."
  (loop for entry in entries
        for index = (cdr entry)
        for table = (when index
                      (funcall table-lookup (pg-index-table-oid index)))
        when index
          append (cons (pg-index-relfilenode index)
                       (when table (list (pg-class-relfilenode table))))))

(defun expression-index-definition-p (ast)
  (or (getf ast :index-keys) (getf ast :predicate)))

(defun reserve-index-definition-identity (definition)
  "Reserve one identity for a detached index and its provisional B-tree."
  (let ((oid (allocate-oid)))
    (setf (pg-index-oid definition) oid
          (pg-index-relfilenode definition) oid)
    definition))

(defun allocate-index-definition (table ast columns)
  "Analyze a detached index before allocating its persistent storage identity."
  (let ((name (getf ast :name)))
    (reserve-index-definition-identity
     (if (expression-index-definition-p ast)
         (make-analyzed-index-object nil name table ast)
         (make-index-object nil name table columns :unique (getf ast :unique)
                                                   :nulls-not-distinct (getf ast :nulls-not-distinct))))))

(defun exec-create-index (stream ast)
  "Build privately while holding the table gate, then publish the index.
OID reservation, build, file sync and detached relfile cleanup stay outside the
final publication scope. Under the write and catalog locks, revalidate and capture
a fresh schema precondition before mutation, event creation and durable save or
catalog rollback.
Release these locks before waiting for commit or sending replies."
  (let* ((*catalog-save-error-after-durable-p* nil)
         (name (getf ast :name))
         (advanced-p (expression-index-definition-p ast))
         (columns (getf ast :columns))
         (if-not-exists (and (null *logical-event-apply-id*) (getf ast :if-not-exists)))
         (db nil)
         (table nil)
         (existing nil)
         (skipped nil))
    (with-write-lock
      (setf db (current-database)
            table (resolve-table-or-error (getf ast :table)))
      (unless advanced-p (check-index-key-count columns))
      (setf existing (relation-name-in-use-p db name))
      (when (and existing (not advanced-p))
        (let ((attnums (resolve-attnums table columns)))
          (when if-not-exists (check-index-definition table attnums)))))
    (when existing
      (if if-not-exists
          (progn
            (send-notice stream
                         (format nil "relation \"~a\" already exists, skipping" name)
                         "NOTICE" "42P07")
            (send-command-complete stream "CREATE INDEX")
            (return-from exec-create-index nil))
          (ereport "42P07" "relation \"~a\" already exists" name)))
    (with-relation-build-lock ((pg-class-relfilenode table))
      (let ((*current-snapshot* (refresh-statement-snapshot))
            (idx nil)
            (routine-bindings nil)
            (preserve-relfile nil))
        ;; The table gate prevents schema changes and writers while the build
        ;; runs. Resolve the columns and reserve the OID only after the gate is
        ;; acquired, then persist the reservation before creating the relfile.
        (with-write-catalog-locks
          (ensure-current-table table)
          (let ((attnums (unless advanced-p (resolve-attnums table columns))))
            (setf existing (relation-name-in-use-p db name))
            (when existing
              (if if-not-exists
                  (setf skipped t)
                  (ereport "42P07" "relation \"~a\" already exists" name)))
            (unless advanced-p (check-index-definition table attnums))
            (unless skipped
              (setf idx (allocate-index-definition table ast attnums)
                    routine-bindings (index-build-routine-bindings idx))
              (save-catalog :applied-logical-event-id nil))))
        (unless skipped
          (handler-case
              (progn
                (btree-init (pg-index-relfilenode idx))
                (build-index-entries idx table :unique (pg-index-unique-p idx) :name name)
                (fsync-index idx)
                (wal-test-pause :after-ordinary-index-build)
                (with-logical-ddl-publication (ast)
                  (ensure-current-table table)
                  (setf existing (relation-name-in-use-p db name))
                  (when existing
                    (if if-not-exists
                        (setf skipped t)
                        (ereport "42P07" "relation \"~a\" already exists" name)))
                  (unless skipped
                    (validate-index-build-routine-bindings routine-bindings #'sql-stored-routine-by-oid)
                    (validate-index-build-logical-capture routine-bindings db))
                  (let ((durable-generation *catalog-durable-generation*))
                    (handler-case
                        (progn
                          (if skipped
                              (progn
                                (wal-defer-relation-delete (pg-index-relfilenode idx))
                                (save-catalog :final-ddl-p t :applied-logical-event-id nil))
                              (progn
                                (publish-index* db idx table)
                                (save-catalog :final-ddl-p t :logical-event
                                              (logical-catalog-event-for-ast ast)))))
                      (error (publish-condition)
                        ;; Do not roll back memory if WAL has published this
                        ;; catalog image: later writes must keep maintaining
                        ;; any index that restart recovery will restore.
                        (if (or *catalog-save-error-after-durable-p*
                                (> *catalog-durable-generation* durable-generation))
                            (setf preserve-relfile t)
                            ;; Keep catalog readers behind *write-lock* while
                            ;; undoing a publication that was not durable.
                            (when (eq idx (gethash name (database-indexes db)))
                              (remhash name (database-indexes db))
                              (setf (pg-class-indexes table)
                                    (delete (pg-index-oid idx)
                                            (pg-class-indexes table)))))
                        (error publish-condition))))))
            (error (condition)
              ;; Before publication, no reader can know this relfilenode, so
              ;; discard its pages together with a catalog save.
              (unless (or preserve-relfile *wal-poisoned*)
                (handler-case
                    (with-write-catalog-locks
                      (wal-defer-relation-delete (pg-index-relfilenode idx))
                      (save-catalog :applied-logical-event-id nil))
                  (error (cleanup-condition)
                    (declare (ignore cleanup-condition)))))
              (error condition))))))
    (when skipped
      (send-notice stream
                   (format nil "relation \"~a\" already exists, skipping" name)
                   "NOTICE" "42P07"))
    (send-command-complete stream "CREATE INDEX")))

(defun refresh-index-ddl-target (name original &optional if-exists)
  "Follow catalog versions of the same locked index, never a replacement."
  (let ((current (lookup-index name)))
    (cond
      ((and current (= (pg-index-oid current) (pg-index-oid original))
            (= (pg-index-relfilenode current) (pg-index-relfilenode original)))
       current)
      (current
       (ereport "55000" "index \"~a\" changed while waiting for lock" name))
      ((not if-exists)
       (ereport "42704" "index \"~a\" does not exist" name)))))

(defun logical-index-drop-ast (database ast entries)
  "Exclude local-only indexes and relations that appeared after target capture."
  (let ((names
          (loop for (name . index) in entries
                for current = (gethash name (database-indexes database))
                when (or (null current)
                         (and (eq index current) (pg-index-logical-visible-p current)))
                  collect name)))
    (when names
      (let ((event (copy-list ast)))
        (setf (getf event :names) names)
        event))))

(defun logical-index-ddl-event (ast)
  "Verify the received event's target shape even when local cleanup emits no event."
  (cond
    (ast (logical-catalog-event-for-ast ast))
    (*logical-event-schema-contract*
     (logical-validate-schema-contract-under-write-lock
      (getf *logical-event-schema-contract* :schema-after) :after)
     nil)))

(defun exec-drop-index (stream ast)
  (let* ((names (getf ast :names))
         (if-exists (getf ast :if-exists))
         (database nil)
         (entries nil)
         (relfilenodes nil))
    (with-write-lock
      (setf database (current-database)
            entries (mapcar (lambda (name) (cons name (lookup-index name))) names)
            relfilenodes (drop-index-relation-lock-set entries #'find-table-by-oid)))
    (dolist (entry entries)
      (unless (or (cdr entry) if-exists)
        (ereport "42704" "index \"~a\" does not exist" (car entry))))
    (with-relation-build-locks (relfilenodes t)
      (with-logical-ddl-publication (ast)
        (dolist (entry entries)
          (when (cdr entry)
            (setf (cdr entry) (refresh-index-ddl-target (car entry) (cdr entry) if-exists))
            (when (cdr entry)
              (check-no-dependent-view (cdr entry) (database-tables database)))))
        ;; Preflight every dependency before changing any part of a multi-index drop.
        (loop for (name . index) in entries
              when (and index (pg-index-constraint-owned-p index))
                do (let ((table (find-table-by-oid (pg-index-table-oid index))))
                     (ereport "2BP01"
                              "cannot drop index \"~a\" because constraint \"~a\" on table \"~a\" requires it"
                              name name (if table (pg-class-name table) "?"))))
        (check-stored-regclass-drop-dependencies database (remove nil (mapcar #'cdr entries)))
        (let ((logical-ast (logical-index-drop-ast database ast entries)))
          (with-catalog-mutation-rollback (database)
            (loop for (name . index) in entries
                  do (if (and index (eq index (gethash name (database-indexes database))))
                         (drop-index* database name)
                         (send-notice stream (format nil "index \"~a\" does not exist, skipping" name))))
            (save-catalog :final-ddl-p t :logical-event (logical-index-ddl-event logical-ast))))))
    (send-command-complete stream "DROP INDEX")))
