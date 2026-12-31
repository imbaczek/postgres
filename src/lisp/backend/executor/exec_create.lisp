;;;; Create tables and indexes using ordinary or partitioned storage.

(in-package #:pg)

(defun exec-stage-create-table (stream ast)
  "Create table metadata and storage without publishing either before COMMIT."
  (when (getf ast :partition-of)
    (return-from exec-stage-create-table (exec-create-partition stream ast)))
  (let* ((name (getf ast :name))
         (columns (getf ast :columns))
         (constraints (getf ast :constraints))
         (foreign-keys (remove-if-not (lambda (constraint) (eq :foreign-key (getf constraint :kind))) constraints))
         (transaction (begin-catalog-ddl))
         (class nil)
         (sequence-dependencies nil))
    (with-write-catalog-locks
      (reject-logical-transaction-ddl-private-table name)
      (unless (staged-relation-name-in-use-p transaction name)
        (admit-staged-catalog-change transaction)
        (when (and foreign-keys (logical-ddl-active-p transaction))
          (ereport "0A000" "foreign key DDL is unsupported during logical capture"))
        (let ((names (mapcar (lambda (column) (getf column :name)) columns)))
          (unless (= (length names) (length (remove-duplicates names :test #'string=)))
            (ereport "42701" "column specified more than once")))
        (stage-catalog-row-array-displacement transaction name)
        (setf class (make-table-definition (catalog-transaction-database transaction) name columns
                                           (getf ast :autovacuum-options)
                                           (table-not-null-reserved-names columns constraints)))
        (when (getf ast :partition-key)
          (admit-partition-ddl transaction)
          (when (or foreign-keys (getf ast :autovacuum-options))
            (ereport "0A000" "partitioned foreign keys and parent storage options are not supported"))
          (make-range-parent class (getf ast :partition-key)))
        (install-table-expressions class columns constraints)
        (setf sequence-dependencies
              (nth-value 1 (catalog-transaction-stage transaction :table name class)))))
    (cond (class
           (unless (pg-class-partitioning class)
             (catalog-transaction-create-storage (pg-class-relfilenode class) :heap)
             (create-table-toast-storage class t))
           (when (or (some (lambda (column) (or (getf column :primary) (getf column :unique))) columns)
                     (some (lambda (constraint) (not (eq :check (getf constraint :kind)))) constraints))
             (stage-new-table-constraint-indexes transaction class columns constraints))
           (when foreign-keys
             (stage-new-table-foreign-keys transaction class foreign-keys))
           (when *applying-transaction-ddl*
             (retain-logical-table-sequence-dependencies transaction name sequence-dependencies))
           (capture-staged-transaction-ddl (transaction)
             (unless *applying-transaction-ddl*
               (retain-logical-table-sequence-dependencies transaction name sequence-dependencies))
             (with-write-lock (first (parse-statements (catalog-table-definition-sql class))))))
          ((getf ast :if-not-exists)
           (send-notice stream (format nil "relation ~s already exists, skipping" name) "NOTICE" "42P07"))
          (t (ereport "42P07" "relation ~s already exists" name)))
    (send-command-complete stream "CREATE TABLE")))

(defun exec-stage-create-index (stream ast)
  "Build the index in private storage with retained relation admission."
  (let* ((transaction (begin-catalog-ddl))
         (table (with-write-lock (resolve-table-or-error (getf ast :table) t)))
         (family (when (pg-class-partitioning table) (lock-table-families (list table))))
         (name (getf ast :name))
         (index nil)
         (routine-bindings nil))
    (if family
        (progn
          (setf table (first family))
          (when (expression-index-definition-p ast)
            (ereport "0A000" "partitioned indexes require plain columns without a predicate")))
        (acquire-transaction-relation-locks (list (pg-class-relfilenode table))))
    (with-write-catalog-locks
      (setf table (admitted-partition-table table))
      (dolist (owner (or family (list table)))
        (check-table-not-in-use owner "CREATE INDEX")
        (check-no-pending-foreign-key-events owner :trigger-only-p t))
      (reject-logical-transaction-ddl-private-table (pg-class-name table))
      (let ((definition
              (if (expression-index-definition-p ast)
                  (make-analyzed-index-object nil name table ast)
                  (make-plain-index-definition table ast (resolve-attnums table (getf ast :columns))))))
        (unless (staged-relation-name-in-use-p transaction name)
          (admit-staged-catalog-change transaction)
          (setf index
                (assign-index-definition-identity definition (allocate-oid))
                routine-bindings (index-build-routine-bindings index)))))
    (cond ((and index family)
           (stage-partition-index transaction table (rest family) index))
          (index
           (with-fresh-command-snapshot (snapshot (backend-command-id *backend*))
             (stage-physical-index transaction table index t routine-bindings))
           (accept-relation-catalog-changes)
           (capture-staged-transaction-ddl (transaction)
             (catalog-index-replay-ast (catalog-standalone-index-definition-sql index table))))
          ((getf ast :if-not-exists)
           (send-notice stream (format nil "relation ~s already exists, skipping" name) "NOTICE" "42P07"))
          (t (ereport "42P07" "relation ~s already exists" name)))
    (send-command-complete stream "CREATE INDEX")))
