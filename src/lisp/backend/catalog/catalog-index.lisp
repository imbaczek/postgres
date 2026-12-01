;;;; catalog-index.lisp -- Catalog relation lookup and index definitions.

(in-package #:pg)

(defun find-column (class name)
  (loop for col across (pg-class-columns class)
        when (and (not (pg-column-dropped-p col)) (string= (pg-column-name col) name))
          return col))

(defun find-index-by-oid (oid &optional db)
  (let ((transaction (and (null db) (backend-catalog-transaction *backend*))))
    (if transaction
        (catalog-transaction-find-by-oid transaction :index oid)
        (loop for idx being the hash-values of (database-indexes (or db (current-database)))
              when (= (pg-index-oid idx) oid)
                return idx))))

(defun find-table-by-oid (oid)
  (let ((transaction (backend-catalog-transaction *backend*)))
    (if transaction
        (catalog-transaction-find-by-oid transaction :table oid)
        (loop for table being the hash-values of (database-tables (current-database))
              when (= (pg-class-oid table) oid)
                return table))))

(defun table-indexes (class &optional db predicate)
  (let ((transaction (and *backend* (null db) (backend-catalog-transaction *backend*))))
    (if transaction
        (catalog-transaction-table-indexes transaction class predicate)
        (loop for oid in (pg-class-indexes class)
              for idx = (find-index-by-oid oid db)
              when (and idx (or (null predicate) (funcall predicate idx)))
                collect idx))))

(defun ready-unique-indexes (class)
  (table-indexes class nil (lambda (index)
                             (and (pg-index-ready-p index) (pg-index-unique-p index)))))

(defun index-key-specifications (index)
  "Return plain attribute numbers and analyzed expressions in B-tree order."
  (or (pg-index-expression-keys index) (pg-index-columns index)))

(defun index-types (idx class)
  (let ((columns (pg-class-columns class)))
    (loop for key in (index-key-specifications idx)
          collect (if (integerp key)
                      (pg-column-type (aref columns (1- key)))
                      (expr-type key)))))

(defun index-values (idx values)
  (loop for attnum in (pg-index-columns idx)
        collect (aref values (1- attnum))))

(defconstant +toast-index-target+
  (floor (- +blcksz+ (maxalign (+ +size-of-page-header+ +size-of-item-id+))) 16)
  "C heaptoast.h TOAST_INDEX_TARGET: one sixteenth of MaxHeapTupleSize.")

(defun index-storage-key (index table values &optional physical-values)
  "Encode VALUES, retaining independently compressed eligible column segments.
The segments preserve their storage representation across B-tree page rewrites."
  (let ((keys (pg-index-expression-keys index)))
    (when (and (consp (first keys)) (null (rest keys)))
      ;; A computed key has no physical heap segment to preserve.
      (return-from index-storage-key (encode-index-key values (list (expr-type (first keys)))))))
  (let ((parts nil) (compressed-p nil))
    (loop for value in values
          for key in (index-key-specifications index)
          for column = (when (integerp key) (aref (pg-class-columns table) (1- key)))
          for type = (if column (pg-column-type column) (expr-type key))
          for raw = (encode-index-key (list value) (list type))
          for physical = (and column physical-values (aref physical-values (1- key)))
          for inherited-compression-p = (or (heap-compressed-varlena-p physical)
                                            (and (heap-external-varlena-p physical)
                                                 (< (logand (heap-external-varlena-external-info physical) #x3fffffff)
                                                    (- (heap-external-varlena-raw-size physical) 4))))
          for compressed = (and (or inherited-compression-p
                                    (and column (find (pg-column-effective-storage column) "xm")
                                         (not (eq value +null+))
                                         (multiple-value-bind (size offsets payloads mask)
                                             (heap-tuple-layout (vector value) (vector column))
                                           (declare (ignore size offsets mask))
                                           (let ((payload (aref payloads 0)))
                                             (and payload (> (+ (length payload) 4) +toast-index-target+))))))
                                (pglz-compress raw))
          do (when compressed (setf compressed-p t))
             (push (list raw compressed) parts))
    (setf parts (nreverse parts))
    (let ((logical (apply #'concatenate '(vector (unsigned-byte 8)) (mapcar #'first parts))))
      (if (not compressed-p)
          logical
          (let* ((size (loop for (raw compressed) in parts sum (+ 9 (length (or compressed raw)))))
                 (payload (make-array size :element-type '(unsigned-byte 8)))
                 (position 0))
            ;; Segment headers can outweigh a modest compression saving.
            (when (>= size (length logical))
              (return-from index-storage-key logical))
            (loop for (raw compressed) in parts
                  for bytes = (or compressed raw)
                  do (setf (aref payload position) (if compressed 1 0))
                     (page-set-u32 payload (+ position 1) (length bytes))
                     (page-set-u32 payload (+ position 5) (length raw))
                     (replace payload bytes :start1 (+ position 9))
                     (incf position (+ 9 (length bytes))))
            (make-btree-storage-key :logical logical :payload payload))))))

;;; ---- DDL helpers (caller holds the write lock) ----

(defun relation-name-in-use-p (db name)
  (or (gethash name (database-tables db))
      (gethash name (database-indexes db))
      (gethash name (database-sequences db))))

(defun check-new-relation-name (db name)
  (when (relation-name-in-use-p db name)
    (ereport "42P07" "relation \"~a\" already exists" name)))

(defun generate-index-name (db table-name suffix &optional reserved-names
                                                   (name-in-use-p #'relation-name-in-use-p))
  (let ((base (format nil "~a_~a" table-name suffix)))
    (loop for n from 0
          for candidate = (if (zerop n) base (format nil "~a~a" base n))
          unless (or (funcall name-in-use-p db candidate)
                     (member candidate reserved-names :test #'string=))
            return candidate)))

(defun generate-unique-index-name (db table-name table attnums &optional reserved-names
                                                                 (name-in-use-p #'relation-name-in-use-p))
  "Generate PostgreSQL's default unique-constraint name for ATTNUMS."
  (generate-index-name
   db table-name
   (format nil "~{~a~^_~}_key"
           (mapcar (lambda (attnum)
                     (pg-column-name
                      (aref (pg-class-columns table) (1- attnum))))
                   attnums))
   reserved-names name-in-use-p))

(defun check-index-key-count (columns)
  ;; Match INDEX_MAX_KEYS in pg_config_manual.h, counting repeated positions.
  (when (> (length columns) 32)
    (ereport "54011" "cannot use more than 32 columns in an index")))

(defun check-index-key-type (type)
  "Reject types whose non-NULL values lack a B-tree key encoding."
  (unless (member type '(:bool :uuid :float4 :float8 :int2 :int4 :int8 :timetz :interval
                         :timestamp :timestamptz :time :date :oid :numeric
                         :bytea-array :jsonb-array :jsonb :bytea :varchar :text))
    (ereport "42704" "data type ~a has no default operator class for access method btree"
             (if (member type '(:json :json-array)) "json" (string-downcase type)))))

(defun check-index-definition (table cols)
  "Validate supported index attributes before reserving an OID or skipping a name."
  (check-index-key-count cols)
  (dolist (attnum cols)
    (check-index-key-type (pg-column-type (aref (pg-class-columns table) (1- attnum))))))

(defun make-index-object (oid name table cols
                          &key unique primary constraint nulls-not-distinct expression-keys
                            predicate referenced-columns)
  "Create detached INDEX metadata with a previously reserved object ID."
  (make-pg-index :oid oid
                 :name name
                 :relfilenode oid
                 :table-oid (pg-class-oid table)
                 :columns cols
                 :expression-keys expression-keys
                 :predicate predicate
                 :referenced-columns referenced-columns
                 :unique-p unique
                 :primary-p primary
                 :constraint-p constraint
                 :nulls-not-distinct-p nulls-not-distinct))

(defun publish-index* (db index table)
  "Install INDEX in the database and its owning table.
A concurrent build initially publishes it unready and invalid."
  (check-new-relation-name db (pg-index-name index))
  (unless (= (pg-index-table-oid index) (pg-class-oid table))
    (ereport "XX000" "index \"~a\" belongs to another table"
             (pg-index-name index)))
  (setf (gethash (pg-index-name index) (database-indexes db)) index)
  (pushnew (pg-index-oid index) (pg-class-indexes table) :test #'=)
  index)

(defun create-index* (db name table cols
                      &key unique primary constraint nulls-not-distinct)
  (check-index-definition table cols)
  (when (and constraint (find name (pg-class-checks table)
                              :key (lambda (check) (getf check :name)) :test #'string=))
    (ereport "42710" "constraint ~s for relation ~s already exists" name (pg-class-name table)))
  (check-new-relation-name db name)
  (let* ((oid (allocate-oid))
         (idx (make-index-object oid name table cols
                                 :unique unique
                                 :primary primary
                                 :constraint constraint
                                 :nulls-not-distinct nulls-not-distinct)))
    (btree-init oid)
    (publish-index* db idx table)))

(defun rename-index* (db old-name new-name)
  "Rename an index relation, retaining its OID and physical index file."
  (let ((idx (gethash old-name (database-indexes db))))
    (unless idx (ereport "42704" "index ~s does not exist" old-name))
    (unless (string= old-name new-name)
      (let ((table (loop for table being the hash-values of (database-tables db)
                         when (= (pg-class-oid table) (pg-index-table-oid idx)) return table)))
        (when (and (pg-index-constraint-owned-p idx) table
                   (find new-name (pg-class-checks table)
                         :key (lambda (check) (getf check :name)) :test #'string=))
          (ereport "42710" "constraint ~s already exists" new-name)))
      (check-new-relation-name db new-name)
      (remhash old-name (database-indexes db))
      (setf (pg-index-name idx) new-name
            (gethash new-name (database-indexes db)) idx))
    idx))
