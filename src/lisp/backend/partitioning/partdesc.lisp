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

(defun admitted-partition-table (table)
  "Follow membership changes and same-session renames across admission.
The acquired relation and column identities must still be the same.
A retained scan may keep the old membership, but a direct write must
check the bound in the current descriptor. Caller holds the catalog lock."
  (let* ((named (lookup-table (pg-class-name table)))
         (oid (pg-class-oid table))
         (transaction (and *backend* (backend-catalog-transaction *backend*)))
         ;; RENAME can move this exact object and reuse its old name.
         (current (if (and transaction (not (and named (eql oid (pg-class-oid named)))))
                      (catalog-transaction-find-by-oid transaction :table oid t)
                      named)))
    (cond ((eq table current) table)
          ((and current (or (not (eq named current)) (partition-table-p table) (partition-table-p current))
                (eql (pg-class-oid table) (pg-class-oid current))
                (eql (pg-class-row-type-oid table) (pg-class-row-type-oid current))
                (eql (pg-class-relfilenode table) (pg-class-relfilenode current))
                (eq (pg-class-columns table) (pg-class-columns current))
                (eq (pg-class-checks table) (pg-class-checks current))
                (eq (pg-class-foreign-keys table) (pg-class-foreign-keys current)))
           current)
          (t (missing-sql-relation (pg-class-name table))))))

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

(defconstant +partition-min-timestamp+ -211813488000000000
  "First finite timestamp allowed by MIN_TIMESTAMP in datatype/timestamp.h.")

(defun partition-maintenance-finite-datum-p (type datum)
  "Recognize a maintenance grid value. SQL timestamp infinities cannot anchor a grid."
  (and (typep datum '(signed-byte 64))
       (or (eq type :int8)
           (and (<= +partition-min-timestamp+ datum)
                (< datum 9223371331200000000)))))

(defun validate-partition-maintenance-policy (parent policy)
  "Reject a decoded or staged policy that cannot belong to this RANGE parent."
  (let ((descriptor (pg-class-partitioning parent)))
    (unless (and descriptor
                 (eql (partition-maintenance-policy-parent-oid policy)
                      (pg-class-oid parent))
                 (eq (partition-maintenance-policy-key-type policy)
                     (partition-descriptor-type descriptor))
                 (partition-maintenance-finite-datum-p
                  (partition-descriptor-type descriptor) (partition-maintenance-policy-origin policy))
                 (typep (partition-maintenance-policy-horizon policy) '(integer 0 128))
                 (typep (partition-maintenance-policy-revision policy) '(integer 1 9223372036854775807))
                 (typep (partition-maintenance-policy-stride policy) '(integer 1 *))
                 (if (eq (partition-descriptor-type descriptor) :int8)
                     (and (eq (partition-maintenance-policy-stride-kind policy) :fixed)
                          (typep (partition-maintenance-policy-stride policy) '(signed-byte 64)))
                     (if (eq (partition-maintenance-policy-stride-kind policy) :months)
                         (typep (partition-maintenance-policy-stride policy) '(signed-byte 32))
                         (eq (partition-maintenance-policy-stride-kind policy) :fixed)))
                 (member (partition-maintenance-policy-automatic-p policy) '(nil t))
                 (or (not (partition-maintenance-policy-automatic-p policy))
                     (automatic-partition-stride-supported-p
                      (partition-descriptor-type descriptor)
                      (partition-maintenance-policy-stride-kind policy)
                      (partition-maintenance-policy-stride policy)))
                 (member (partition-maintenance-policy-enabled-p policy) '(nil t))
                 (if (null (partition-maintenance-policy-retention-count policy))
                     (null (partition-maintenance-policy-retention-action policy))
                     (and (typep (partition-maintenance-policy-retention-count policy)
                                 '(integer 0 2147483647))
                          (member (partition-maintenance-policy-retention-action policy)
                                  '(:detach :drop)))))
      (ereport "XX001" "invalid partition maintenance policy for ~s"
               (pg-class-name parent)))))

(defun partition-column-map (parent child &optional (state "42804"))
  "Map each live parent column to a zero-based slot in the leaf, by name.
NIL means the two physical layouts agree. A dropped position has no
counterpart. ATTACH and recovery must agree on every live attribute,
including its type and collation. Defaults and storage policies are local."
  (let* ((expected (pg-class-columns parent))
         (actual (pg-class-columns child))
         (width (length expected))
         (slots nil))
    (unless (= (count-if-not #'pg-column-dropped-p expected)
               (count-if-not #'pg-column-dropped-p actual))
      (ereport state "table ~s has different columns from parent ~s"
               (pg-class-name child) (pg-class-name parent)))
    (loop for a across expected
          for i from 0
          for name = (pg-column-name a)
          for same = (and (< i (length actual)) (aref actual i))
          for b = (unless (pg-column-dropped-p a)
                    (if (and same (not (pg-column-dropped-p same)) (string= name (pg-column-name same)))
                        same
                        (find-column child name)))
          do (when (and (not slots)
                        (or (/= width (length actual)) (not (eq b same))))
               (setf slots (make-array width :initial-element nil))
               (dotimes (j i) (setf (svref slots j) j)))
             (unless (pg-column-dropped-p a)
               (unless (and b (eq (pg-column-type a) (pg-column-type b))
                            (eql (pg-column-typmod a) (pg-column-typmod b))
                            (eql (pg-column-collation-oid a) (pg-column-collation-oid b))
                            (or (not (pg-column-notnull a)) (pg-column-notnull b)))
                 (ereport state "column ~s of table ~s does not match parent ~s"
                          name (pg-class-name child) (pg-class-name parent)))
               (let ((slot (1- (pg-column-attnum b))))
                 (unless (and (= i (1- (pg-column-attnum a)))
                              (< -1 slot (length actual)) (eq b (aref actual slot)))
                   (ereport state "invalid attribute position for column ~s" name))
                 (when slots (setf (svref slots i) slot)))))
    slots))

(defun partition-parent-row (slots row &optional (missing +null+))
  "Read a physical leaf row in parent order. Use NIL for missing datum
origins, and SQL NULL for dropped columns in a values vector."
  (if (and slots row)
      (map 'simple-vector (lambda (slot) (if slot (aref row slot) missing)) slots)
      row))

(defun partition-child-row (slots width row &optional (missing +null+))
  "Build a physical row of WIDTH attributes without changing the logical
row used by RETURNING, EXCLUDED or another partition."
  (if (and slots row)
      (let ((physical (make-array width :initial-element missing)))
        (loop for slot across slots for value across row
              when slot do (setf (svref physical slot) value))
        physical)
      row))

(defun partition-leaf-slots (table)
  "Return the parent-to-physical slot map for an attached table.
Apply the map only when the query names the parent. A direct scan or
write always uses the columns of the named table."
  (let ((bound (pg-class-partition-bound table)))
    (when bound (partition-bound-child-slots bound))))

(defun partition-child-attnum (bound attnum)
  "Convert a parent attribute number to the matching physical attribute."
  (let ((slots (partition-bound-child-slots bound)))
    (if slots (1+ (svref slots (1- attnum))) attnum)))

(defun partition-index-columns (bound index &optional (columns (pg-index-columns index)))
  (if (partition-bound-child-slots bound)
      (mapcar (lambda (attnum) (partition-child-attnum bound attnum)) columns)
      columns))

(defun index-covers-partition-key-p (index descriptor)
  "A leaf can enforce uniqueness across the hierarchy only when equal
keys necessarily route to the same leaf."
  (or (not (pg-index-unique-p index))
      (member (partition-descriptor-attnum descriptor) (pg-index-columns index))))

(defun partition-index-p (index)
  (and index (or (pg-index-partitioned-p index) (pg-index-parent-index-oid index))))

(defun matching-partition-index-p (parent child bound)
  "Each plain parent key needs one equivalent, usable index per leaf.
Local indexes with different definitions remain independent."
  (and (usable-plain-index-p child)
       (eq (pg-index-method parent) (pg-index-method child))
       (eql (pg-index-opclass parent) (pg-index-opclass child))
       (eql (pg-index-pages-per-range parent) (pg-index-pages-per-range child))
       (not (pg-index-partitioned-p child)) (pg-index-relfilenode child)
       (equal (partition-index-columns bound parent) (pg-index-columns child))
       (equal (partition-index-columns bound parent (pg-index-include-columns parent))
              (pg-index-include-columns child))
       (eq (pg-index-unique-p parent) (pg-index-unique-p child))
       (or (not (pg-index-constraint-p parent))
           (and (pg-index-constraint-p child)
                (eq (pg-index-primary-p parent) (pg-index-primary-p child))))
       (eq (pg-index-nulls-not-distinct-p parent) (pg-index-nulls-not-distinct-p child))))

(defun validate-partition-indexes (database parents)
  "Require a bijection between the parent's indexes and the linked subset
of each leaf's indexes, including entries only reachable from the index map."
  (let* ((count (loop for index being the hash-values of (database-indexes database)
                      count (partition-index-p index)))
         (indexes (when (plusp count) (make-hash-table :size count)))
         (seen (when indexes (make-hash-table :size count))))
    (when indexes
      (loop for index being the hash-values of (database-indexes database)
            when (partition-index-p index)
              do (when (gethash (pg-index-oid index) indexes)
                   (ereport "XX001" "duplicate partition index identity"))
                 (setf (gethash (pg-index-oid index) indexes) index)))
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
                                         (matching-partition-index-p (gethash parent indexes) index bound))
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

(defun require-unpartitioned-session (operation)
  "Check the database that a slot or apply connection will keep using.
Caller holds the write lock through admission. A private DROP must not
hide a committed parent and a private CREATE must not escape inspection."
  (let ((database (gethash (backend-database *backend*) (catalog-databases *catalog*)))
        (transaction (backend-catalog-transaction *backend*)))
    (when database (require-unpartitioned-database database operation))
    (when transaction
      (loop for key being the hash-keys of (catalog-transaction-names transaction)
              using (hash-value entry)
            when (eq (car key) :table)
              do (require-ordinary-table (catalog-transaction-entry-object entry) operation)))))

(defun check-partition-publications (database)
  "Recheck the prepared catalog. Another session may have created or
altered a publication since the first partition command was admitted."
  (loop for publication being the hash-values of (database-publications database)
        do (when (pg-publication-all-tables-p publication)
             (ereport "0A000" "FOR ALL TABLES publications cannot include partitioned tables"))
           (dolist (entry (pg-publication-tables publication))
             (require-ordinary-table (gethash (getf entry :name) (database-tables database))
                                     "logical publication"))))

(defun validate-partition-catalog (database &key restoring)
  "Verify both directions in the complete candidate catalog before sealing WAL
and after decoding a database. A lone leaf must never lose its constraint.
When RESTORING a private decoded catalog, recheck the configured grids and
share immutable bounds after checking both encodings. Return the database
and whether the validated image contains a parent."
  (let ((parents nil)
        (members 0))
    (loop for table being the hash-values of (database-tables database)
          for descriptor = (pg-class-partitioning table)
          do (when (pg-class-partition-bound table) (incf members))
             (when descriptor
               (validate-partition-parent table descriptor)
               (push table parents))
             (let ((policy (pg-class-partition-maintenance-policy table)))
               (when policy
                 (validate-partition-maintenance-policy table policy)
                 (when restoring (validate-restored-partition-grid table policy)))))
    (let ((seen (when parents (make-hash-table :test #'eql :size members))))
      (dolist (table parents)
        (loop for bound across (partition-descriptor-ranges (pg-class-partitioning table))
              for child = (partition-member-table bound database)
              for oid = (pg-class-oid child)
              for stored = (pg-class-partition-bound child)
              do (unless (and stored (pg-class-relfilenode child)
                              (not (pg-class-view-definition child))
                              (equalp (partition-bound-child-slots bound)
                                      (partition-column-map table child "XX001"))
                              (not (gethash oid seen))
                              (or (eq bound stored)
                                  (equal (partition-bound-to-sexp bound)
                                         (partition-bound-to-sexp stored))))
                   (ereport "XX001" "invalid partition membership for ~s" (pg-class-name child)))
                 (when restoring (setf (pg-class-partition-bound child) bound))
                 (setf (gethash oid seen) t)))
      (unless (= members (if seen (hash-table-count seen) 0))
        (ereport "XX001" "orphan partition membership")))
    (when parents (check-partition-publications database))
    (validate-partition-indexes database parents)
    (values database (not (null parents)))))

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

(defun partition-ddl-nodes (parent &optional attach-p)
  "Serialize membership changes on the parent's row type OID. Like the
parent OID, this identity belongs to the common OID allocator and never
names storage. ATTACH excludes other DDL while letting existing parent
scans proceed. Destructive changes must also drain the parent itself."
  (let ((metadata (pg-class-row-type-oid parent)))
    (if attach-p (list metadata) (list metadata (table-admission-node parent)))))

(defun partition-parent-with-ranges (parent ranges)
  "Construct a complete replacement descriptor at the next generation."
  (let ((descriptor (pg-class-partitioning parent))
        (replacement (copy-pg-class parent)))
    (setf (pg-class-partitioning replacement)
          (build-range-descriptor (pg-class-oid parent) (partition-descriptor-attnum descriptor)
                                  (partition-descriptor-type descriptor)
                                  (1+ (partition-descriptor-generation descriptor)) ranges))
    (when (plusp (length ranges))
      (setf (pg-class-partition-has-children-hint replacement) t))
    replacement))

(defun stage-partition-ranges (transaction parent ranges)
  (catalog-transaction-stage transaction :table (pg-class-name parent)
                             (partition-parent-with-ranges parent ranges)))

(defun stage-partition-membership (transaction parent child bound)
  "Stage both ends of an attachment or, for a NIL bound, a detachment.
The caller holds the parent's DDL gate and the child's gate or private
storage. Only the bound changes on the child."
  (let* ((descriptor (pg-class-partitioning parent))
         (ranges (partition-descriptor-ranges descriptor))
         (member (copy-pg-class child)))
    (stage-partition-ranges transaction parent
                            (if bound
                                (concatenate 'vector ranges (list bound))
                                (remove (pg-class-oid child) ranges :key #'partition-bound-oid)))
    (setf (pg-class-partition-bound member) bound)
    (catalog-transaction-stage transaction :table (pg-class-name child) member)
    member))
