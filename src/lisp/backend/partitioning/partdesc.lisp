;;;; partdesc.lisp -- Partition identities in a single catalog view.

(in-package #:pg)

(defun table-relation-kind (table)
  (cond ((pg-class-partitioning table) #\p)
        ((pg-class-view-definition table) #\v)
        (t #\r)))

(defun table-admission-node (table)
  "Use the parent's allocated OID only for relation admission. The catalog
allocator reserves it in the same space as physical nodes. Never pass the
result to storage without first selecting a heap."
  (if (pg-class-partitioning table) (pg-class-oid table) (pg-class-relfilenode table)))

(defun partition-table-p (table)
  (and table (or (pg-class-partitioning table) (pg-class-partition-bound table))))

(defun require-ordinary-table (table operation)
  (when (partition-table-p table)
    (ereport "0A000" "~a is not supported on a partition hierarchy" operation))
  table)

(defun partition-member-table (bound &optional database)
  "Resolve a child through the transaction overlay or a caller's detached catalog.
The name is only a lookup key. Never accept a newly created namesake."
  (let ((child (if database
                   (gethash (partition-bound-name bound) (database-tables database))
                   (lookup-table-by-name (partition-bound-name bound)))))
    (unless (and child (eql (pg-class-oid child) (partition-bound-oid bound)))
      (ereport "40001" "partition ~s changed during lookup" (partition-bound-name bound)))
    child))

(defun partition-children (table)
  "Resolve the current generation's leaves under the catalog read lock."
  (map 'list #'partition-member-table (partition-descriptor-ranges (pg-class-partitioning table))))

(defun validate-partition-parent (table descriptor)
  (let* ((position (1- (partition-descriptor-attnum descriptor)))
         (columns (pg-class-columns table))
         (column (and (< -1 position (length columns)) (aref columns position))))
    (unless (and (eql (partition-descriptor-parent-oid descriptor) (pg-class-oid table))
                 column (not (pg-column-dropped-p column))
                 (eq (partition-descriptor-type descriptor) (pg-column-type column))
                 (not (or (pg-class-relfilenode table) (pg-class-toast table)
                          (pg-class-partition-bound table) (pg-class-view-definition table))))
      (ereport "XX001" "invalid partitioned table ~s" (pg-class-name table)))))

(defun matching-partition-columns-p (parent child)
  "The leaf stores rows in the physical attribute order used by its parent.
A leaf may have stronger local constraints and different defaults."
  (let ((expected (pg-class-columns parent))
        (actual (pg-class-columns child)))
    (and (= (length expected) (length actual))
         (loop for a across expected
               for b across actual
               always (and (eql (pg-column-attnum a) (pg-column-attnum b))
                           (eq (pg-column-dropped-p a) (pg-column-dropped-p b))
                           (string= (pg-column-name a) (pg-column-name b))
                           (eq (pg-column-type a) (pg-column-type b))
                           (eql (pg-column-typmod a) (pg-column-typmod b))
                           (eql (pg-column-collation-oid a) (pg-column-collation-oid b))
                           (or (not (pg-column-notnull a)) (pg-column-notnull b)))))))

(defun index-covers-partition-key-p (index descriptor)
  "A leaf can enforce uniqueness across the hierarchy only when equal
keys necessarily route to the same leaf."
  (or (not (pg-index-unique-p index))
      (member (partition-descriptor-attnum descriptor) (pg-index-columns index))))

(defun partition-index-p (index)
  (and index (or (pg-index-partitioned-p index) (pg-index-parent-index-oid index))))

(defun matching-partition-index-p (parent child)
  "Each plain parent key needs one equivalent, usable B-tree per leaf.
Local indexes with different definitions remain independent."
  (and (usable-plain-index-p child)
       (not (pg-index-partitioned-p child)) (pg-index-relfilenode child)
       (equal (pg-index-columns parent) (pg-index-columns child))
       (eq (pg-index-unique-p parent) (pg-index-unique-p child))
       (eq (pg-index-primary-p parent) (pg-index-primary-p child))
       (eq (pg-index-constraint-p parent) (pg-index-constraint-p child))
       (eq (pg-index-nulls-not-distinct-p parent) (pg-index-nulls-not-distinct-p child))))

(defun validate-partition-indexes (database parents)
  "Require a bijection between the parent's indexes and the linked subset
of each leaf's indexes, including entries only reachable from the index map."
  (let ((indexes nil)
        (seen nil))
    (loop for index being the hash-values of (database-indexes database)
          when (partition-index-p index)
            do (unless indexes (setf indexes (make-hash-table) seen (make-hash-table)))
               (when (gethash (pg-index-oid index) indexes)
                 (ereport "XX001" "duplicate partition index identity"))
               (setf (gethash (pg-index-oid index) indexes) index))
    (loop for table in parents
          for descriptor = (pg-class-partitioning table)
          do (dolist (oid (pg-class-indexes table))
               (let ((index (and indexes (gethash oid indexes))))
                 (unless (and index (not (gethash oid seen)) (eql (pg-index-table-oid index) (pg-class-oid table))
                              (pg-index-partitioned-p index)
                              (usable-plain-index-p index)
                              (not (or (pg-index-relfilenode index) (pg-index-parent-index-oid index)))
                              (index-covers-partition-key-p index descriptor))
                   (ereport "XX001" "invalid partitioned index ~d" oid))
                 (setf (gethash oid seen) t)))
             (loop for bound across (partition-descriptor-ranges descriptor)
                   for child = (partition-member-table bound database)
                   for missing = (pg-class-indexes table)
                   do (dolist (oid (pg-class-indexes child))
                        (let* ((index (and indexes (gethash oid indexes)))
                               (parent (and index (pg-index-parent-index-oid index))))
                          (when index
                            (unless (and (not (gethash oid seen))
                                         (eql (pg-index-table-oid index) (pg-class-oid child))
                                         (member parent missing)
                                         (matching-partition-index-p (gethash parent indexes) index))
                              (ereport "XX001" "invalid partition index ~d" oid))
                            (setf missing (remove parent missing))
                            (setf (gethash oid seen) t))))
                      (when missing
                        (ereport "XX001" "missing partition index for ~s" (pg-class-name child)))))
    (when (and indexes (/= (hash-table-count seen) (hash-table-count indexes)))
      (ereport "XX001" "orphan partition index"))))

(defun require-unpartitioned-database (database operation)
  "Refuse a database-wide logical export that would flatten a hierarchy.
Call with a consistent committed catalog or a private catalog image."
  (loop for table being the hash-values of (database-tables database)
        do (require-ordinary-table table operation)))

(defun check-partition-publications (database)
  "Recheck the prepared catalog. Another session may have created or
altered a publication since the first partition command was admitted."
  (loop for publication being the hash-values of (database-publications database)
        do (when (pg-publication-all-tables-p publication)
             (ereport "0A000" "FOR ALL TABLES publications cannot include partitioned tables"))
           (dolist (entry (pg-publication-tables publication))
             (require-ordinary-table (gethash (getf entry :name) (database-tables database))
                                     "logical publication"))))

(defun validate-partition-catalog (database)
  "Verify both directions in the complete candidate catalog before sealing WAL
and after decoding a database. A lone leaf must never lose its constraint."
  (let ((parents nil)
        (seen nil)
        (members 0))
    (loop for table being the hash-values of (database-tables database)
          for descriptor = (pg-class-partitioning table)
          do (when (pg-class-partition-bound table) (incf members))
             (when descriptor
               (validate-partition-parent table descriptor)
               (push table parents)
               (unless seen (setf seen (make-hash-table :test #'eql)))
               (loop for bound across (partition-descriptor-ranges descriptor)
                     for child = (partition-member-table bound database)
                     for oid = (pg-class-oid child)
                     for stored = (pg-class-partition-bound child)
                     do (unless (and stored (pg-class-relfilenode child)
                                     (not (pg-class-view-definition child))
                                     (matching-partition-columns-p table child)
                                     (not (gethash oid seen))
                                     (or (eq bound stored)
                                         (equal (partition-bound-to-sexp bound)
                                                (partition-bound-to-sexp stored))))
                          (ereport "XX001" "invalid partition membership for ~s" (pg-class-name child)))
                        (setf (gethash oid seen) t))))
    (unless (= members (if seen (hash-table-count seen) 0))
      (ereport "XX001" "orphan partition membership"))
    (when parents (check-partition-publications database))
    (validate-partition-indexes database parents))
  database)

(defun make-range-parent (table key)
  "Convert a new, still private table before allocating any storage."
  (let* ((column (resolve-column-or-error table key))
         (type (pg-column-type column)))
    (unless (member type '(:int8 :timestamp :timestamptz))
      (ereport "0A000" "RANGE keys must be bigint, timestamp or timestamptz"))
    (setf (pg-class-relfilenode table) nil
          (pg-class-relfrozenxid table) 0
          (pg-class-partitioning table)
          (build-range-descriptor (pg-class-oid table) (pg-column-attnum column) type 1 nil)))
  table)

(defun stage-partition-membership (transaction parent child bound)
  "Stage a new descriptor and its child together in the transaction overlay.
The caller holds the parent gate and the child's gate or private storage.
The replacement advances the descriptor generation for later readers."
  (let* ((descriptor (pg-class-partitioning parent))
         (ranges (partition-descriptor-ranges descriptor))
         (replacement (copy-pg-class parent))
         (member (copy-pg-class child))
         (next (concatenate 'vector ranges (list bound))))
    (setf (pg-class-partitioning replacement)
          (build-range-descriptor (pg-class-oid parent) (partition-descriptor-attnum descriptor)
                                  (partition-descriptor-type descriptor)
                                  (1+ (partition-descriptor-generation descriptor)) next)
          (pg-class-partition-bound member) bound)
    (catalog-transaction-stage transaction :table (pg-class-name parent) replacement)
    (catalog-transaction-stage transaction :table (pg-class-name child) member)
    member))
